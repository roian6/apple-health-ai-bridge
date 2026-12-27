"""Durable startup order for receiver diagnostics, independent of wall time."""

import hmac
import os
import re
import secrets
from dataclasses import dataclass, field, replace
from pathlib import Path
from typing import Final

from health_bridge.private_files import require_private_parent
from health_bridge.storage._database_descriptors import retire_database_descriptor
from health_bridge.storage._database_lock_files import (
    DatabaseLockPlan,
    open_lock_file_fd,
    require_path_identity,
)
from health_bridge.storage._database_locks import database_file_lock

_SEQUENCE_PREFIX: Final = b"HB-receiver-v1:"
_PENDING_PREFIX: Final = _SEQUENCE_PREFIX[:-1] + b"\0"
_SEQUENCE_BYTES: Final = 8
_SEQUENCE_SIZE: Final = len(_SEQUENCE_PREFIX) + _SEQUENCE_BYTES
_TICKET_BYTES: Final = 16
_RECEIVER_SIZE: Final = _SEQUENCE_SIZE + _TICKET_BYTES
_RECEIVER_LOCK: Final = DatabaseLockPlan(
    suffix=".receiver.lock",
    exclusive=True,
    create=True,
    nonblocking=True,
    lock_database=False,
    optional_lock_file=False,
)


def _receiver_sequence(fd: int) -> tuple[int | None, bytes]:
    data = os.pread(fd, _RECEIVER_SIZE + 1, 0)
    header, ticket = data[:_SEQUENCE_SIZE], data[_SEQUENCE_SIZE:]
    # The first header can be zero-filled, a torn prefix from an older
    # receiver, or staged but missing the final publication byte.
    if not data or (
        0 < len(ticket) <= _TICKET_BYTES
        and (
            _SEQUENCE_PREFIX[:-1].startswith(header.rstrip(b"\0"))
            or header.startswith(_PENDING_PREFIX)
        )
    ):
        return None, ticket
    if _SEQUENCE_SIZE <= len(data) <= _RECEIVER_SIZE and header.startswith(
        _SEQUENCE_PREFIX
    ):
        generation = int.from_bytes(header[-_SEQUENCE_BYTES:], "big")
        if generation < 1 << 63:
            return generation, ticket
    message = "invalid receiver generation file"
    raise OSError(message)


def register_receiver_start(db_path: Path) -> bytes:
    """Publish the latest start before scheduling any retryable worker I/O."""
    require_private_parent(db_path.parent)
    path = Path(f"{db_path}{_RECEIVER_LOCK.suffix}")
    fd = open_lock_file_fd(path, _RECEIVER_LOCK)
    if fd is None:
        raise FileNotFoundError
    try:
        require_path_identity(path, os.fstat(fd))
        _, previous = _receiver_sequence(fd)
        # Grow the slot atomically before publishing. A file-size limit
        # leaves the original sequence intact. Never replace the flock inode
        # or retry a short write over a newer contender's ticket.
        if len(previous) < _TICKET_BYTES:
            os.ftruncate(fd, _RECEIVER_SIZE)
        ticket = secrets.token_bytes(_TICKET_BYTES)
        if os.pwrite(fd, ticket, _SEQUENCE_SIZE) != len(ticket):
            message = "incomplete receiver ticket write"
            raise OSError(message)
        return ticket
    finally:
        retire_database_descriptor(fd, database_file=False)


def _write_sequence(fd: int, data: bytes, offset: int) -> None:
    if os.pwrite(fd, data, offset) != len(data):
        message = "incomplete receiver generation write"
        raise OSError(message)
    os.fsync(fd)


def _advance_generation(fd: int, previous: int | None) -> int:
    generation = (secrets.randbits(62) if previous is None else previous) + 1
    if generation >= 1 << 63:
        message = "receiver generation out of range"
        raise OSError(message)
    counter = generation.to_bytes(_SEQUENCE_BYTES, "big")
    if previous is None:
        # Sync the complete counter before publishing it with one byte.
        # The ticket and the inode shared by competing starts stay intact.
        _write_sequence(fd, _PENDING_PREFIX + counter, 0)
        _write_sequence(fd, _SEQUENCE_PREFIX[-1:], len(_SEQUENCE_PREFIX) - 1)
    else:
        _write_sequence(fd, counter, len(_SEQUENCE_PREFIX))
    return generation


def receiver_generation(db_path: Path, ticket: bytes, *, advance: bool) -> int | None:
    """Only the most recently registered start may reserve or claim."""
    require_private_parent(db_path.parent)
    plan = replace(_RECEIVER_LOCK, create=False, exclusive=advance)
    with database_file_lock(db_path, plan) as fd:
        if fd is None:
            raise FileNotFoundError
        generation, latest = _receiver_sequence(fd)
        if len(ticket) != _TICKET_BYTES or ticket != latest:
            return None
        return _advance_generation(fd, generation) if advance else generation


PROBE_HEADER: Final = "X-Health-Bridge-Probe"


@dataclass(frozen=True, slots=True)
class ListenerKey:
    """Only fresh challenge and response tags go on the wire."""

    ticket: bytes = field(repr=False)
    generation: int
    device: int
    inode: int

    def _tag(self, role: str, host: str, port: int, nonce: str) -> str:
        scope = (
            f"hb-listener-v1:{role}:{self.generation}:{self.device}:"
            f"{self.inode}:{host}:{port}:{nonce}"
        )
        return hmac.digest(self.ticket, scope.encode(), "sha256").hex()

    def challenge(self, host: str, port: int) -> tuple[str, str]:
        nonce = secrets.token_hex(32)
        return nonce + "." + self._tag("request", host, port, nonce), self._tag(
            "reply", host, port, nonce
        )

    def reply(self, host: str, port: int, challenge: str) -> str | None:
        if not re.fullmatch(r"[0-9a-f]{64}\.[0-9a-f]{64}", challenge):
            return None
        nonce, tag = challenge.split(".")
        if not hmac.compare_digest(tag, self._tag("request", host, port, nonce)):
            return None
        return self._tag("reply", host, port, nonce)


class ListenerPendingError(ValueError):
    """The latest start ticket does not yet have a committed service row."""


def current_listener_key(db: Path, generation: int) -> ListenerKey:
    """Read the active ticket without creating or repairing lock files."""
    plan = replace(_RECEIVER_LOCK, create=False, exclusive=False, existing_only=True)
    with database_file_lock(db, plan) as fd:
        if fd is None:
            raise FileNotFoundError
        observed, ticket = _receiver_sequence(fd)
        if len(ticket) != _TICKET_BYTES:
            raise ValueError
        if observed is None or observed > generation:
            raise ListenerPendingError
        if generation <= 0 or generation != observed:
            raise ValueError
        entry = db.lstat()
        return ListenerKey(ticket, generation, entry.st_dev, entry.st_ino)
