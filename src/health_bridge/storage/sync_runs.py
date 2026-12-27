import sqlite3
from datetime import UTC, datetime
from typing import Literal, TypeAlias

from health_bridge.contract import HealthBridgeBatchV1
from health_bridge.storage._database_migrations import migration_was_applied
from health_bridge.storage.models import IngestResult

RunOrigin: TypeAlias = Literal["fixture", "direct", "mailbox"]

INSERT_SYNC_RUN_SQL = (
    "insert into sync_runs (started_at, finished_at, status, schema_id, "
    "schema_version, fixture_name, source_count, health_type_count, sample_count, "
    "workout_count, sleep_session_count, deleted_record_count, sync_cursor_count, "
    "error_summary, sync_window_start, sync_window_end) "
    "values (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
)


def insert_sync_run(  # noqa: PLR0913 - explicit origin and Direct attribution
    connection: sqlite3.Connection,
    fixture_name: str,
    result: IngestResult,
    batch: HealthBridgeBatchV1 | None,
    *,
    origin: RunOrigin,
    direct_token_id: int | None = None,
) -> int:
    timestamp = _utc_now()
    schema_id = None if batch is None else batch.schema_id
    schema_version = None if batch is None else batch.schema_version
    sync_window_start = None if batch is None else batch.sync.sync_window.start_time
    sync_window_end = None if batch is None else batch.sync.sync_window.end_time
    cursor = connection.execute(
        INSERT_SYNC_RUN_SQL,
        (
            timestamp,
            timestamp,
            result.status,
            schema_id,
            schema_version,
            f"fixture:{fixture_name}" if origin == "fixture" else fixture_name,
            result.source_count,
            result.health_type_count,
            result.sample_count,
            result.workout_count,
            result.sleep_session_count,
            result.deleted_record_count,
            result.sync_cursor_count,
            result.error_summary,
            sync_window_start,
            sync_window_end,
        ),
    )
    sync_run_id = cursor.lastrowid
    if sync_run_id is None:
        raise sqlite3.DatabaseError
    if migration_was_applied(connection, "016_receiver_run_origin"):
        _ = connection.execute(
            "update sync_runs set origin = ? where sync_run_id = ?",
            (origin, sync_run_id),
        )
    if (
        origin == "direct"
        and direct_token_id is not None
        and result.status == "succeeded"
    ):
        # Authentication precedes this transaction. A revoked or superseded
        # mapping cannot establish a receipt, even if the upload was accepted.
        _ = connection.execute(
            """update sync_runs set direct_token_id = (
                select t.receiver_token_id from receiver_tokens t
                join receiver_token_devices m using(receiver_token_id)
                join receiver_devices d using(receiver_device_id)
                join pairing_invitation_redemptions r
                  on r.receiver_token_id=t.receiver_token_id
                 and r.receiver_device_id=d.receiver_device_id
                join pairing_invitations i using(pairing_invitation_id)
                where t.receiver_token_id=? and t.revoked_at is null
                  and d.revoked_at is null and i.transport='direct'
                  and i.redeemed_at is not null and i.revoked_at is null
            ) where sync_run_id=?""",
            (direct_token_id, sync_run_id),
        )
    return sync_run_id


def _utc_now() -> str:
    return datetime.now(UTC).replace(microsecond=0).strftime("%Y-%m-%dT%H:%M:%SZ")
