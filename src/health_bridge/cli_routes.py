"""Confirmed, reversible changes to one private Serve listener."""

import os
import re
import secrets
from collections.abc import Generator
from contextlib import contextmanager
from dataclasses import dataclass, replace

from health_bridge.cli_installation import (
    Installation,
    State,
    config_directory,
    home_directory,
    inspect_installation,
    present,
)
from health_bridge.cli_setup_network import check_installation_listener
from health_bridge.cli_tailscale import (
    HTTPS_PORT,
    RECEIPT,
    REMOVING,
    ServeError,
    ServeResult,
    ServeState,
    active_proof,
    pending_proof,
    read_receipt,
    read_snapshot,
    receipt_matches,
    run_tailscale,
)
from health_bridge.private_files import PRIVATE_FILE_MODE, ensure_private_directory
from health_bridge.storage._database_lock_files import flock, require_path_identity
from health_bridge.storage._database_locks import require_outside_storage


@dataclass(frozen=True, slots=True)
class ServeConsent:
    hostname: str
    https_port: int
    target: str
    snapshot: str
    confirmed: bool
    grant_confirmed: bool

    def matches(self, result: ServeResult) -> bool:
        return (
            self.https_port == HTTPS_PORT
            and self.hostname == result.hostname
            and self.target == result.target
            and self.snapshot == result.snapshot
        )


@contextmanager
def _route_lock() -> Generator[None, None, None]:
    require_outside_storage()
    home = home_directory()
    fd = os.open(home, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        flock(fd, exclusive=True, nonblocking=True)
        require_path_identity(home, os.fstat(fd))
        yield
    finally:
        os.close(fd)


def _write_synced(fd: int, data: bytes) -> None:
    if os.write(fd, data) != len(data):
        raise OSError
    os.fsync(fd)


def _reserve(data: bytes) -> os.stat_result:
    folder = config_directory()
    ensure_private_directory(folder)
    path = folder / RECEIPT
    directory = os.open(
        config_directory(), os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    )
    try:
        fd = os.open(
            RECEIPT,
            os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
            PRIVATE_FILE_MODE,
            dir_fd=directory,
        )
        try:
            os.fchmod(fd, PRIVATE_FILE_MODE)
            _write_synced(fd, data)
            identity = os.fstat(fd)
            require_path_identity(path, identity)
            os.fsync(directory)
        except OSError:
            require_path_identity(path, os.fstat(fd))
            os.unlink(RECEIPT, dir_fd=directory)
            raise
        else:
            return identity
        finally:
            os.close(fd)
    finally:
        os.close(directory)


def _check_reservation(identity: os.stat_result, data: bytes) -> None:
    proof, current = read_receipt()
    if not os.path.samestat(identity, current) or data != proof:
        raise ValueError


def _release(identity: os.stat_result, data: bytes) -> None:
    _check_reservation(identity, data)
    directory = os.open(
        config_directory(), os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    )
    try:
        os.unlink(RECEIPT, dir_fd=directory)
        os.fsync(directory)
    finally:
        os.close(directory)


def _finalize(identity: os.stat_result, identifier: str, verified: ServeResult) -> None:
    # Append, never truncate the durable reservation, even on a short write.
    _check_reservation(identity, pending_proof(identifier, verified))
    path = config_directory() / RECEIPT
    fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        if not os.path.samestat(identity, os.fstat(fd)):
            raise ValueError
        data = active_proof(identifier, verified)
        try:
            _write_synced(fd, data)
        except OSError:
            # Discard only the uncommitted suffix, keeping the synced prefix.
            os.ftruncate(fd, identity.st_size)
            os.fsync(fd)
            raise
        require_path_identity(path, identity)
    finally:
        os.close(fd)


def receiver_ready(
    record: Installation | None, current: ServeResult, port: int
) -> bool:
    if not record or not record.receiving:
        return False
    settings = record.receiving
    return (
        settings.route == "tailscale"
        and settings.host == "127.0.0.1"
        and settings.create_serve
        and settings.upload == f"https://{current.hostname}:{HTTPS_PORT}/v1/batches"
        and settings.route_snapshot == current.snapshot
        and current.target == f"http://{settings.host}:{port}"
        and check_installation_listener(record, port)
    )


def _start(
    current: ServeResult, receiver_port: int, record: Installation | None
) -> ServeResult:
    identifier = secrets.token_hex(16)
    data = pending_proof(identifier, current)
    try:
        identity = _reserve(data)
        latest = read_snapshot(receiver_port)
        if latest != current:
            _release(identity, data)
            return (
                latest
                if latest.state == ServeState.CLI_TIMEOUT
                else ServeResult(ServeState.SNAPSHOT_RACED)
            )
        if not receiver_ready(record, current, receiver_port):
            _release(identity, data)
            raise ServeError(ServeState.UNVERIFIED)
        _check_reservation(identity, data)
    except (OSError, RuntimeError, ValueError):
        return ServeResult(ServeState.RECEIPT_UNAVAILABLE)

    failure = None
    try:
        _ = run_tailscale(
            current.executable, "serve", "--bg", f"--https={HTTPS_PORT}", current.target
        )
    except ServeError as exc:
        failure = exc.state
    verified = read_snapshot(receiver_port)
    if verified == current:
        _release(identity, data)
        return ServeResult(failure or ServeState.SNAPSHOT_RACED)
    if (
        failure is not None
        or verified.state != ServeState.BORROWED
        or verified.other_settings != current.other_settings
    ):
        return ServeResult(ServeState.PENDING)
    try:
        _finalize(identity, identifier, verified)
    except (OSError, RuntimeError, ValueError):
        return replace(verified, state=ServeState.PENDING, receipt_id=identifier)
    return replace(verified, state=ServeState.OWNED, receipt_id=identifier)


def _activate(receiver_port: int, consent: ServeConsent) -> ServeResult:
    installation = inspect_installation()
    if installation.state not in {State.FRESH, State.SAVED, State.INTERRUPTED} or (
        installation.state != State.FRESH
        and (
            installation.installation is None
            or installation.installation.transport != "direct"
            or installation.installation.route_receipt is not None
        )
    ):
        return ServeResult(ServeState.SNAPSHOT_RACED)
    if any(present(config_directory() / name) for name in (RECEIPT, REMOVING)):
        return ServeResult(ServeState.SNAPSHOT_RACED)
    current = read_snapshot(receiver_port)
    if current.state in {ServeState.MISSING, ServeState.CLI_TIMEOUT}:
        return current
    if current.state != ServeState.REQUIRED or not consent.matches(current):
        return ServeResult(ServeState.SNAPSHOT_RACED)
    return _start(current, receiver_port, installation.installation)


def activate(receiver_port: int, consent: ServeConsent) -> ServeResult:
    if consent.confirmed is not True:
        return ServeResult(ServeState.DECLINED)
    if consent.grant_confirmed is not True:
        return ServeResult(ServeState.ACL_WARNING)
    try:
        with _route_lock():
            return _activate(receiver_port, consent)
    except ServeError as exc:
        return ServeResult(exc.state)
    except (OSError, ValueError, RuntimeError):
        return ServeResult(ServeState.SNAPSHOT_RACED)


def _remove_listener(
    current: ServeResult, receiver_port: int, identity: os.stat_result
) -> ServeResult:
    # Once off is attempted, an identical later listener might belong to someone
    # else. Retain the receipt as evidence but consume its removal authority.
    folder = config_directory()
    directory = os.open(folder, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fd = os.open(
            REMOVING,
            os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW,
            PRIVATE_FILE_MODE,
            dir_fd=directory,
        )
        os.close(fd)
        os.fsync(directory)
        require_path_identity(folder / RECEIPT, identity)
        _ = run_tailscale(current.executable, "serve", f"--https={HTTPS_PORT}", "off")
        after = read_snapshot(receiver_port)
        if (
            after.state != ServeState.REQUIRED
            or after.other_settings != current.other_settings
        ):
            return ServeResult(ServeState.SNAPSHOT_RACED)
        require_path_identity(folder / RECEIPT, identity)
        os.unlink(RECEIPT, dir_fd=directory)
        os.unlink(REMOVING, dir_fd=directory)
        os.fsync(directory)
        return ServeResult(ServeState.REMOVED)
    finally:
        os.close(directory)


def rollback(receiver_port: int, receipt_id: str, *, confirmed: bool) -> ServeResult:
    """Only a locally recorded, exactly matching listener can be removed."""
    if confirmed is not True or not re.fullmatch(r"[0-9a-f]{32}", receipt_id):
        return ServeResult(ServeState.DECLINED)
    try:
        with _route_lock():
            proof, identity = read_receipt()
            current = read_snapshot(receiver_port)
            if not receipt_matches(proof, receipt_id, current):
                return ServeResult(ServeState.SNAPSHOT_RACED)
            return _remove_listener(current, receiver_port, identity)
    except ServeError as exc:
        return ServeResult(exc.state)
    except (ValueError, OSError, RuntimeError):
        return ServeResult(ServeState.SNAPSHOT_RACED)
