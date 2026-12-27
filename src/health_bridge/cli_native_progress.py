"""Read selected native enrollment evidence without publishing or repairing trust."""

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
from health_bridge.cli_tailscale import fingerprint
from health_bridge.mailbox.connections import (
    EnrollmentFacts,
    MailboxConnectionError,
    MailboxConnectionStore,
)
from health_bridge.receiver.mailbox_keys import (
    MailboxIdentity,
    MailboxKeyStore,
    MailboxKeyStoreError,
)
from health_bridge.receiver.mailbox_pairing import connection_ids
from health_bridge.storage._query_database import connect_query_database

_Row = tuple[str, str, str, str | None, str | None, int, int, str | None]
_Enrollment = tuple[str, str | None, str | None]


def identity_scope(identity: MailboxIdentity) -> str:
    return fingerprint(identity.signing_key_id, identity.agreement_key_id)


def _mapping(cx: sqlite3.Connection, invitation: str) -> _Enrollment | None:
    rows = TypeAdapter(list[_Enrollment]).validate_python(
        cx.execute(
            """
    select d.installation_id_hash,r.mailbox_enrollment_sha256,r.native_request_sha256
    from pairing_invitation_redemptions r
    join receiver_devices d using(receiver_device_id)
    join receiver_tokens t using(receiver_token_id)
    join receiver_token_devices m on m.receiver_device_id=d.receiver_device_id
      and m.receiver_token_id=t.receiver_token_id
    join pairing_invitations i using(pairing_invitation_id)
    where i.pairing_invitation_id=? and i.transport='mailbox' and i.receiver_url=''
    and i.redeemed_at=r.redeemed_at and i.revoked_at is null and
      i.native_cancel_sha256 is null
    and d.platform='ios' and d.revoked_at is null and t.revoked_at is null""",
            (invitation,),
        ).fetchall()
    )
    if len(rows) > 1:
        raise ValueError
    return rows[0] if rows else None


def _receipt(cx: sqlite3.Connection, trusted: EnrollmentFacts) -> bool:
    return (
        cx.execute(
            """
    select 1 from delivery_receipts d join sync_runs s on
      d.committed_sync_run_id=s.sync_run_id
    where d.result='committed' and s.status='succeeded' and s.origin='mailbox'
    and (s.sample_count>0 or s.sleep_session_count>0 or s.workout_count>0)
    and d.receiver_id=? and d.device_id=? and d.opaque_binding=? and
      d.connection_generation=?
    and d.sender_signing_key_id=? and d.device_agreement_key_id=?
    and d.receiver_signing_key_id=? and d.receiver_agreement_key_id=? limit 1""",
            (
                trusted.receiver_id,
                trusted.device_id,
                trusted.binding,
                trusted.connection_generation,
                *trusted.key_ids,
            ),
        ).fetchone()
        is not None
    )


def _pending(row: _Row, page: PairingPage) -> str:
    if row[7] or row[4]:
        return "inactive"
    if row[5] >= row[6] or datetime.fromisoformat(page.expires_at) <= datetime.now(UTC):
        return "renewable"
    return "pending"


def _trust(installation: str, identity: MailboxIdentity) -> EnrollmentFacts:
    receiver, device = connection_ids(
        identity.signing_public_key, bytes.fromhex(installation)
    )
    return MailboxConnectionStore.production().inspect_enrollment(
        Path(receiver.hex()) / device.hex(), installation
    )


def _observe(record: Installation, page: PairingPage, identity: MailboxIdentity) -> str:  # noqa: PLR0911 - fail closed at each evidence boundary.
    db = Path(record.db_identity.path)
    invitation = str(UUID(hex=page.invitation))
    with connect_query_database(db, existing_only=True) as cx:
        record.verify()
        row = TypeAdapter[_Row | None](_Row | None).validate_python(
            cx.execute(
                """
        select invitation_label,created_at,expires_at,redeemed_at,revoked_at,
            failed_attempt_count,max_failed_attempts,native_cancel_sha256
        from pairing_invitations where pairing_invitation_id=? and
      transport='mailbox' and receiver_url=''""",
                (invitation,),
            ).fetchone()
        )
        if row is None:
            return "issuing" if page.pending else "conflict"
        if row[:3] != ("iPhone", page.created_at, page.expires_at):
            return "conflict"
        if not row[3]:
            return _pending(row, page)
        mapping = _mapping(cx, invitation)
    if not mapping:
        return "inactive"
    installation, digest, request = mapping
    trusted = _trust(installation, identity)
    if not request or not digest or trusted.digest != digest:
        return "unavailable"
    with connect_query_database(db, existing_only=True) as cx:
        record.verify()
        if mapping != _mapping(cx, invitation):
            return "inactive"
        # A reused enrollment is indistinguishable from its earlier receipts.
        if cx.execute(
            """select 1 from pairing_invitation_redemptions
            where mailbox_enrollment_sha256=? and pairing_invitation_id<>?""",
            (digest, invitation),
        ).fetchone():
            return "unavailable"
        received = _receipt(cx, trusted)
    if _trust(installation, identity).digest != digest:
        return "unavailable"
    return "received" if received else "paired"


def native_progress(record: Installation, page: PairingPage) -> str:
    try:
        keys = MailboxKeyStore.production()
        identity = keys.observe_identity()
        if identity_scope(identity) != record.native_identity:
            return "unavailable"
        result = _observe(record, page, identity)
        if (
            identity_scope(keys.observe_identity()) != record.native_identity
            or inspect_installation().installation != record
        ):
            return "unavailable"
    except (MailboxConnectionError, MailboxKeyStoreError, ValueError, OSError):
        return "unavailable"
    return result
