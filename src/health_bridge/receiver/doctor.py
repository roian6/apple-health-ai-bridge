"""Read-only local receiver diagnostics. Never return raw database strings."""

from __future__ import annotations

import sqlite3
import time
from dataclasses import dataclass, field
from datetime import UTC, datetime
from http import HTTPStatus
from typing import TYPE_CHECKING, Final

from pydantic import TypeAdapter

from health_bridge.receiver.diagnostics import (
    HEARTBEAT_SECONDS,
    WINDOW_MINUTES,
    Reason,
    Route,
    client_version,
)
from health_bridge.receiver.service_generation import ListenerKey, current_listener_key
from health_bridge.storage._database_migrations import migration_was_applied
from health_bridge.storage._query_database import connect_query_database
from health_bridge.storage.sqlite_rows import fetch_one_int

if TYPE_CHECKING:
    from pathlib import Path

_SERVICE: TypeAdapter[tuple[int, int, int, int] | None] = TypeAdapter(
    tuple[int, int, int, int] | None
)
_HTTP = TypeAdapter(list[tuple[str, int, str, int, int, int, int, int]])
_VERSION: TypeAdapter[tuple[str | None] | None] = TypeAdapter(tuple[str | None] | None)
_ACTIVITY = TypeAdapter(
    tuple[
        int, int, int, int, int | None, int | None, int | None, int | None, int | None
    ]
)
_LANES: Final = ("any", "samples", "deletions", "sleep", "workouts")
_DAY: Final = 86400


@dataclass(frozen=True, slots=True)
class Outcome:
    route: Route
    status: HTTPStatus
    reason: Reason
    count: int
    replays: int
    under_100_ms: int
    over_1s: int
    last_at: str


@dataclass(slots=True)
class Report:
    database: str = "ready"
    service: str = "unknown"
    uptime_seconds: int | None = None
    heartbeat_age_seconds: int | None = None
    dropped_events: int = 0
    unattributed_runs_24h: int = 0
    direct_runs_24h: int = 0
    mailbox_runs_24h: int = 0
    failed_runs_24h: int = 0
    empty_runs_24h: int = 0
    last_accepted_age_seconds: dict[str, int | None] = field(default_factory=dict)
    http_24h: list[Outcome] = field(default_factory=list)
    last_client_version: str | None = None
    guidance: list[str] = field(default_factory=list)


def _read_runs(connection: sqlite3.Connection, now: int, report: Report) -> None:
    # Older stores reused fixture basenames as transport labels.
    if not migration_was_applied(connection, "016_receiver_run_origin"):
        report.last_accepted_age_seconds = dict.fromkeys(_LANES)
        report.unattributed_runs_24h = fetch_one_int(
            connection,
            """select count(*) from sync_runs
            where fixture_name in ('receiver','delivery')
            and datetime(finished_at) > datetime('now','-1 day')
            and datetime(finished_at) <= datetime('now')""",
        )
        return
    report.unattributed_runs_24h = fetch_one_int(
        connection,
        """select count(*) from sync_runs where origin is null
        and fixture_name in ('receiver','delivery')
        and datetime(finished_at) > datetime('now','-1 day')
        and datetime(finished_at) <= datetime('now')""",
    )
    # Use server-side commit timestamps, never the batch's client sync window.
    row = _ACTIVITY.validate_python(
        connection.execute(
            """with runs as (
            select cast(strftime('%s', finished_at) as integer) as ts,
                origin, status, sample_count, deleted_record_count,
                sleep_session_count, workout_count
            from sync_runs where origin in ('direct', 'mailbox')
        ), activity as (
            select *, status = 'succeeded' as ok, ts > ? as recent
            from runs where ts <= ?
        )
        select count(*) filter (where recent and ok and origin = 'direct'),
               count(*) filter (where recent and ok and origin = 'mailbox'),
               count(*) filter (where recent and not ok),
               count(*) filter (where recent and ok and sample_count = 0 and
                   deleted_record_count = 0 and sleep_session_count = 0 and
                   workout_count = 0),
               max(ts) filter (where ok),
               max(ts) filter (where ok and sample_count > 0),
               max(ts) filter (where ok and deleted_record_count > 0),
               max(ts) filter (where ok and sleep_session_count > 0),
               max(ts) filter (where ok and workout_count > 0)
        from activity""",
            (now - _DAY, now),
        ).fetchone()
    )
    report.direct_runs_24h, report.mailbox_runs_24h = row[:2]
    report.failed_runs_24h, report.empty_runs_24h = row[2:4]
    report.last_accepted_age_seconds = {
        lane: None if stamp is None else now - stamp
        for lane, stamp in zip(_LANES, row[4:], strict=True)
    }


def _read_service(connection: sqlite3.Connection, now: int, report: Report) -> None:
    row = _SERVICE.validate_python(
        connection.execute(
            """select started_at, heartbeat, stopped, dropped_events
            from receiver_service"""
            if migration_was_applied(connection, "016_receiver_run_origin")
            else "select started_at, heartbeat, stopped, 0 from receiver_service"
        ).fetchone()
    )
    if row is None:
        return
    start, last, stopped, report.dropped_events = row
    if not 0 <= start <= last <= now:
        return
    report.heartbeat_age_seconds = now - last
    if stopped:
        report.service = "stopped"
    elif now - last > 3 * HEARTBEAT_SECONDS:
        report.service = "stale_heartbeat"
    else:
        report.service = "recent_heartbeat"
        report.uptime_seconds = now - start


def read_listener(db: Path) -> ListenerKey:
    """Require an active service row and its current owner-only generation ticket."""
    with connect_query_database(db, existing_only=True) as connection:
        if not migration_was_applied(connection, "017_receiver_service_generation"):
            raise ValueError
        # A start ticket precedes the asynchronous first heartbeat. Distinguish
        # that gap from a stopped or stale heartbeat for the current generation.
        generation = fetch_one_int(
            connection,
            "select coalesce(max(generation), 0) from receiver_service",
        )
        key = current_listener_key(db, generation)
        report = Report()
        _read_service(connection, int(time.time()), report)
        if report.service != "recent_heartbeat":
            raise ValueError
        return key


def _read_http(connection: sqlite3.Connection, now: int, report: Report) -> None:
    minutes = (now // 60 - WINDOW_MINUTES, now // 60)
    rows = _HTTP.validate_python(
        connection.execute(
            """select route, status, reason, sum(count), sum(replays),
                  sum(under_100_ms), sum(over_1s), max(last_at)
           from receiver_http where minute > ? and minute <= ?
           group by route, status, reason order by status, route, reason""",
            minutes,
        ).fetchall()
    )
    for route, status, reason, count, replays, fast, slow, last in rows:
        report.http_24h.append(
            Outcome(
                Route(route),
                HTTPStatus(status),
                Reason(reason),
                count,
                replays,
                fast,
                slow,
                datetime.fromtimestamp(last, UTC).strftime("%Y-%m-%dT%H:%M:%SZ"),
            )
        )
    version = _VERSION.validate_python(
        connection.execute(
            """select client_version from receiver_http
           where minute > ? and minute <= ? and status = 202
           order by last_at desc limit 1""",
            minutes,
        ).fetchone()
    )
    if version:
        report.last_client_version = client_version(version[0])


def _guide(report: Report) -> list[str]:
    hints: list[str] = []
    statuses = {o.status for o in report.http_24h}
    if report.service != "recent_heartbeat":
        hints.append("Check the receiver service and /health on the private route.")
    if report.failed_runs_24h or any(
        status >= HTTPStatus.INTERNAL_SERVER_ERROR for status in statuses
    ):
        hints.append("Check local disk space, database access and service health.")
    if statuses.intersection({HTTPStatus.UNAUTHORIZED, HTTPStatus.FORBIDDEN}):
        hints.append("Verify the paired receiver and active device credential.")
    if HTTPStatus.TOO_MANY_REQUESTS in statuses:
        hints.append("Wait for the pairing retry interval before trying again.")
    if statuses.intersection(
        {
            HTTPStatus.BAD_REQUEST,
            HTTPStatus.UNPROCESSABLE_ENTITY,
            HTTPStatus.REQUEST_ENTITY_TOO_LARGE,
        }
    ):
        hints.append("Check the request format, batch size and client compatibility.")
    if any(
        age is None or age >= _DAY for age in report.last_accepted_age_seconds.values()
    ):
        hints.append(
            "Check Health access and background refresh, unlock and try Sync Now."
        )
    if any(o.replays for o in report.http_24h):
        hints.append(
            "Repeated batches can follow a lost response. Check pending uploads."
        )
    return hints


def read_report(db: Path, *, existing_only: bool = False) -> Report:
    report = Report()
    try:
        with connect_query_database(db, existing_only=existing_only) as connection:
            now = int(time.time())
            _read_runs(connection, now, report)
            if fetch_one_int(
                connection,
                "select count(*) from schema_migrations where migration_id = ?",
                ("015_receiver_diagnostics",),
            ):
                _read_service(connection, now, report)
                _read_http(connection, now, report)
            else:
                report.guidance.append(
                    "Start the updated receiver to enable HTTP counters."
                )
    except (OSError, sqlite3.Error, ValueError, OverflowError):
        return Report(
            database="unavailable",
            guidance=["Check the database path, permissions and locks, then retry."],
        )
    report.guidance.extend(_guide(report))
    if report.unattributed_runs_24h:
        report.guidance.append("Unattributed legacy runs may include fixture imports.")
    if report.dropped_events:
        report.guidance.append("HTTP counts are incomplete. Check storage contention.")
    return report


def render_report(report: Report) -> str:
    uptime = "unknown" if report.uptime_seconds is None else f"{report.uptime_seconds}s"
    lines = [
        f"Database {report.database} | Service {report.service} | Uptime {uptime}",
    ]
    if report.database == "ready":
        lines.extend(
            [
                " | ".join(
                    (
                        "Runs in 24h",
                        f"Direct {report.direct_runs_24h}",
                        f"Mailbox {report.mailbox_runs_24h}",
                        f"Empty {report.empty_runs_24h}",
                        f"Failed {report.failed_runs_24h}",
                        f"Unattributed {report.unattributed_runs_24h}",
                    )
                ),
                "Last accepted | "
                + " | ".join(
                    f"{lane} unknown" if age is None else f"{lane} {age}s ago"
                    for lane, age in report.last_accepted_age_seconds.items()
                ),
                f"Latest client in 24h | {report.last_client_version or 'unknown'}",
                "HTTP in 24h | Accepted batches and errors",
                f"Dropped observations this service run | {report.dropped_events}",
            ]
        )
        if not report.http_24h:
            lines.append("  No observations recorded")
        lines.extend(
            " | ".join(
                (
                    f"  {o.route} {int(o.status)} {o.reason} x{o.count}",
                    f"Replays {o.replays}",
                    f"Last {o.last_at}",
                )
            )
            for o in report.http_24h
        )
    lines.extend(f"- {hint}" for hint in report.guidance)
    return "\n".join(lines)
