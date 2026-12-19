"""Local HTTP observations. Only closed categories and structural counts leave here."""

from __future__ import annotations

import hashlib
import json
import logging
import re
import secrets
import sqlite3
import time
from collections import OrderedDict
from dataclasses import asdict, dataclass
from datetime import UTC, datetime
from enum import StrEnum
from http import HTTPStatus
from threading import Lock
from typing import TYPE_CHECKING, Final, final

from health_bridge.storage.database import connect_database

if TYPE_CHECKING:
    from pathlib import Path

    from health_bridge.storage.models import IngestResult

_LOGGER = logging.getLogger(__name__)
_LOGGER.setLevel(logging.INFO)
if not _LOGGER.hasHandlers():
    _LOGGER.addHandler(logging.StreamHandler())

_MAX_REPLAYS: Final = 512
_MAX_VERSION: Final = 22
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
    if value is None or len(value) > _MAX_VERSION:
        return None
    if re.fullmatch(r"iOS/[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}-b[0-9]{1,5}", value):
        return value
    return None


@dataclass(frozen=True, slots=True)
class BatchSummary:
    sample_count: int
    deleted_record_count: int
    sleep_session_count: int
    workout_count: int
    replay_count: int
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
) values (?, ?, ?, ?, 1, ?, ?, ?, ?, ?)
on conflict (minute, route, status, reason) do update set
    count = count + 1, replays = replays + excluded.replays,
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


@final
class ReceiverDiagnostics:
    def __init__(self, db: Path) -> None:
        self.db_path = db
        self._started = int(time.time())
        self._next_heartbeat = 0.0
        self._key = secrets.token_bytes(32)
        self._recent: OrderedDict[bytes, None] = OrderedDict()
        self._lock = Lock()
        self._writer = Lock()

    def accepted(
        self,
        result: IngestResult,
        body: bytes,
        installation_hash: str | None,
        user_agent: str | None,
    ) -> BatchSummary:
        # Only ephemeral keyed digests of successful bodies enter this process-local
        # cache. Never log or persist a fingerprint, or use it to skip an ingest.
        digest = hashlib.blake2b(key=self._key)
        digest.update((installation_hash or "").encode())
        digest.update(body)
        key = digest.digest()
        with self._lock:
            replay = key in self._recent
            self._recent[key] = None
            self._recent.move_to_end(key)
            if len(self._recent) > _MAX_REPLAYS:
                _ = self._recent.popitem(last=False)
        return BatchSummary(
            result.sample_count,
            result.deleted_record_count,
            result.sleep_session_count,
            result.workout_count,
            int(replay),
            client_version(user_agent),
        )

    def heartbeat(self, *, stopped: bool = False) -> None:
        now = time.monotonic()
        if not stopped and now < self._next_heartbeat:
            return
        self._next_heartbeat = now + HEARTBEAT_SECONDS
        try:
            if not self.db_path.is_file():
                return
            with self._writer, connect_database(self.db_path) as connection:
                _ = connection.execute("pragma busy_timeout = 100")
                _ = connection.execute(
                    """insert or replace into receiver_service
                    (singleton, started_at, heartbeat, stopped) values (1, ?, ?, ?)""",
                    (self._started, int(time.time()), stopped),
                )
                _prune_http(connection)
        except (sqlite3.Error, OSError):
            _LOGGER.warning('{"reason":"heartbeat_unavailable"}')

    def record(self, event: Observation) -> None:
        now = int(time.time())
        batch = event.batch
        line = json.dumps(
            {
                "timestamp": datetime.fromtimestamp(now, UTC).strftime(
                    "%Y-%m-%dT%H:%M:%SZ"
                ),
                "route": event.route,
                "status": event.status,
                "reason": event.reason,
                "duration_ms": event.duration_ms,
                **(asdict(batch) if batch is not None else {}),
            },
            separators=(",", ":"),
        )
        _LOGGER.log(logging.INFO if batch else logging.WARNING, "%s", line)
        # Diagnostics must never reverse a successful ingest or mask a rejection.
        try:
            if not self.db_path.is_file():
                return
            with self._writer, connect_database(self.db_path) as connection:
                _ = connection.execute("pragma busy_timeout = 100")
                _ = connection.execute(
                    _UPSERT,
                    (
                        now // 60,
                        event.route,
                        event.status,
                        event.reason,
                        batch.replay_count if batch else 0,
                        event.duration_ms < _FAST_MS,
                        event.duration_ms > _SLOW_MS,
                        now,
                        batch.client_version if batch else None,
                    ),
                )
                _prune_http(connection)
        except (sqlite3.Error, OSError):
            _LOGGER.warning('{"reason":"counters_unavailable"}')
