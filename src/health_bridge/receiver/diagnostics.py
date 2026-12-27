"""Local HTTP observations. Only closed categories and structural counts leave here."""

from __future__ import annotations

import hashlib
import secrets
import sqlite3
import time
from collections import OrderedDict
from contextlib import suppress
from dataclasses import dataclass, field
from datetime import UTC, datetime
from enum import StrEnum
from http import HTTPStatus
from queue import Empty, Full, Queue
from threading import Event, Lock, Thread
from typing import TYPE_CHECKING, Final, final

from health_bridge.receiver.diagnostic_log import DiagnosticLog
from health_bridge.receiver.service_generation import (
    ListenerKey,
    receiver_generation,
    register_receiver_start,
)
from health_bridge.storage._database_descriptors import (
    DiagnosticDeferredError,
    background_diagnostic_admission,
    background_diagnostic_headroom_available,
)
from health_bridge.storage.database import connect_database

if TYPE_CHECKING:
    from pathlib import Path

    from health_bridge.storage.models import IngestResult

_MAX_REPLAYS: Final = 512
_KNOWN_BUILDS: Final = (
    "iOS/1.2.2-b57",
    "iOS/1.2.3-b58",
    "iOS/1.2.4-b59",
    "iOS/1.2.4-b60",
)
_FAST_MS: Final = 100
_SLOW_MS: Final = 1000
WINDOW_MINUTES: Final = 1440
HEARTBEAT_SECONDS: Final = 30


class Route(StrEnum):
    BATCHES = "batches"
    PAIRING = "pairing"
    HEALTH = "health"
    CAPABILITIES = "capabilities"
    OTHER = "other"


class Reason(StrEnum):
    ACCEPTED = "accepted"
    INVALID_LENGTH = "invalid_length"
    UNAUTHORIZED = "unauthorized"
    PRINCIPAL_MISMATCH = "principal_mismatch"
    NOT_FOUND = "not_found"
    CONFLICT = "conflict"
    TOO_LARGE = "too_large"
    INVALID_PAYLOAD = "invalid_payload"
    RATE_LIMITED = "rate_limited"
    PAIRING_INVALID = "pairing_invalid"
    STORAGE_UNAVAILABLE = "storage_unavailable"
    AUTH_UNAVAILABLE = "auth_unavailable"
    SERVICE_UNAVAILABLE = "service_unavailable"
    PROTOCOL_ERROR = "protocol_error"


_REASONS: Final = {
    HTTPStatus.ACCEPTED: Reason.ACCEPTED,
    HTTPStatus.UNAUTHORIZED: Reason.UNAUTHORIZED,
    HTTPStatus.FORBIDDEN: Reason.PRINCIPAL_MISMATCH,
    HTTPStatus.NOT_FOUND: Reason.NOT_FOUND,
    HTTPStatus.CONFLICT: Reason.CONFLICT,
    HTTPStatus.LENGTH_REQUIRED: Reason.INVALID_LENGTH,
    HTTPStatus.REQUEST_ENTITY_TOO_LARGE: Reason.TOO_LARGE,
    HTTPStatus.UNPROCESSABLE_ENTITY: Reason.INVALID_PAYLOAD,
    HTTPStatus.TOO_MANY_REQUESTS: Reason.RATE_LIMITED,
    HTTPStatus.INTERNAL_SERVER_ERROR: Reason.STORAGE_UNAVAILABLE,
    HTTPStatus.SERVICE_UNAVAILABLE: Reason.SERVICE_UNAVAILABLE,
}


def client_version(value: str | None) -> str | None:
    return next((label for label in _KNOWN_BUILDS if value == label), None)


@dataclass(frozen=True, slots=True)
class BatchSummary:
    sample_count: int
    deleted_record_count: int
    sleep_session_count: int
    workout_count: int
    fingerprint: bytes = field(repr=False)
    client_version: str | None


@dataclass(frozen=True, slots=True)
class Observation:
    route: Route
    status: HTTPStatus
    duration_ms: int
    reason_override: Reason | None = None
    batch: BatchSummary | None = None

    @property
    def reason(self) -> Reason:
        if self.reason_override is not None:
            return self.reason_override
        if self.route is Route.HEALTH:
            return Reason.SERVICE_UNAVAILABLE
        return _REASONS.get(self.status, Reason.PROTOCOL_ERROR)


_UPSERT: Final = """
insert into receiver_http (
    minute, route, status, reason, count, replays, under_100_ms, over_1s,
    last_at, client_version
) values (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
on conflict (minute, route, status, reason) do update set
    count = count + excluded.count, replays = replays + excluded.replays,
    under_100_ms = under_100_ms + excluded.under_100_ms,
    over_1s = over_1s + excluded.over_1s,
    client_version = case when excluded.last_at >= last_at
        then excluded.client_version else client_version end,
    last_at = max(last_at, excluded.last_at)
"""


def _prune_http(connection: sqlite3.Connection) -> None:
    # Use the write transaction's clock so a delayed worker cannot expire a
    # newer minute written by another thread.
    _ = connection.execute(
        """delete from receiver_http
        where minute <= strftime('%s', 'now') / 60 - ?
           or minute > strftime('%s', 'now') / 60""",
        (WINDOW_MINUTES,),
    )


_CAPACITY: Final = 256
_POLL_SECONDS: Final = 0.05
_FLUSH_SECONDS: Final = 0.2
_DRAIN_SECONDS: Final = 0.5
# A reader can pin every validation descriptor until its scope ends.
# Even one diagnostic open can displace an upload. Wait for all slots.
_MIN_FREE_SLOTS: Final = 256


@dataclass(slots=True)
class _Bucket:
    count: int = 0
    replays: int = 0
    fast: int = 0
    slow: int = 0
    last_at: int = 0
    version: str | None = None


_Buckets = dict[tuple[int, Route, HTTPStatus, Reason], _Bucket]


@final
class ReceiverDiagnostics:
    """A bounded producer queue with one owner for I/O, replay state and rollups."""

    def __init__(self, db: Path) -> None:
        self.db_path = db
        self._database: tuple[int, int] | None = None
        self._ticket: bytes | None = None
        self._generation: int | None = None
        with suppress(OSError):
            self._ticket = register_receiver_start(db)
            info = db.lstat()
            self._database = (info.st_dev, info.st_ino)
        self._started = int(time.time())
        self._pulse = self._started
        self._next_heartbeat = 0.0
        self._saved_pulse = 0
        self._key = secrets.token_bytes(32)
        self._recent: OrderedDict[bytes, None] = OrderedDict()
        self._queue: Queue[tuple[int, Observation]] = Queue(_CAPACITY)
        self._pending: _Buckets = {}
        self._state = Lock()
        self._overflows = 0
        self._dropped = 0
        self._storage_losses = 0
        self._stop = Event()
        self._cancelled = Event()
        self._deadline = 0.0
        self._log = DiagnosticLog()
        self._thread = Thread(target=self._run, daemon=True)
        self._thread.start()

    def listener_reply(self, host: str, port: int, challenge: str) -> str | None:
        if (
            not self._database
            or self._generation is None
            or self._ticket is None
            or self._stop.is_set()
            or self._cancelled.is_set()
        ):
            return None
        key = ListenerKey(self._ticket, self._generation, *self._database)
        return key.reply(host, port, challenge)

    def accepted(
        self,
        result: IngestResult,
        body: bytes,
        installation_hash: str | None,
        user_agent: str | None,
    ) -> BatchSummary:
        # Only the process-local key and digest participate in replay detection.
        digest = hashlib.blake2b(key=self._key)
        digest.update((installation_hash or "").encode())
        digest.update(body)
        return BatchSummary(
            result.sample_count,
            result.deleted_record_count,
            result.sleep_session_count,
            result.workout_count,
            digest.digest(),
            client_version(user_agent),
        )

    def heartbeat(self) -> None:
        with self._state:
            now = time.monotonic()
            if not self._stop.is_set() and now >= self._next_heartbeat:
                self._next_heartbeat = now + HEARTBEAT_SECONDS
                self._pulse = int(time.time())

    def close(self) -> None:
        # Stop admission before the final drain. Never hold the producer lock
        # across I/O or join, even when multiple callers close concurrently.
        with self._state:
            if not self._stop.is_set():
                self._deadline = time.monotonic() + _DRAIN_SECONDS
                self._pulse = int(time.time())
                self._stop.set()
        self._thread.join(timeout=max(0.0, self._deadline - time.monotonic()))
        self._cancelled.set()

    def record(self, event: Observation) -> None:
        with self._state:
            if self._stop.is_set() or self._cancelled.is_set():
                return
            try:
                self._queue.put_nowait((int(time.time()), event))
            except Full:
                self._overflows += 1

    def _replay(self, batch: BatchSummary) -> int:
        key = batch.fingerprint
        repeat = key in self._recent
        self._recent[key] = None
        self._recent.move_to_end(key)
        if len(self._recent) > _MAX_REPLAYS:
            _ = self._recent.popitem(last=False)
        return int(repeat)

    def _aggregate(self, now: int, event: Observation) -> None:
        key = (now // 60, event.route, event.status, event.reason)
        # A prolonged deferral can span arbitrarily many UTC minutes.
        if key not in self._pending and len(self._pending) >= _CAPACITY:
            self._storage_losses += 1
            return
        row = self._pending.setdefault(key, _Bucket())
        batch = event.batch
        replay = self._replay(batch) if batch else 0
        row.count += 1
        row.replays += replay
        row.fast += int(event.duration_ms < _FAST_MS)
        row.slow += int(event.duration_ms > _SLOW_MS)
        row.last_at = now
        row.version = client_version(batch.client_version) if batch else None
        if not self._log.admit(
            f"{event.route}/{event.status}/{event.reason}", event.status
        ):
            return
        fields: dict[str, str | int | None] = {
            "timestamp": datetime.fromtimestamp(now, UTC).strftime(
                "%Y-%m-%dT%H:%M:%SZ"
            ),
            "route": event.route,
            "status": event.status,
            "reason": event.reason,
            "duration_ms": event.duration_ms,
        }
        if batch:
            fields.update(
                sample_count=batch.sample_count,
                deleted_record_count=batch.deleted_record_count,
                sleep_session_count=batch.sleep_session_count,
                workout_count=batch.workout_count,
                replay_count=replay,
                client_version=row.version,
            )
        self._log.event(fields, accepted=batch is not None)

    def _reserve_generation(self) -> None:
        # Leave events in the bounded queue during contention. Reuse the
        # original ticket so a delayed retry cannot supersede a later start.
        if self._ticket is None:
            return
        while not self._cancelled.is_set():
            try:
                self._generation = receiver_generation(
                    self.db_path, self._ticket, advance=True
                )
            except BlockingIOError:
                if self._stop.is_set():
                    return
                _ = self._stop.wait(_POLL_SECONDS)
            except OSError:
                return
            else:
                if self._generation is None:
                    self._cancelled.set()
                return

    def _run(self) -> None:
        starting = True
        next_flush = time.monotonic() + _FLUSH_SECONDS
        while not self._cancelled.is_set():
            stopped = not starting and self._stop.wait(_POLL_SECONDS)
            try:
                if starting:
                    # Claim before the first log event. A busy database can
                    # be retried by a later flush while still serving.
                    starting = False
                    with suppress(sqlite3.Error, OSError):
                        self._reserve_generation()
                        self._save({}, stopped=False)
                else:
                    self._collect()
                    if stopped or time.monotonic() >= next_flush:
                        self._flush(stopped=stopped)
                        next_flush = time.monotonic() + _FLUSH_SECONDS
            except Exception:  # noqa: BLE001 - never disclose worker tracebacks.
                with suppress(Exception):
                    self._log.warning("diagnostics_unavailable")
            if stopped:
                return

    def _collect(self) -> None:
        for _ in range(_CAPACITY):
            if self._cancelled.is_set():
                return
            try:
                now, event = self._queue.get_nowait()
            except Empty:
                break
            self._aggregate(now, event)

    def _flush(self, *, stopped: bool) -> None:
        with self._state:
            overflows = self._overflows
        previous = self._dropped
        self._dropped = overflows + self._storage_losses
        if (
            self._pending
            or stopped
            or self._pulse != self._saved_pulse
            or previous != self._dropped
        ):
            try:
                self._save(self._pending, stopped=stopped)
            except (sqlite3.Error, OSError):
                had_rows = bool(self._pending)
                self._storage_losses += sum(row.count for row in self._pending.values())
                self._pending.clear()
                self._dropped = overflows + self._storage_losses
                self._log.warning(
                    "counters_unavailable" if had_rows else "heartbeat_unavailable"
                )
                if stopped and had_rows:
                    self._save_final_pulse()
        if not self._cancelled.is_set():
            self._log.summarize(self._dropped - previous, stopped=stopped)

    def _save_final_pulse(self) -> None:
        try:
            self._save({}, stopped=True)
        except (sqlite3.Error, OSError):
            self._log.warning("heartbeat_unavailable")

    def _save(self, rows: _Buckets, *, stopped: bool) -> None:
        if self._cancelled.is_set():
            return
        if background_diagnostic_headroom_available(min_free_slots=_MIN_FREE_SLOTS):
            # The preflight avoids opening even the lifecycle lock while busy.
            # Storage makes the final decision when registering descriptors.
            with suppress(DiagnosticDeferredError), background_diagnostic_admission():
                self._persist(rows, stopped=stopped)
                return
        # Keep the bounded rollups for the next interval, including when
        # the heartbeat is due. Never force a database open on shutdown.
        if stopped:
            self._dropped += sum(row.count for row in rows.values())
            rows.clear()

    def _persist(self, rows: _Buckets, *, stopped: bool) -> None:
        if self._generation is None or self._ticket is None:
            message = "receiver generation unavailable"
            raise OSError(message)
        with self._state:
            pulse = self._pulse
        with connect_database(self.db_path, nonblocking=True) as connection:
            # Check cancellation after obtaining the write lock. A replacement
            # may have committed while this worker was waiting for storage.
            _ = connection.execute("begin immediate")
            if self._cancelled.is_set():
                return
            # A busy store can defer the first claim until shutdown. Verify
            # the latest ticket under SQLite's write lock even for that drain.
            if not self._saved_pulse and self._generation != receiver_generation(
                self.db_path, self._ticket, advance=False
            ):
                self._cancelled.set()
                return
            if not self._write_service(
                connection, pulse, stopped=stopped or self._stop.is_set()
            ):
                self._cancelled.set()
                return
            _ = connection.executemany(
                _UPSERT,
                [
                    (
                        *key,
                        row.count,
                        row.replays,
                        row.fast,
                        row.slow,
                        row.last_at,
                        row.version,
                    )
                    for key, row in rows.items()
                ],
            )
            _prune_http(connection)
            if self._cancelled.is_set():
                connection.rollback()
                return
        rows.clear()
        self._saved_pulse = pulse

    def _write_service(
        self, connection: sqlite3.Connection, pulse: int, *, stopped: bool
    ) -> bool:
        if not self._saved_pulse:
            claim = connection.execute(
                """insert into receiver_service
                (singleton, started_at, heartbeat, stopped, dropped_events, generation)
                values (1, ?, ?, ?, ?, ?)
                on conflict(singleton) do update set
                    started_at=excluded.started_at, heartbeat=excluded.heartbeat,
                    stopped=excluded.stopped, dropped_events=excluded.dropped_events,
                    generation=excluded.generation""",
                (self._started, pulse, stopped, self._dropped, self._generation),
            )
            return claim.rowcount == 1
        return (
            connection.execute(
                """update receiver_service set heartbeat=?, stopped=?, dropped_events=?
               where singleton=1 and generation=?""",
                (pulse, stopped, self._dropped, self._generation),
            ).rowcount
            == 1
        )
