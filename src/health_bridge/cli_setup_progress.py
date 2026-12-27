"""Read Direct invitation and upload evidence for one phone."""

import sqlite3
from datetime import UTC, datetime
from pathlib import Path
from uuid import UUID

from pydantic import TypeAdapter

from health_bridge.cli_installation import (
    Installation,
    PairingPage,
    inspect_installation,
)
from health_bridge.cli_native_progress import native_progress
from health_bridge.storage._database_migrations import migration_was_applied
from health_bridge.storage._query_database import connect_query_database

_Row = tuple[str, str, str, str, int, int, str | None, str | None] | None
_INVITATION = TypeAdapter[_Row](_Row)


def _redeemed(connection: sqlite3.Connection, invitation: str) -> str:
    # No wall-clock inference. A newer pairing revokes the previous token
    # even when both redemptions happened within the same UTC second.
    live = connection.execute(
        """select r.receiver_token_id from pairing_invitation_redemptions r
        join receiver_token_devices m on m.receiver_token_id=r.receiver_token_id
            and m.receiver_device_id=r.receiver_device_id
        join receiver_devices d on d.receiver_device_id=r.receiver_device_id
        join receiver_tokens t on t.receiver_token_id=r.receiver_token_id
        join pairing_invitations i using(pairing_invitation_id)
        where r.pairing_invitation_id=? and i.redeemed_at=r.redeemed_at
        and d.platform='ios' and d.revoked_at is null and t.revoked_at is null
        and r.mailbox_enrollment_sha256 is null""",
        (invitation,),
    )
    token = TypeAdapter[tuple[int] | None](tuple[int] | None).validate_python(
        live.fetchone()
    )
    if not token:
        return "inactive"
    if not migration_was_applied(connection, "018_direct_run_pairing"):
        return "unavailable"
    received = (
        connection.execute(
            """select 1 from sync_runs where direct_token_id=? and origin='direct'
        and status='succeeded' and (sample_count>0 or workout_count>0
        or sleep_session_count>0) limit 1""",
            token,
        ).fetchone()
        is not None
    )
    return "received" if received else "paired"


def _receiver_status(connection: sqlite3.Connection) -> str:
    # Earlier guided setups paired separately. A live mapping establishes
    # receiver-level status only, never the identity of a selected phone.
    paired = (
        connection.execute(
            """select 1 from receiver_devices d
        join receiver_token_devices using(receiver_device_id)
        join receiver_tokens t using(receiver_token_id)
        where d.revoked_at is null and t.revoked_at is null limit 1"""
        ).fetchone()
        is not None
    )
    if paired:
        return "existing_devices"
    # A receiver paired outside guided setup can have no selected page.
    # Even then, require a deliberate choice after its last phone was removed.
    if connection.execute("select 1 from receiver_devices limit 1").fetchone():
        return "inactive"
    return "empty"


def _state(
    connection: sqlite3.Connection, record: Installation, page: PairingPage
) -> str:
    if not record.receiving:
        raise ValueError
    invitation = str(UUID(hex=page.invitation))
    row = _INVITATION.validate_python(
        connection.execute(
            """select transport,receiver_url,created_at,expires_at,failed_attempt_count,
            max_failed_attempts,redeemed_at,revoked_at
            from pairing_invitations where pairing_invitation_id=?
            and invitation_label='iPhone'""",
            (invitation,),
        ).fetchone()
    )
    if not row:
        return "issuing" if page.pending else "conflict"
    if row[:4] != ("direct", record.receiving.upload, page.created_at, page.expires_at):
        return "conflict"
    if row[6] is not None:
        return "inactive" if row[7] is not None else _redeemed(connection, invitation)
    if connection.execute(
        "select 1 from pairing_invitation_redemptions where pairing_invitation_id=?",
        (invitation,),
    ).fetchone():
        return "conflict"
    if (
        row[7] is not None
        or row[4] >= row[5]
        or datetime.fromisoformat(row[3]) <= datetime.now(UTC)
    ):
        return "renewable"
    return "pending"


def progress(record: Installation, *, added: bool = False) -> str:
    page = record.selected(added=added)
    if page and record.transport == "icloud-mailbox":
        return native_progress(record, page)
    with connect_query_database(
        Path(record.db_identity.path), existing_only=True
    ) as connection:
        record.verify()
        if page:
            state = _state(connection, record, page)
        elif added:
            state = "empty"
        elif record.primary_phone:
            state = "conflict"
        else:
            state = _receiver_status(connection)
        if inspect_installation().installation != record:
            raise ValueError
        return state
