"""Local-only diagnostics shared by plain, JSON and guided presentation."""

import io
import json
import os
import sys
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Literal, TypedDict

from health_bridge.cli_installation import (
    Installation,
    Snapshot,
    State,
    inspect_installation,
)
from health_bridge.cli_invocation import doctor_retry_command, installed_command
from health_bridge.cli_setup_launchd import external_mailbox_running
from health_bridge.receiver.doctor import read_report
from health_bridge.storage._database_migrations import migration_was_applied
from health_bridge.storage._query_database import (
    DatabaseReadError,
    connect_query_database,
)
from health_bridge.storage.sqlite_rows import fetch_one_int


@dataclass(frozen=True, slots=True)
class Diagnosis:
    installation: State
    database: str
    service: str = "unknown"
    heartbeat_age_seconds: int | None = None
    last_accepted_age_seconds: int | None = None
    paired_devices: int | None = None


def diagnose(db: "Path | None" = None, *, records_only: bool = False) -> Diagnosis:
    snapshot = inspect_installation(db)
    state = snapshot.state
    if state == State.FRESH and db is None:
        # Process evidence is a fallback only when there is no database to check.
        if external_mailbox_running(None):
            return Diagnosis(state, "unverified", "external_mailbox_running")
        return Diagnosis(state, "absent")
    if state in (State.INCOMPATIBLE, State.AMBIGUOUS) or (
        state == State.INTERRUPTED and snapshot.installation is None
    ):
        return Diagnosis(state, "unverified")
    try:
        return _observe(snapshot, records_only=records_only)
    except DatabaseReadError as exc:
        return Diagnosis(state, exc.reason)
    except (ValueError, OSError, RuntimeError):
        return Diagnosis(state, "unavailable")


def _observe(snapshot: Snapshot, *, records_only: bool) -> Diagnosis:
    db = snapshot.db
    with connect_query_database(db, existing_only=True) as connection:
        if snapshot.installation is not None:
            snapshot.installation.verify(allow_upgrade=snapshot.installation.retained)
        report = read_report(db, existing_only=True)
        if report.database != "ready":
            raise DatabaseReadError
        count = None
        if migration_was_applied(connection, "005_pairing_devices"):
            count = fetch_one_int(
                connection,
                """select count(distinct d.receiver_device_id)
                from receiver_devices d
                join receiver_token_devices using(receiver_device_id)
                join receiver_tokens t using(receiver_token_id)
                where d.revoked_at is null and t.revoked_at is null""",
            )
        if inspect_installation(db) != snapshot:
            raise DatabaseReadError
        settings = snapshot.installation.receiving if snapshot.installation else None
        service = "stopped" if settings and settings.stopped else report.service
        return Diagnosis(
            snapshot.state,
            "ready",
            service,
            report.heartbeat_age_seconds,
            min(
                (
                    age
                    for lane, age in report.last_accepted_age_seconds.items()
                    if lane in {"samples", "workouts", "sleep"} and age is not None
                ),
                default=None,
            )
            if records_only
            else report.last_accepted_age_seconds.get("any"),
            count,
        )


def _age(seconds: int | None) -> str:
    if seconds is None:
        return "unknown"
    for unit, scale in (("d", 86400), ("h", 3600), ("m", 60), ("s", 1)):
        if seconds >= scale:
            return f"{seconds // scale}{unit} ago"
    return "just now"


@dataclass(frozen=True, slots=True)
class Advice:
    tone: Literal["success", "warning", "error", "info"]
    headline: str
    hint: str
    action: tuple[str, ...] = ("doctor",)


def _advice(result: Diagnosis, record: Installation | None = None) -> Advice:
    if result.service == "external_mailbox_running":
        return Advice(
            "warning",
            "An external Mailbox LaunchAgent is running",
            (
                "It may use a different database. Sync health is unverified. "
                "Review the existing job before upgrading. See "
                "https://github.com/roian6/apple-health-ai-bridge/blob/main/docs/"
                "icloud-mailbox-service.md#upgrade-or-reconfigure"
            ),
            (),
        )
    if result.database == "absent":
        return Advice(
            "info",
            "Not set up yet",
            "Run setup to connect your iPhone.",
            ("setup",),
        )
    if result.installation == State.INTERRUPTED and result.database in {
        "ready",
        "unverified",
    }:
        return Advice(
            "warning" if result.database == "ready" else "error",
            "Setup was interrupted",
            "Resume where you left off.",
            ("setup",),
        )
    if result.database != "ready":
        return _unavailable(result)
    return _ready_advice(result, record)


def _ready_advice(result: Diagnosis, record: Installation | None) -> Advice:
    state = result.installation
    if state == State.UNOWNED:
        return Advice(
            "info",
            "Existing receiver found",
            "Managed outside this CLI. Check your usual service manager.",
            (),
        )
    if state == State.RETAINED:
        return Advice(
            "info",
            "Receiver data retained",
            "Previous records were kept. Run setup to restore receiving.",
            ("setup",),
        )
    if state != State.SAVED:
        return Advice(
            "warning",
            {
                State.HISTORICAL: "Earlier setup found",
                State.INTERRUPTED: "Setup was interrupted",
            }[state],
            "Check the original installation before making changes.",
        )
    if result.service != "recent_heartbeat":
        return _stopped_advice(result, record)
    return _phone_advice(result)


def _phone_advice(result: Diagnosis) -> Advice:
    if result.paired_devices == 0:
        return Advice(
            "warning",
            "No phones paired",
            "Pair your iPhone to start syncing.",
            ("setup",),
        )
    if result.paired_devices and result.last_accepted_age_seconds is None:
        return Advice(
            "info",
            "Paired — waiting for your first sync",
            (
                "Open Health Bridge for AI on your iPhone, tap Allow Health Access, "
                "and tap Sync Now."
            ),
            (),
        )
    return Advice("success", "Receiver is running", "", ())


def _stopped_advice(result: Diagnosis, record: Installation | None) -> Advice:
    title = (
        "Receiver stopped" if result.service == "stopped" else "Receiver may be stopped"
    )
    if record and record.transport == "icloud-mailbox":
        return Advice(
            "warning",
            title,
            "Check the Mac receiver.",
            ("mailbox", "service", "status"),
        )
    if (
        record
        and record.receiving
        and record.receiving.background
        and record.service_receipt
    ):
        return Advice("warning", title, "Start the background receiver.", ("start",))
    return Advice("warning", title, "Run setup to review manual receiving.", ("setup",))


def _unavailable(result: Diagnosis) -> Advice:
    if result.database == "unverified":
        return Advice(
            "error",
            "Installation needs a compatible version"
            if result.installation == State.INCOMPATIBLE
            else "Cannot verify this installation",
            "Check the database path, owner and permissions before retrying.",
        )
    headline, hint = {
        "busy": (
            "Receiver database is busy",
            "Another process holds the database lock. Wait for it to finish and retry.",
        ),
        "wal": (
            "Database has an active or unfinished write log",
            "Check for WAL files or a read-only folder. Keep the write log intact.",
        ),
        "missing_lifecycle_lock": (
            "Database safety lock is missing",
            "Check the original location and lock files with the receiver owner.",
        ),
    }.get(
        result.database,
        (
            "Cannot read the receiver database",
            "Check the database path and permissions, then retry.",
        ),
    )
    return Advice("error", headline, hint)


def details(result: Diagnosis) -> list[str]:
    if result.database != "ready":
        return []
    paired = "unknown" if result.paired_devices is None else str(result.paired_devices)
    active = "Active" if result.service == "recent_heartbeat" else "Last active"
    return [
        f"{active} · {_age(result.heartbeat_age_seconds)}",
        "Last sync · "
        + (
            "none yet"
            if result.last_accepted_age_seconds is None
            else _age(result.last_accepted_age_seconds)
        ),
        f"Paired phones · {paired}",
    ]


class View(TypedDict):
    tone: str
    headline: str
    details: list[str]
    hint: str
    command: str


def presentation(db: "Path | None") -> View:
    result = diagnose(db, records_only=True)
    record = inspect_installation(
        db, allow_upgrade=result.installation == State.AMBIGUOUS
    ).installation
    if record and record.removing:
        advice = Advice(
            "error",
            "Removal was interrupted",
            "Review the remaining setup.",
            ("uninstall", "--json"),
        )
    elif result.installation == State.AMBIGUOUS and record:
        advice = Advice(
            "error",
            "The installed receiver changed",
            "Review the new installed path.",
            ("update", "--json"),
        )
    else:
        advice = _advice(result, record)
    command = ""
    hint = advice.hint
    if advice.action:
        try:
            if advice.action == ("doctor",):
                command = doctor_retry_command(db)
            elif not os.getenv("XDG_CONFIG_HOME") or os.getenv(
                "XDG_CONFIG_HOME"
            ) == str(Path.home() / ".config"):
                command = installed_command(*advice.action)
        except (ValueError, OSError, RuntimeError):
            command = ""
        if not command:
            hint += " Use the original terminal with the same settings."
    return {
        "tone": advice.tone,
        "headline": advice.headline,
        "details": details(result),
        "hint": hint,
        "command": command,
    }


def _write(text: str) -> bool:
    if sys.stdout is None or sys.stdout.closed:
        return False
    try:
        fd = sys.stdout.fileno()
    except io.UnsupportedOperation:
        return sys.stdout.write(text) == len(text)
    data = text.encode()
    return os.write(fd, data) == len(data)


def run_doctor(db: "Path | None", *, as_json: bool) -> int:
    try:
        if as_json:
            result = diagnose(db)
            text = json.dumps({"schema_version": 1, **asdict(result)})
            failed = _advice(result).tone == "error"
        else:
            from health_bridge.cli_ui_launcher import launch  # noqa: PLC0415

            status = launch(doctor=True, db=db)
            if status is not None:
                return status
            view = presentation(db)
            text = "\n".join(
                filter(
                    None,
                    (
                        view["headline"],
                        *view["details"],
                        view["hint"],
                        view["command"],
                    ),
                )
            )
            failed = view["tone"] == "error"
        return int(not _write(text + "\n") or failed)
    except (ValueError, OSError):
        return 1
