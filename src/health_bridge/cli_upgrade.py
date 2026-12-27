"""Reconcile only local, already installed software. Never install a package."""

import os
import secrets
import shutil
import sqlite3
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING, Final

from health_bridge import __version__, cli_helper_setup
from health_bridge.cli_client_maintenance import ClientPlan, inspect_clients
from health_bridge.cli_installation import (
    FileIdentity,
    Installation,
    Snapshot,
    State,
    config_directory,
)
from health_bridge.cli_maintenance_plan import ERRORS, Prepared, Result
from health_bridge.cli_service_maintenance import ServicePlan, inspect_service
from health_bridge.cli_setup_lock import SetupTransaction
from health_bridge.cli_tailscale import fingerprint
from health_bridge.connect_probe import stable_entry
from health_bridge.mailbox import helper_lifecycle
from health_bridge.storage._database_lock_files import require_path_identity
from health_bridge.storage._database_migrations import apply_upgrade_steps
from health_bridge.storage._migration_backup_files import DELIVERY_RECEIPT_MIGRATION_ID
from health_bridge.storage._query_database import (
    connect_query_database,
    quiescent_upgrade,
)
from health_bridge.storage.database import MIGRATION_IDS
from health_bridge.storage.sqlite_rows import fetch_one_int, fetch_text_rows

if TYPE_CHECKING:
    from collections.abc import Callable

_GUIDANCE: Final = (
    "To upgrade, verify the release wheel first. Install it with "
    "uv tool install --force /absolute/path/to/verified.whl "
    "then run health-bridge update."
)
_NEWER: Final = "Do not run an older receiver against a newer database."


def _schema(cx: sqlite3.Connection) -> tuple[str, ...]:
    ids = tuple(
        row[0]
        for row in fetch_text_rows(
            cx, "select migration_id from schema_migrations order by migration_id"
        )
    )
    if ids != MIGRATION_IDS[: len(ids)] or fetch_one_int(
        cx, "pragma user_version"
    ) > len(MIGRATION_IDS):
        return ("unknown",)
    return ids


def _helper_ready() -> bool:
    if not cli_helper_setup.supported():
        return False
    try:
        home = Path.home()
        packet = helper_lifecycle.installed_manifest(home)
        return (
            packet.bundle.version == __version__
            and packet.distribution_identity is not None
            and packet.release.tag == f"receiver-v{__version__}"
            and helper_lifecycle.read_helper_status(home=home).code
            == helper_lifecycle.HelperStatusCode.READY
        )
    except (helper_lifecycle.HelperError, OSError, ValueError):
        return False


def _migrate(record: Installation, ids: tuple[str, ...], backup: Path) -> None:
    db = Path(record.db_identity.path)
    # Keep the source descriptor open until SQLite releases its write lock.
    with (
        os.fdopen(
            os.open(db, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb"
        ) as source,
        quiescent_upgrade(db) as cx,
    ):
        record.verify(allow_upgrade=True)
        require_path_identity(db, os.fstat(source.fileno()))
        if _schema(cx) != ids:
            raise ValueError
        fd = os.open(
            backup, os.O_WRONLY | os.O_NOFOLLOW | os.O_CREAT | os.O_EXCL, 0o600
        )
        with os.fdopen(fd, "wb") as target:
            os.fchmod(fd, 0o600)
            shutil.copyfileobj(source, target)
            target.flush()
            os.fsync(fd)
            require_path_identity(backup, os.fstat(fd))
            if os.fstat(fd).st_size != os.fstat(source.fileno()).st_size:
                raise OSError
        folder = os.open(backup.parent, os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            os.fsync(folder)
        finally:
            os.close(folder)
        apply_upgrade_steps(cx, MIGRATION_IDS[len(ids) :])
        if _schema(cx) != MIGRATION_IDS:
            raise ValueError


@dataclass(frozen=True, slots=True)
class Upgrade:
    record: Installation
    current: FileIdentity
    ids: tuple[str, ...]
    clients: tuple[ClientPlan, ...]
    service: ServicePlan | None

    def _kept(self) -> tuple[str, str]:
        return (
            "Receiving stays uninstalled."
            if self.record.retained
            else "Stopped receivers stay stopped.",
            "Health records, paired phone keys and the Mac helper."
            if sys.platform == "darwin"
            else "Health records and paired phone keys.",
        )

    def prepare(self) -> Prepared | Result:
        changes: list[str] = []
        if self.ids != MIGRATION_IDS:
            changes.append("Back up the idle database and upgrade its schema.")
        if (
            self.current != self.record.executable
            or self.record.package_version != __version__
        ):
            changes.extend(
                (
                    f"Previous · {self.record.executable.path}",
                    f"Current · {self.current.path}",
                )
            )
        if self.service and self.service.state == "change":
            changes.append(f"Background receiver · {self.service.label}")
        changes.extend(p.label for p in self.clients if p.state == "change")
        conflicts = tuple(p.label for p in self.clients if p.state == "conflict")
        if conflicts or (self.service and self.service.state == "conflict"):
            return Result(
                "update",
                "unavailable",
                "Review changed or unverified settings before updating.",
                hint=(
                    "For a missing entry or replaced profile, review health-bridge "
                    "disconnect with the original selection. Use --apply to "
                    "clear stale tracking, or review health-bridge uninstall."
                )
                if conflicts
                else "",
                kept=(
                    *conflicts,
                    *(
                        (self.service.label,)
                        if self.service and self.service.state == "conflict"
                        else ()
                    ),
                ),
            )
        if not changes:
            return Result(
                "update",
                "up_to_date",
                f"Local setup matches Health Bridge {__version__}.",
                hint=_GUIDANCE,
            )
        token = fingerprint(
            "update",
            self.record.model_dump(),
            self.current.model_dump(),
            __version__,
            self.ids,
            [p.snapshot for p in self.clients],
            self.service.snapshot if self.service else "",
        )
        return Prepared(
            self.record,
            Result(
                "update",
                "preview",
                f"Apply this update to Health Bridge {__version__}?",
                changes=tuple(changes),
                kept=self._kept(),
                snapshot=token,
            ),
            self.apply,
        )

    def apply(self, tx: SetupTransaction) -> Result:
        done: list[str] = []
        undo: list[tuple[str, Callable[[], None]]] = []
        step = "installation identity"
        try:
            if stable_entry() != self.current:
                raise ValueError
            if self.ids != MIGRATION_IDS:
                step = "database backup and migration"
                backup = (
                    config_directory() / f"before-update-{secrets.token_hex(16)}.sqlite"
                )
                _migrate(self.record, self.ids, backup)
                done.append(f"Schema updated. Private backup · {backup}")
            for client in self.clients:
                if client.state == "change":
                    step = client.label
                    undo.append((step, client.apply()))
                    done.append("Verified · " + step)
            if self.service and self.service.state == "change":
                step = "background receiver"
                undo.append((step, self.service.apply(tx)))
                done.append("Updated the background receiver.")
            step = "installation settings"
            self._finish(tx)
        except ERRORS:
            done.append("Could not finish · " + step)
            for label, revert in reversed(undo):
                try:
                    revert()
                except ERRORS:
                    done.append("Check remaining changes · " + label)
                else:
                    done.append("Restored · " + label)
            return Result(
                "update",
                "partial",
                "Update incomplete. Check the reported steps before retrying.",
                outcomes=tuple(done),
            )
        return Result(
            "update",
            "updated",
            f"Setup now uses Health Bridge {__version__}.",
            outcomes=tuple(done),
        )

    def _finish(self, tx: SetupTransaction) -> None:
        if not tx.saved or stable_entry() != self.current:
            raise ValueError
        with connect_query_database(tx.target, existing_only=True) as cx:
            if _schema(cx) != MIGRATION_IDS:
                raise ValueError
        current = tx.saved.model_copy(
            update={"executable": self.current, "package_version": __version__}
        )
        if tx.saved != current:
            before = tx.saved
            try:
                tx.checkpoint(current)
            except ERRORS:
                if tx.saved == current:
                    tx.checkpoint(before)
                raise


def installed_schema(record: Installation) -> tuple[str, ...]:
    with connect_query_database(
        Path(record.db_identity.path), existing_only=True
    ) as cx:
        record.verify(allow_upgrade=True)
        return _schema(cx)


def plan(source: Snapshot) -> Prepared | Result:
    record = source.installation
    if (
        not record
        or record.removal_pending
        or (
            source.state not in (State.SAVED, State.INTERRUPTED) and not record.retained
        )
    ):
        return Result(
            "update",
            "unavailable",
            "No active setup verified. Run health-bridge doctor.",
        )
    current = stable_entry()
    ids = installed_schema(record)
    if ids == ("unknown",):
        return Result(
            "update",
            "incompatible",
            _NEWER,
            hint="Check the schema and install a compatible verified release.",
        )
    if DELIVERY_RECEIPT_MIGRATION_ID not in ids:
        return Result(
            "update",
            "incompatible",
            "Use the documented delivery receipt migration before updating this setup.",
        )
    if record.retained:
        # A retained store has no services, routes or profiles to activate.
        return Upgrade(record, current, ids, (), None).prepare()
    return _active_plan(record, current, ids)


def _active_plan(
    record: Installation, current: FileIdentity, ids: tuple[str, ...]
) -> Prepared | Result:
    if record.transport == "icloud-mailbox" and not _helper_ready():
        return Result(
            "update",
            "incompatible",
            "Check the matching signed Mailbox helper on the original Mac.",
        )
    service = inspect_service(record, upgrade=True)
    if ids != MIGRATION_IDS and service and not service.stopped:
        return Result(
            "update", "unavailable", "Stop the receiver before upgrading the database."
        )
    client_source = (
        record
        if ids == MIGRATION_IDS
        else record.model_copy(update={"package_version": ""})
    )
    clients = inspect_clients(client_source, upgrade=True)
    return Upgrade(record, current, ids, clients, service).prepare()
