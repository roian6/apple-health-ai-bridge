"""Identity-checked per-user Direct receiver jobs."""

import os
import pwd
import secrets
import socket
import stat
import sys
from dataclasses import dataclass
from ipaddress import IPv4Address
from pathlib import Path
from typing import Final, Literal, Protocol

from health_bridge.cli_installation import (
    FileIdentity,
    Installation,
    State,
    check_parent,
    config_directory,
    home_directory,
    inspect_installation,
    present,
)
from health_bridge.cli_invocation import installed_command
from health_bridge.cli_setup import IPV4_DIRECT_NETWORKS
from health_bridge.cli_setup_lock import SetupTransaction
from health_bridge.private_files import PRIVATE_FILE_MODE, ensure_private_directory
from health_bridge.storage._database_lock_files import require_path_identity

PORT: Final = 8765
Action = Literal["start", "stop", "restart"]


@dataclass(frozen=True, slots=True)
class Job:
    loaded: bool
    scheduled: bool
    pid: int = 0
    pending: bool = False


class Manager(Protocol):
    @property
    def path(self) -> Path: ...
    def content(self) -> bytes: ...
    def inspect(self) -> Job: ...
    def schedule(self, *, enabled: bool) -> None: ...
    def run(self, job: Job, *, start: bool) -> None: ...
    def listening(self, pid: int) -> bool: ...


def account() -> str:
    user = pwd.getpwuid(os.getuid())
    home = home_directory()
    if user.pw_dir != str(home) or config_directory() != home / ".config/health-bridge":
        raise ValueError
    return user.pw_name


def receiver_args(host: str, db: str) -> list[str]:
    return ["receiver", "start", "--db", db, "--host", host, "--port", str(PORT)]


def arguments(record: Installation, *, interpreter: str | None = None) -> list[str]:
    settings = record.receiving
    if not settings or not record.service_receipt or not settings.background:
        raise ValueError
    address = IPv4Address(settings.host)
    if settings.route == "lan":
        if not any(address in network for network in IPV4_DIRECT_NETWORKS):
            raise ValueError
    elif settings.host != "127.0.0.1":
        raise ValueError
    _ = installed_command(absolute=True)
    # Only a prior service template supplies a basename. Resolve it beside
    # the recorded launcher, never through PATH or a path from the service.
    entry = Path(record.executable.path)
    if entry.name != "health-bridge" or not entry.is_absolute():
        raise ValueError
    args = [
        str(entry.with_name(interpreter or Path(sys.executable).name)),
        "-I",
        "-B",
        "-m",
        "health_bridge.cli",
        record.service_receipt,
        *receiver_args(settings.host, record.db_identity.path),
    ]
    if not all(arg.isprintable() for arg in args):
        raise ValueError
    return args


def free_port(host: str) -> bool:
    try:
        with socket.socket() as listener:
            listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            listener.bind((host, PORT))
    except OSError:
        return False
    return True


def require_manifest(record: Installation, *, allow_upgrade: bool = False) -> None:
    observed = inspect_installation(allow_upgrade=allow_upgrade)
    if (
        observed.installation != record
        or observed.state not in {State.INTERRUPTED, State.SAVED}
        or record.transport != "direct"
        or not record.service_receipt
    ):
        raise ValueError


def verify(
    record: Installation, service: Manager, *, allow_upgrade: bool = False
) -> None:
    require_manifest(record, allow_upgrade=allow_upgrade)
    settings = record.receiving
    path = service.path
    check_parent(path.parent)
    if (
        not settings
        or not settings.service_file
        or settings.pending_service
        or settings.service_file != FileIdentity.capture(path)
    ):
        raise ValueError
    _require_file(path, settings.service_file, service.content(), 1)


def _stage(
    tx: SetupTransaction, record: Installation, service: Manager
) -> Installation:
    """Save the exact inode and intended name before publishing anything."""
    path = service.path
    settings = record.receiving
    if (
        not settings
        or settings.service_file
        or present(path)
        or service.inspect() != Job(loaded=False, scheduled=False)
    ):
        raise ValueError
    ensure_private_directory(path.parent)
    nonce = secrets.token_hex(16)
    temp = path.with_name(f".direct-{nonce}.pending")
    data = service.content()
    fd = os.open(
        temp, os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_WRONLY, PRIVATE_FILE_MODE
    )
    try:
        os.fchmod(fd, PRIVATE_FILE_MODE)
        if os.write(fd, data) != len(data):
            raise OSError
        os.fsync(fd)
        _sync_directory(path.parent)
        identity = FileIdentity.capture(temp).model_copy(update={"path": str(path)})
        require_path_identity(temp, os.fstat(fd))
        updated = settings.model_copy(
            update={"service_file": identity, "pending_service": nonce}
        )
        staged = record.model_copy(update={"receiving": updated})
        try:
            tx.checkpoint(staged)
        except (OSError, ValueError):
            # A directory sync can fail after replacement. Keep the inode
            # whenever the durable record might already refer to it.
            info = os.fstat(fd)
            if (
                inspect_installation().installation == record
                and info.st_uid == os.getuid()
                and info.st_nlink == 1
            ):
                require_path_identity(temp, info)
                temp.unlink()
                _sync_directory(path.parent)
            raise
        return staged
    finally:
        os.close(fd)


def _sync_directory(folder: Path) -> None:
    fd = os.open(folder, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def _require_file(path: Path, identity: FileIdentity, data: bytes, links: int) -> None:
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        info = os.fstat(fd)
        require_path_identity(path, info)
        if (
            not stat.S_ISREG(info.st_mode)
            or info.st_uid != os.getuid()
            or info.st_nlink != links
            or (info.st_dev, info.st_ino) != (identity.device, identity.inode)
            or stat.S_IMODE(info.st_mode) != PRIVATE_FILE_MODE
            or os.read(fd, len(data) + 1) != data
        ):
            raise ValueError
    finally:
        os.close(fd)


def _publish(record: Installation, service: Manager) -> None:
    settings = record.receiving
    path = service.path
    if (
        not settings
        or not settings.pending_service
        or not settings.service_file
        or settings.service_file.path != str(path)
    ):
        raise ValueError
    identity = settings.service_file
    temp = path.with_name(f".direct-{settings.pending_service}.pending")
    data = service.content()
    if not present(path):
        if service.inspect() != Job(loaded=False, scheduled=False):
            raise ValueError
        _require_file(temp, identity, data, 1)
        require_manifest(record)
        os.link(temp, path, follow_symlinks=False)
        _sync_directory(path.parent)
    if present(temp):
        _require_file(path, identity, data, 2)
        _require_file(temp, identity, data, 2)
        temp.unlink()
        _sync_directory(path.parent)
    _require_file(path, identity, data, 1)


def install(
    tx: SetupTransaction, record: Installation, service: Manager
) -> Installation:
    require_manifest(record)
    if tx.saved != record or not record.receiving:
        raise ValueError
    check_parent(service.path.parent)
    if not record.receiving.pending_service:
        record = _stage(tx, record, service)
    require_manifest(record)
    _publish(record, service)
    if not record.receiving:
        raise ValueError
    settings = record.receiving.model_copy(update={"pending_service": None})
    published = record.model_copy(update={"receiving": settings})
    tx.checkpoint(published)
    return published
