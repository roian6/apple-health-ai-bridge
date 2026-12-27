"""Explicit setup writes serialize installation, target, then storage work."""

import os
import secrets
import signal
from collections.abc import Generator
from contextlib import contextmanager, nullcontext
from pathlib import Path
from typing import Final, final

from health_bridge.cli_installation import (
    MAX_RECORD,
    PENDING,
    RECORD,
    Installation,
    State,
    config_directory,
    executable_identity,
    inspect_installation,
    present,
    read_record,
)
from health_bridge.private_files import PRIVATE_FILE_MODE, ensure_private_directory
from health_bridge.storage._database_lock_files import (
    DatabaseLockPlan,
    FreshDatabase,
    flock,
    require_path_identity,
    reserve_fresh_database,
)
from health_bridge.storage._database_locks import (
    database_file_lock,
    require_outside_storage,
)

_TARGET: Final = DatabaseLockPlan(
    suffix=".setup.lock",
    exclusive=True,
    create=True,
    nonblocking=True,
    lock_database=False,
    optional_lock_file=False,
)


@contextmanager
def checkpoint_phase() -> Generator[None, None, None]:
    """Deliver terminal cancellation after a local effect and its receipt."""
    old = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGINT, signal.SIGTERM})
    try:
        yield
    finally:
        _ = signal.pthread_sigmask(signal.SIG_SETMASK, old)


@final
class SetupTransaction:
    def __init__(
        self,
        folder_fd: int,
        target: Path,
        saved: Installation | None,
        reservation: FreshDatabase | None,
    ) -> None:
        self.folder_fd = folder_fd
        self.target = target
        self.reservation = reservation
        self.saved = saved
        self.previous = read_record(config_directory())
        self.active = True
        self.upgrade_from = saved.executable if saved else None
        self.allow_upgrade = False
        self.maintenance = False

    def _verify(self, record: Installation) -> None:
        if self.allow_upgrade and record.executable not in (
            self.upgrade_from,
            executable_identity(),
        ):
            raise ValueError
        record.verify(allow_upgrade=self.allow_upgrade)

    @checkpoint_phase()
    def checkpoint(self, record: Installation) -> None:
        require_outside_storage()
        if not self.active or self.target != Path(record.db_identity.path):
            raise ValueError
        if self.reservation is not None:
            created = self.reservation.require_identity()
            if (created.st_dev, created.st_ino) != (
                record.db_identity.device,
                record.db_identity.inode,
            ):
                raise ValueError
        if self.saved and (
            self.saved.installation_id != record.installation_id
            or self.saved.db_identity != record.db_identity
        ):
            raise ValueError
        data = record.model_dump_json().encode()
        if len(data) > MAX_RECORD:
            raise ValueError
        validated = Installation.model_validate_json(data)
        self._verify(validated)
        directory = self.folder_fd
        folder = config_directory()
        require_path_identity(folder, os.fstat(directory))
        # Both staging and publication can resume from the verified old
        # record. Never obscure it with the fixed interruption marker.
        pending = PENDING
        if self.saved and (
            self.maintenance
            or any(
                (item.receiving and item.receiving.pending_service)
                or (item.pairing_page and item.pairing_page.pending)
                or (item.added_page and item.added_page.pending)
                or item.transport == "icloud-mailbox"
                for item in (self.saved, validated)
            )
        ):
            pending = f".setup-commit-{secrets.token_hex(16)}"
        self._commit(validated, data, pending, folder)

    def _commit(
        self, validated: Installation, data: bytes, pending: str, folder: Path
    ) -> None:
        directory = self.folder_fd
        fd = os.open(
            pending,
            os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
            PRIVATE_FILE_MODE,
            dir_fd=directory,
        )
        try:
            self._write(fd, folder, pending, data)
            self._verify(validated)
            if self.reservation is not None:
                _ = self.reservation.require_identity()
            require_path_identity(folder, os.fstat(directory))
            os.replace(pending, RECORD, src_dir_fd=directory, dst_dir_fd=directory)
            # Publication happened even if the directory sync fails. A guarded
            # rollback must now compare against exactly these bytes.
            self.previous = data
            self.saved = validated
            os.fsync(directory)
        except (OSError, ValueError):
            if pending != PENDING and present(folder / pending):
                require_path_identity(folder, os.fstat(directory))
                info = os.fstat(fd)
                require_path_identity(folder / pending, info)
                if info.st_uid != os.getuid() or info.st_nlink != 1:
                    raise
                os.unlink(pending, dir_fd=directory)
            raise
        finally:
            os.close(fd)

    def _write(self, fd: int, folder: Path, pending: str, data: bytes) -> None:
        os.fchmod(fd, PRIVATE_FILE_MODE)
        if os.write(fd, data) != len(data):
            raise OSError
        os.fsync(fd)
        require_path_identity(folder / pending, os.fstat(fd))
        if pending != PENDING and present(folder / PENDING):
            raise ValueError
        if os.fstat(fd).st_nlink != 1 or read_record(folder) != self.previous:
            raise ValueError


@contextmanager
def setup_transaction(
    target: Path, *, allow_upgrade: bool = False, maintenance: bool = False
) -> Generator[SetupTransaction, None, None]:
    """Take both nonblocking setup locks before callers enter storage APIs."""
    require_outside_storage()
    target = target.absolute()
    initial = inspect_installation(target, allow_upgrade=allow_upgrade)
    if (
        allow_upgrade or maintenance or initial.state != State.FRESH
    ) and initial.installation is None:
        raise ValueError
    folder = config_directory()
    ensure_private_directory(folder)
    fd = os.open(folder, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        flock(fd, exclusive=True, nonblocking=True)
        require_path_identity(config_directory(), os.fstat(fd))
        snapshot = inspect_installation(target, allow_upgrade=allow_upgrade)
        if snapshot != initial:
            raise ValueError
        with (
            database_file_lock(target, _TARGET),
            (
                reserve_fresh_database(target)
                if snapshot.state == State.FRESH
                else nullcontext()
            ) as reservation,
        ):
            if inspect_installation(
                target, allow_upgrade=allow_upgrade
            ) != snapshot or present(folder / PENDING):
                raise ValueError
            transaction = SetupTransaction(
                fd, target, snapshot.installation, reservation
            )
            transaction.allow_upgrade = allow_upgrade
            transaction.maintenance = maintenance or allow_upgrade
            try:
                yield transaction
            finally:
                transaction.active = False
    finally:
        os.close(fd)
