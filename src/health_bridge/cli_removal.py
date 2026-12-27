"""Remove only receipt-verified setup components and keep the store in place."""

import secrets
import sys
from dataclasses import dataclass, replace
from typing import Final

from health_bridge import __version__
from health_bridge.cli_client_maintenance import ClientPlan, inspect_clients
from health_bridge.cli_installation import Installation, Snapshot, State
from health_bridge.cli_maintenance_plan import ERRORS, Prepared, Result
from health_bridge.cli_routes import rollback
from health_bridge.cli_service import PORT
from health_bridge.cli_service_maintenance import ServicePlan, inspect_service
from health_bridge.cli_setup_lock import SetupTransaction
from health_bridge.cli_setup_pairing import owned_page, retire_page
from health_bridge.cli_tailscale import (
    HTTPS_PORT,
    ServeResult,
    ServeState,
    discover,
    fingerprint,
    read_receipt,
    receipt_matches,
)
from health_bridge.cli_upgrade import installed_schema
from health_bridge.connect_probe import stable_entry
from health_bridge.storage.database import MIGRATION_IDS

_KEPT: Final = (
    "Health database, synced records and paired phone keys",
    "Private backups, Mac helper and installed software",
    "Other services, borrowed routes and unowned settings",
)


def _route(record: Installation) -> ServeResult | None:
    settings = record.receiving
    if not settings or settings.route != "tailscale" or not settings.create_serve:
        return None
    current = discover(PORT)
    if current.state == ServeState.REQUIRED:
        if not record.route_receipt:
            return None
        # Off was verified and its receipt removed but the installation
        # checkpoint failed. Never replay off against another listener.
        if (
            record.removal_pending
            and settings.upload == f"https://{current.hostname}:{HTTPS_PORT}/v1/batches"
            and current.target == f"http://127.0.0.1:{PORT}"
        ):
            return current
    if current.state == ServeState.PENDING and record.route_receipt:
        proof, _ = read_receipt()
        if receipt_matches(
            proof, record.route_receipt, replace(current, state=ServeState.BORROWED)
        ):
            current = replace(
                current, state=ServeState.OWNED, receipt_id=record.route_receipt
            )
    if (
        current.state != ServeState.OWNED
        or not record.route_receipt
        or current.receipt_id != record.route_receipt
        or current.target != f"http://127.0.0.1:{PORT}"
        or settings.host != "127.0.0.1"
        or settings.upload != f"https://{current.hostname}:{HTTPS_PORT}/v1/batches"
    ):
        raise ValueError
    return current


def _restore(record: Installation) -> Prepared | Result:
    settings = record.receiving
    native = record.transport == "icloud-mailbox"
    if (
        not record.retained
        or (native and sys.platform != "darwin")
        or (not native and not settings)
    ):
        return Result(
            "restore", "conflict", "Check the retained setup on its original computer."
        )
    current = stable_entry()
    if installed_schema(record) != MIGRATION_IDS:
        return Result(
            "restore",
            "conflict",
            "Review health-bridge update before restoring this database.",
        )
    automatic = native or bool(settings and settings.background)
    view = Result(
        "restore",
        "preview",
        "Previous health records and paired phones were kept on this computer.",
        changes=(f"Use this verified installation · {current.path}",)
        if current != record.executable
        else (),
        snapshot=fingerprint(
            "restore", record.model_dump(), current.model_dump(), __version__
        ),
    )

    def restore(tx: SetupTransaction) -> Result:
        restored = settings
        if settings:
            restored = settings.model_copy(update={"stopped": False})
            if settings.create_serve:
                route = discover(PORT)
                if (
                    route.state != ServeState.REQUIRED
                    or settings.upload
                    != f"https://{route.hostname}:{HTTPS_PORT}/v1/batches"
                ):
                    return Result(
                        "restore",
                        "conflict",
                        "Review the previous private route before restoring.",
                    )
                restored = restored.model_copy(
                    update={
                        "route_snapshot": route.snapshot,
                        "route_scope": route.other_settings,
                    }
                )
        if stable_entry() != current or installed_schema(record) != MIGRATION_IDS:
            raise ValueError
        tx.checkpoint(
            record.model_copy(
                update={
                    "executable": current,
                    "package_version": __version__,
                    "phase": "interrupted",
                    "receiving": restored,
                    "service_receipt": secrets.token_hex(16) if automatic else None,
                }
            )
        )
        return Result(
            "restore", "restored", "Continuing setup with the retained database."
        )

    return Prepared(record, view, restore)


@dataclass(frozen=True, slots=True)
class Removal:
    record: Installation
    route: ServeResult | None
    service: ServicePlan | None
    clients: tuple[ClientPlan, ...]
    pages: tuple[bool, ...]

    def prepare(self) -> Prepared:
        changes: list[str] = []
        kept: list[str] = list(_KEPT)
        if self.route:
            changes.append(
                f"Tailscale Serve · https://{self.route.hostname}:{HTTPS_PORT}"
            )
        if self.service:
            changes.append(f"Background receiver · {self.service.label}")
        for client in self.clients:
            if client.state == "change":
                changes.append("Remove entry · " + client.label)
            elif client.state == "retire":
                changes.append("Clear stale tracking only · " + client.label)
                kept.append(
                    "External profile left untouched. Check its access separately."
                )
            else:
                kept.append("Changed or unverified · " + client.label)
        changes.extend(
            "Additional phone pairing page" if added else "Primary pairing page"
            for added in self.pages
        )
        if self.pages:
            changes.append(
                "Revoke unused pairing invitations. Paired phones keep their keys."
            )
        changes.append("Active setup settings")
        snapshot = fingerprint(
            "uninstall",
            self.record.model_dump(),
            # Re-plan under lock with the same verified replacement. Keep
            # the original identity for checking all outstanding receipts.
            stable_entry().model_dump() if self.record.removing else None,
            self.route.snapshot if self.route else "",
            self.service.snapshot if self.service else "",
            [p.snapshot for p in self.clients],
            self.pages,
        )
        return Prepared(
            self.record,
            Result(
                "uninstall",
                "preview",
                "Remove the setup managed on this computer?",
                changes=tuple(changes),
                kept=tuple(kept),
                snapshot=snapshot,
            ),
            self.apply,
        )

    def _stop(self, tx: SetupTransaction, done: list[str]) -> None:
        if self.route:
            if _route(self.record) != self.route:
                raise ValueError
            if self.route.state == ServeState.REQUIRED:
                done.append("Confirmed the private Serve listener is already off.")
            elif (
                rollback(PORT, self.route.receipt_id, confirmed=True).state
                == ServeState.REMOVED
            ):
                done.append("Removed the private Serve listener.")
            else:
                raise ValueError
            if not tx.saved:
                raise ValueError
            tx.checkpoint(tx.saved.model_copy(update={"route_receipt": None}))
        if self.service:
            _ = self.service.apply(tx)
            done.append("Removed the background receiver.")

    def _remove_clients(self, done: list[str]) -> bool:
        failed = False
        for client in self.clients:
            if client.state not in {"change", "retire"}:
                failed = True
                done.append("Kept changed or unverified profile · " + client.label)
                continue
            try:
                _ = client.apply()
            except ERRORS:
                failed = True
                done.append("Check profile · " + client.label)
            else:
                if client.state == "retire":
                    done.append(
                        "Cleared stale tracking only · "
                        + client.label
                        + ". External or missing profile left untouched. "
                        + "Check its access separately."
                    )
                else:
                    done.append("Removed entry · " + client.label)
        return failed

    def apply(self, tx: SetupTransaction) -> Result:
        done: list[str] = []
        failed = False
        component = "installation settings"
        try:
            # Never let a bare setup re-arm a partially removed service.
            if not self.record.removal_pending:
                tx.checkpoint(
                    self.record.model_copy(
                        update={"phase": "interrupted", "removal_pending": True}
                    )
                )
            component = (
                "private Serve listener" if self.route else "background receiver"
            )
            self._stop(tx, done)
            failed = self._remove_clients(done)
            component = "private pairing pages"
            if not tx.saved:
                raise ValueError
            record = tx.saved
            for added in self.pages:
                record = retire_page(record, added=added)
                done.append(
                    "Cleared additional pairing page."
                    if added
                    else "Cleared primary pairing page."
                )
            component = "installation settings"
            tx.checkpoint(
                record.model_copy(
                    update={
                        "phase": "interrupted" if failed else "retained",
                        "removal_pending": failed,
                        "mailbox_binding": record.mailbox_binding if failed else None,
                    }
                )
            )
        except ERRORS:
            failed = True
            if self.route and done:
                component = (
                    "background receiver"
                    if self.service and len(done) == 1
                    else component
                )
            done.append(f"Could not finish removing {component}.")
        return Result(
            "uninstall",
            "partial" if failed else "removed",
            "Removal needs attention." if failed else "Owned setup removed.",
            kept=_KEPT,
            outcomes=tuple(done),
            hint="Review the remaining items and retry health-bridge uninstall."
            if failed
            else "Run health-bridge setup to restore receiving.",
        )


def plan(source: Snapshot, *, restore: bool) -> Prepared | Result:  # noqa: PLR0911
    record = source.installation
    if restore:
        if not record:
            return Result("restore", "conflict", "Cannot verify the retained setup.")
        return _restore(record)
    if source.state in {State.RETAINED, State.FRESH}:
        return Result(
            "uninstall", "nothing_to_remove", "No active setup to remove.", kept=_KEPT
        )
    if not record or source.state not in {State.SAVED, State.INTERRUPTED}:
        return Result(
            "uninstall",
            "conflict",
            "No verified setup here. Check health-bridge doctor.",
            kept=_KEPT,
        )
    service = inspect_service(record, upgrade=False)
    if service and service.state != "change":
        return Result(
            "uninstall",
            "conflict",
            "Cannot verify the background receiver. Check your service manager.",
            kept=_KEPT,
        )
    try:
        route = _route(record)
        pages = tuple(
            added
            for added in (False, True)
            if (page := record.selected(added=added)) and owned_page(record, page)
        )
    except ERRORS:
        return Result(
            "uninstall",
            "conflict",
            "A private route or pairing page changed. Review it before removal.",
            kept=_KEPT,
        )
    clients = inspect_clients(record, upgrade=False)
    return Removal(record, route, service, clients, pages).prepare()
