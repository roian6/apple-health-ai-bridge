"""Durable startup order for receiver diagnostics, independent of wall time."""

import os
import secrets
from dataclasses import replace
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


def _receiver_sequence(fd: int) -> tuple[int, bytes]:
    data = os.pread(fd, _RECEIVER_SIZE + 1, 0)
    header, ticket = data[:_SEQUENCE_SIZE], data[_SEQUENCE_SIZE:]
    # A short first write leaves a zero-filled header. An interrupted
    # upgrade leaves the complete legacy sequence followed by a short ticket.
    if not data or (
        0 < len(ticket) <= _TICKET_BYTES and header == bytes(_SEQUENCE_SIZE)
    ):
        return secrets.randbits(62), ticket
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
        if not advance:
            return generation
        generation += 1
        if generation >= 1 << 63:
            message = "receiver generation out of range"
            raise OSError(message)
        data = _SEQUENCE_PREFIX + generation.to_bytes(_SEQUENCE_BYTES, "big")
        if os.pwrite(fd, data, 0) != len(data):
            message = "incomplete receiver generation write"
            raise OSError(message)
        os.fsync(fd)
        return generation
