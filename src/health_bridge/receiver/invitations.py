import hashlib
import hmac
import secrets
import sqlite3
from collections.abc import Callable
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Final, Literal, TypeAlias
from urllib.parse import urlsplit, urlunsplit
from uuid import UUID, uuid4

from pydantic import TypeAdapter

from health_bridge.receiver.tokens import (
    create_receiver_token_in_connection,
    hash_receiver_token,
)
from health_bridge.receiver.transports import ReceiverTransport
from health_bridge.storage.database import connect_database, initialize_database

INVITATION_CODE_ALPHABET: Final = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
INVITATION_CODE_SELECTOR_LENGTH: Final = 5
INVITATION_CODE_SECRET_LENGTH: Final = 10
INVITATION_CODE_LENGTH: Final = (
    INVITATION_CODE_SELECTOR_LENGTH + INVITATION_CODE_SECRET_LENGTH
)
INVITATION_DEFAULT_TTL: Final = timedelta(minutes=20)
INVITATION_MIN_TTL: Final = timedelta(minutes=10)
INVITATION_MAX_TTL: Final = timedelta(minutes=30)
INVITATION_MAX_FAILED_ATTEMPTS: Final = 5
INSTALLATION_UUID_VERSION: Final = 4
DEVICE_CREDENTIAL_MIN_SUFFIX_LENGTH: Final = 43
DEVICE_CREDENTIAL_MAX_LENGTH: Final = 256
DEVICE_REF_LENGTH: Final = 12
INVITATION_SECRET_PREFIX: Final = "hbi_"  # noqa: S105 - public prefix, not a secret.
INVITATION_SECRET_BYTES: Final = 32
CODE_SALT_BYTES: Final = 16
CODE_SCRYPT_N: Final = 1 << 14
CODE_SCRYPT_R: Final = 8
CODE_SCRYPT_P: Final = 1
CODE_SCRYPT_DKLEN: Final = 32
CODE_SCRYPT_MAXMEM: Final = 64 * 1024 * 1024
DUMMY_CODE_SALT: Final = bytes.fromhex("00" * CODE_SALT_BYTES)
GENERIC_INVITATION_ERROR: Final = "Pairing invitation is invalid or unavailable."
GENERIC_DEVICE_SELECTION_ERROR: Final = "Device reference is invalid or unavailable."

InvitationLookupRow: TypeAlias = tuple[
    str,
    str,
    str,
    str,
    str,
    int,
    int,
    str,
    str | None,
    str | None,
    str,
]
InvitationResultRow: TypeAlias = tuple[str, str, str]
DeviceIDRow: TypeAlias = tuple[int]
ReceiverDeviceRow: TypeAlias = tuple[str, str, str, str, str | None]
INVITATION_LOOKUP_ROW_ADAPTER: Final[TypeAdapter[InvitationLookupRow | None]] = (
    TypeAdapter(InvitationLookupRow | None)
)
INVITATION_RESULT_ROW_ADAPTER: Final[TypeAdapter[InvitationResultRow | None]] = (
    TypeAdapter(InvitationResultRow | None)
)
DEVICE_ID_ROW_ADAPTER: Final[TypeAdapter[DeviceIDRow | None]] = TypeAdapter(
    DeviceIDRow | None
)
DEVICE_ID_ROWS_ADAPTER: Final[TypeAdapter[list[DeviceIDRow]]] = TypeAdapter(
    list[DeviceIDRow]
)
RECEIVER_DEVICE_ROWS_ADAPTER: Final[TypeAdapter[list[ReceiverDeviceRow]]] = TypeAdapter(
    list[ReceiverDeviceRow]
)


def _sql(*parts: str) -> str:
    return " ".join(parts)


LOOKUP_BY_SECRET_SQL: Final = _sql(
    "select pairing_invitation_id, invitation_label, receiver_url,",
    "invitation_code_hash, invitation_code_salt,",
    "failed_attempt_count, max_failed_attempts, expires_at, redeemed_at, revoked_at",
    ", transport",
    "from pairing_invitations where invitation_secret_hash = ?",
)
LOOKUP_BY_CODE_SELECTOR_SQL: Final = _sql(
    "select pairing_invitation_id, invitation_label, receiver_url,",
    "invitation_code_hash, invitation_code_salt,",
    "failed_attempt_count, max_failed_attempts, expires_at, redeemed_at, revoked_at",
    ", transport",
    "from pairing_invitations where invitation_code_selector = ?",
)
RECORD_FAILED_CODE_ATTEMPT_SQL: Final = _sql(
    "update pairing_invitations",
    "set failed_attempt_count = failed_attempt_count + 1, last_failed_at = ?",
    "where pairing_invitation_id = ? and redeemed_at is null",
    "and revoked_at is null and expires_at > ?",
    "and failed_attempt_count < max_failed_attempts",
)
CONSUME_INVITATION_SQL: Final = _sql(
    "update pairing_invitations set redeemed_at = ?",
    "where pairing_invitation_id = ? and redeemed_at is null",
    "and revoked_at is null and expires_at > ?",
    "and failed_attempt_count < max_failed_attempts",
    "returning invitation_label, receiver_url, transport",
)
IDEMPOTENT_REDEMPTION_SQL: Final = _sql(
    "select invitation.invitation_label, invitation.receiver_url,",
    "invitation.transport",
    "from pairing_invitation_redemptions redemption",
    "join pairing_invitations invitation",
    "on invitation.pairing_invitation_id = redemption.pairing_invitation_id",
    "join receiver_devices device",
    "on device.receiver_device_id = redemption.receiver_device_id",
    "join receiver_tokens token",
    "on token.receiver_token_id = redemption.receiver_token_id",
    "where redemption.pairing_invitation_id = ?",
    "and device.installation_id_hash = ? and token.token_hash = ?",
    "and device.revoked_at is null and token.revoked_at is null",
)


class PairingInvitationError(ValueError):
    pass


class ReceiverDeviceSelectionError(ValueError):
    pass


@dataclass(frozen=True, slots=True)
class ReceiverDeviceSummary:
    device_ref: str
    label: str
    platform: str
    last_paired_at: str
    revoked_at: str | None


@dataclass(frozen=True, slots=True)
class IssuedPairingInvitation:
    invitation_id: str
    label: str
    receiver_url: str | None
    redeem_url: str | None
    invitation_secret: str
    invitation_code: str
    created_at: str
    expires_at: str
    transport: ReceiverTransport


@dataclass(frozen=True, slots=True)
class PairingRedemptionCompletion:
    label: str
    receiver_url: str | None
    installation_id_hash: str
    transport: ReceiverTransport


@dataclass(frozen=True, slots=True)
class DirectReservation:
    invitation_id: str
    replaces: str | None = None


def prepare_direct_invitation(receiver_url: str) -> IssuedPairingInvitation:
    """Generate a private page before committing its recoverable invitation."""
    now = _normalized_now(None)
    return IssuedPairingInvitation(
        invitation_id=str(uuid4()),
        label="iPhone",
        receiver_url=_validate_receiver_url(receiver_url),
        redeem_url=receiver_endpoint_url(receiver_url, "/v1/pairing/redeem"),
        invitation_secret=_generate_invitation_secret(),
        invitation_code=_generate_invitation_code(),
        created_at=_format_utc(now),
        expires_at=_format_utc(now + INVITATION_DEFAULT_TTL),
        transport=ReceiverTransport.DIRECT,
    )


@dataclass(frozen=True, slots=True)
class NativeReservation(DirectReservation):
    """URL-free issuance has no usable manual-code credential."""


def prepare_native_invitation() -> IssuedPairingInvitation:
    now = _normalized_now(None)
    return IssuedPairingInvitation(
        str(uuid4()),
        "iPhone",
        None,
        None,
        _generate_invitation_secret(),
        "",
        _format_utc(now),
        _format_utc(now + INVITATION_DEFAULT_TTL),
        ReceiverTransport.MAILBOX,
    )


def matches_native_invitation(
    connection: sqlite3.Connection, issued: IssuedPairingInvitation
) -> bool:
    return (
        connection.execute(
            """select 1 from pairing_invitations where pairing_invitation_id=?
      and invitation_secret_hash=? and created_at=? and expires_at=? and
      transport='mailbox'
      and receiver_url='' and invitation_label='iPhone'""",
            (
                issued.invitation_id,
                _hash_invitation_secret(issued.invitation_secret),
                issued.created_at,
                issued.expires_at,
            ),
        ).fetchone()
        is not None
    )


def _supersede(
    connection: sqlite3.Connection,
    label: str,
    timestamp: str,
    url: str,
    reservation: DirectReservation | None,
) -> None:
    if reservation is None:
        _ = connection.execute(
            """update pairing_invitations set revoked_at = ?
            where invitation_label = ? and redeemed_at is null
            and revoked_at is null and expires_at > ?""",
            (timestamp, label, timestamp),
        )
    elif reservation.replaces:
        # A concurrent redemption must win. Never revoke a different scope by label.
        changed = connection.execute(
            """update pairing_invitations set revoked_at=coalesce(revoked_at,?)
               where pairing_invitation_id=? and invitation_label=? and receiver_url=?
                 and transport=? and redeemed_at is null
                 and (expires_at<=? or failed_attempt_count>=max_failed_attempts
                      or revoked_at is not null)""",
            (
                timestamp,
                reservation.replaces,
                label,
                url,
                "mailbox" if isinstance(reservation, NativeReservation) else "direct",
                timestamp,
            ),
        )
        if changed.rowcount != 1:
            raise PairingInvitationError(GENERIC_INVITATION_ERROR)


def matches_direct_invitation(
    connection: sqlite3.Connection, issued: IssuedPairingInvitation
) -> bool:
    """Check both private credentials without consuming an attempt."""
    selector, secret = _split_code(_normalize_code(issued.invitation_code))
    row = INVITATION_LOOKUP_ROW_ADAPTER.validate_python(
        connection.execute(LOOKUP_BY_CODE_SELECTOR_SQL, (selector,)).fetchone()
    )
    if not row or (row[0], row[1], row[2], row[7], row[10]) != (
        issued.invitation_id,
        issued.label,
        issued.receiver_url,
        issued.expires_at,
        "direct",
    ):
        return False
    return (
        hmac.compare_digest(
            row[3], _hash_code_secret(selector, secret, bytes.fromhex(row[4]))
        )
        and connection.execute(
            """select 1 from pairing_invitations where pairing_invitation_id=?
            and invitation_secret_hash=? and created_at=?""",
            (
                issued.invitation_id,
                _hash_invitation_secret(issued.invitation_secret),
                issued.created_at,
            ),
        ).fetchone()
        is not None
    )


def create_pairing_invitation(  # noqa: PLR0913 - test hooks allow deterministic credentials and time.
    db_path: Path,
    *,
    label: str,
    receiver_url: str | None,
    transport: ReceiverTransport | Literal["direct", "mailbox"] = (
        ReceiverTransport.DIRECT
    ),
    now: datetime | None = None,
    expires_in: timedelta = INVITATION_DEFAULT_TTL,
    invitation_secret: str | None = None,
    invitation_code: str | None = None,
    reservation: DirectReservation | None = None,
) -> IssuedPairingInvitation:
    selected_transport = ReceiverTransport(transport)
    normalized_url = (
        ""
        if receiver_url is None and selected_transport is ReceiverTransport.MAILBOX
        else _validate_receiver_url(receiver_url or "")
    )
    issued_at = _normalized_now(now)
    if not INVITATION_MIN_TTL <= expires_in <= INVITATION_MAX_TTL:
        message = "Pairing invitation expiry must be between 10 and 30 minutes."
        raise PairingInvitationError(message)
    expires_at = issued_at + expires_in
    secret = (
        _generate_invitation_secret()
        if invitation_secret is None
        else _normalize_secret(invitation_secret)
    )
    generated_code = invitation_code is None
    if isinstance(reservation, NativeReservation):
        if (
            selected_transport != ReceiverTransport.MAILBOX
            or receiver_url is not None
            or not generated_code
            or not invitation_secret
        ):
            raise PairingInvitationError(GENERIC_INVITATION_ERROR)
    elif reservation and (
        generated_code
        or not invitation_secret
        or selected_transport != ReceiverTransport.DIRECT
    ):
        raise PairingInvitationError(GENERIC_INVITATION_ERROR)
    invitation_id = reservation.invitation_id if reservation else str(uuid4())
    issued_at_text = _format_utc(issued_at)
    expires_at_text = _format_utc(expires_at)

    initialize_database(db_path)
    for _attempt in range(8 if generated_code else 1):
        code_salt = secrets.token_bytes(CODE_SALT_BYTES)
        if isinstance(reservation, NativeReservation):
            # The shared schema requires a unique selector. This namespace
            # is unreachable through the five-character Direct code parser.
            code = ""
            code_selector = f"native:{invitation_id}"
            code_hash = secrets.token_hex(CODE_SCRYPT_DKLEN)
        else:
            code = (
                _generate_invitation_code()
                if generated_code
                else _format_invitation_code(invitation_code or "")
            )
            code_selector, code_secret = _split_code(_normalize_code(code))
            code_hash = _hash_code_secret(code_selector, code_secret, code_salt)
        try:
            with connect_database(db_path) as connection:
                _ = connection.execute("begin immediate")
                _supersede(
                    connection, label, issued_at_text, normalized_url, reservation
                )
                _ = connection.execute(
                    _sql(
                        "insert into pairing_invitations",
                        "(pairing_invitation_id, invitation_label, receiver_url,",
                        "invitation_secret_hash, invitation_code_selector,",
                        "invitation_code_hash, invitation_code_salt,",
                        "created_at, expires_at, max_failed_attempts, transport)",
                        "values (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                    ),
                    (
                        invitation_id,
                        label,
                        normalized_url,
                        _hash_invitation_secret(secret),
                        code_selector,
                        code_hash,
                        code_salt.hex(),
                        issued_at_text,
                        expires_at_text,
                        INVITATION_MAX_FAILED_ATTEMPTS,
                        selected_transport.value,
                    ),
                )
        except sqlite3.IntegrityError:
            if (
                reservation
                or not generated_code
                or not _code_selector_exists(db_path, code_selector)
            ):
                raise
            continue

        return IssuedPairingInvitation(
            invitation_id=invitation_id,
            label=label,
            receiver_url=normalized_url or None,
            redeem_url=receiver_endpoint_url(normalized_url, "/v1/pairing/redeem")
            if normalized_url
            else None,
            invitation_secret=secret,
            invitation_code=code,
            created_at=issued_at_text,
            expires_at=expires_at_text,
            transport=selected_transport,
        )

    message = "Could not allocate a unique pairing code. Create a new invitation."
    raise PairingInvitationError(message)


def redeem_pairing_invitation(  # noqa: PLR0913 - explicit wire fields are security boundaries.
    db_path: Path,
    *,
    installation_id: str,
    device_credential: str,
    platform: str,
    invitation_secret: str | None = None,
    invitation_code: str | None = None,
    now: datetime | None = None,
    before_commit: Callable[[PairingRedemptionCompletion], str | None] | None = None,
    native_invitation_id: str | None = None,
    native_request_sha256: str | None = None,
) -> PairingRedemptionCompletion:
    if (invitation_secret is None) == (invitation_code is None):
        message = "Provide exactly one pairing invitation credential."
        raise PairingInvitationError(message)
    normalized_platform = _normalize_platform(platform)
    normalized_device_credential = _normalize_device_credential(device_credential)
    installation_id_hash = _hash_installation_id(
        _normalize_installation_id(installation_id)
    )
    device_credential_hash = hash_receiver_token(normalized_device_credential)
    timestamp = _format_utc(_normalized_now(now))

    initialize_database(db_path)
    with connect_database(db_path) as connection:
        _ = connection.execute("begin immediate")
        if invitation_secret is not None:
            lookup = INVITATION_LOOKUP_ROW_ADAPTER.validate_python(
                connection.execute(
                    LOOKUP_BY_SECRET_SQL,
                    (_hash_invitation_secret(_normalize_secret(invitation_secret)),),
                ).fetchone()
            )
        else:
            normalized_code = _normalize_code(invitation_code or "")
            code_selector, code_secret = _split_code(normalized_code)
            lookup = INVITATION_LOOKUP_ROW_ADAPTER.validate_python(
                connection.execute(
                    LOOKUP_BY_CODE_SELECTOR_SQL,
                    (code_selector,),
                ).fetchone()
            )
            if lookup is None:
                _ = _hash_code_secret(code_selector, code_secret, DUMMY_CODE_SALT)
                connection.commit()
                raise PairingInvitationError(GENERIC_INVITATION_ERROR)
            candidate_hash = _hash_code_secret(
                code_selector,
                code_secret,
                bytes.fromhex(lookup[4]),
            )
            if not hmac.compare_digest(candidate_hash, lookup[3]):
                _ = connection.execute(
                    RECORD_FAILED_CODE_ATTEMPT_SQL,
                    (timestamp, lookup[0], timestamp),
                )
                connection.commit()
                raise PairingInvitationError(GENERIC_INVITATION_ERROR)

        if lookup is None:
            connection.commit()
            raise PairingInvitationError(GENERIC_INVITATION_ERROR)

        (
            invitation_id,
            invitation_label,
            _receiver_url,
            _stored_code_hash,
            _stored_code_salt,
            failed_attempt_count,
            max_failed_attempts,
            expires_at,
            redeemed_at,
            revoked_at,
            _transport,
        ) = lookup
        _validate_native_redemption(
            connection, lookup, native_invitation_id, native_request_sha256
        )
        if redeemed_at is not None:
            completion = INVITATION_RESULT_ROW_ADAPTER.validate_python(
                connection.execute(
                    IDEMPOTENT_REDEMPTION_SQL,
                    (invitation_id, installation_id_hash, device_credential_hash),
                ).fetchone()
            )
            if completion is None:
                connection.commit()
                raise PairingInvitationError(GENERIC_INVITATION_ERROR)
            result = _finish_redemption(
                completion,
                installation_id_hash,
                before_commit,
                connection,
                invitation_id,
            )
            connection.commit()
            return result

        if (
            revoked_at is not None
            or expires_at <= timestamp
            or failed_attempt_count >= max_failed_attempts
        ):
            connection.commit()
            raise PairingInvitationError(GENERIC_INVITATION_ERROR)

        completion = INVITATION_RESULT_ROW_ADAPTER.validate_python(
            connection.execute(
                CONSUME_INVITATION_SQL,
                (timestamp, invitation_id, timestamp),
            ).fetchone()
        )
        if completion is None:
            connection.commit()
            raise PairingInvitationError(GENERIC_INVITATION_ERROR)

        device_id = _upsert_receiver_device(
            connection,
            installation_id_hash=installation_id_hash,
            label=invitation_label,
            platform=normalized_platform,
            timestamp=timestamp,
        )
        _revoke_active_v2_tokens_for_device(connection, device_id, timestamp)
        issued = create_receiver_token_in_connection(
            connection,
            label=invitation_label,
            token=normalized_device_credential,
            hash_derived_prefix=True,
        )
        _ = connection.execute(
            """
            insert into receiver_token_devices
                (receiver_token_id, receiver_device_id, paired_at)
            values (?, ?, ?)
            """,
            (issued.token_id, device_id, timestamp),
        )
        _ = connection.execute(
            """
            insert into pairing_invitation_redemptions (
                pairing_invitation_id,
                receiver_device_id,
                receiver_token_id,
                redeemed_at, native_request_sha256
            )
            values (?, ?, ?, ?, ?)
            """,
            (
                invitation_id,
                device_id,
                issued.token_id,
                timestamp,
                native_request_sha256,
            ),
        )
        return _finish_redemption(
            completion,
            installation_id_hash,
            before_commit,
            connection,
            invitation_id,
        )


def _finish_redemption(
    completion: InvitationResultRow,
    installation_id_hash: str,
    before_commit: Callable[[PairingRedemptionCompletion], str | None] | None,
    connection: sqlite3.Connection,
    invitation_id: str,
) -> PairingRedemptionCompletion:
    result = PairingRedemptionCompletion(
        label=completion[0],
        receiver_url=completion[1] or None,
        installation_id_hash=installation_id_hash,
        transport=ReceiverTransport(completion[2]),
    )
    if before_commit is not None:
        enrollment = before_commit(result)
        if result.transport is ReceiverTransport.MAILBOX and enrollment is not None:
            updated = connection.execute(
                """update pairing_invitation_redemptions
                set mailbox_enrollment_sha256 = ?
                where pairing_invitation_id = ? and
                (mailbox_enrollment_sha256 is null or mailbox_enrollment_sha256 = ?)""",
                (enrollment, invitation_id, enrollment),
            )
            if updated.rowcount != 1:
                raise PairingInvitationError(GENERIC_INVITATION_ERROR)
    return result


def revoke_pairing_invitation(db_path: Path, invitation_id: str) -> None:
    initialize_database(db_path)
    timestamp = _format_utc(_normalized_now(None))
    with connect_database(db_path) as connection:
        _ = connection.execute(
            _sql(
                "update pairing_invitations set revoked_at = ?",
                "where pairing_invitation_id = ? and redeemed_at is null",
                "and revoked_at is null",
            ),
            (timestamp, invitation_id),
        )


def list_receiver_devices(
    db_path: Path,
    *,
    include_revoked: bool = False,
) -> list[ReceiverDeviceSummary]:
    initialize_database(db_path)
    where_clause = "" if include_revoked else "where revoked_at is null"
    with connect_database(db_path) as connection:
        rows = RECEIVER_DEVICE_ROWS_ADAPTER.validate_python(
            connection.execute(
                _sql(
                    "select substr(installation_id_hash, 1, ?), device_label,",
                    "platform, last_paired_at, revoked_at from receiver_devices",
                    where_clause,
                    "order by last_paired_at desc, receiver_device_id desc",
                ),
                (DEVICE_REF_LENGTH,),
            ).fetchall()
        )
    return [
        ReceiverDeviceSummary(
            device_ref=row[0],
            label=row[1],
            platform=row[2],
            last_paired_at=row[3],
            revoked_at=row[4],
        )
        for row in rows
    ]


def revoke_receiver_device(db_path: Path, device_ref: str) -> int:
    normalized_ref = device_ref.strip().lower()
    if len(normalized_ref) != DEVICE_REF_LENGTH or any(
        character not in "0123456789abcdef" for character in normalized_ref
    ):
        raise ReceiverDeviceSelectionError(GENERIC_DEVICE_SELECTION_ERROR)
    initialize_database(db_path)
    timestamp = _format_utc(_normalized_now(None))
    with connect_database(db_path) as connection:
        _ = connection.execute("begin immediate")
        rows = DEVICE_ID_ROWS_ADAPTER.validate_python(
            connection.execute(
                _sql(
                    "select receiver_device_id from receiver_devices",
                    "where substr(installation_id_hash, 1, ?) = ?",
                    "and revoked_at is null limit 2",
                ),
                (DEVICE_REF_LENGTH, normalized_ref),
            ).fetchall()
        )
        if len(rows) != 1:
            raise ReceiverDeviceSelectionError(GENERIC_DEVICE_SELECTION_ERROR)
        device_id = rows[0][0]
        return revoke_device_access(connection, device_id, timestamp)


def revoke_device_access(
    connection: sqlite3.Connection, device_id: int, timestamp: str
) -> int:
    """Revoke one resolved device inside the caller's immediate transaction."""
    token_cursor = connection.execute(
        _sql(
            "update receiver_tokens set revoked_at = ?",
            "where revoked_at is null and receiver_token_id in",
            "(select receiver_token_id from receiver_token_devices",
            "where receiver_device_id = ?)",
        ),
        (timestamp, device_id),
    )
    _ = connection.execute(
        _sql(
            "update receiver_devices set revoked_at = ?",
            "where receiver_device_id = ? and revoked_at is null",
        ),
        (timestamp, device_id),
    )
    return token_cursor.rowcount


def _code_selector_exists(db_path: Path, selector: str) -> bool:
    with connect_database(db_path) as connection:
        row = DEVICE_ID_ROW_ADAPTER.validate_python(
            connection.execute(
                "select 1 from pairing_invitations where invitation_code_selector = ?",
                (selector,),
            ).fetchone()
        )
    return row is not None


def _normalize_installation_id(value: str) -> str:
    try:
        parsed = UUID(value.strip())
    except ValueError as error:
        raise PairingInvitationError(GENERIC_INVITATION_ERROR) from error
    if parsed.version != INSTALLATION_UUID_VERSION:
        raise PairingInvitationError(GENERIC_INVITATION_ERROR)
    return str(parsed)


def _normalize_device_credential(value: str) -> str:
    normalized = value.strip()
    suffix = normalized.removeprefix("hb_")
    if (
        not normalized.startswith("hb_")
        or len(suffix) < DEVICE_CREDENTIAL_MIN_SUFFIX_LENGTH
        or len(normalized) > DEVICE_CREDENTIAL_MAX_LENGTH
        or any(
            not (character.isascii() and (character.isalnum() or character in "_-"))
            for character in normalized
        )
    ):
        raise PairingInvitationError(GENERIC_INVITATION_ERROR)
    return normalized


def _normalize_platform(value: str) -> str:
    normalized = value.strip().lower()
    if normalized != "ios":
        raise PairingInvitationError(GENERIC_INVITATION_ERROR)
    return normalized


def _hash_installation_id(value: str) -> str:
    material = f"health-bridge-pairing:installation:{value}".encode()
    return hashlib.sha256(material).hexdigest()


def _upsert_receiver_device(
    connection: sqlite3.Connection,
    *,
    installation_id_hash: str,
    label: str,
    platform: str,
    timestamp: str,
) -> int:
    row = DEVICE_ID_ROW_ADAPTER.validate_python(
        connection.execute(
            """
            insert into receiver_devices (
                installation_id_hash,
                device_label,
                platform,
                created_at,
                last_paired_at
            )
            values (?, ?, ?, ?, ?)
            on conflict(installation_id_hash) do update set
                device_label = excluded.device_label,
                platform = excluded.platform,
                last_paired_at = excluded.last_paired_at,
                revoked_at = null
            returning receiver_device_id
            """,
            (installation_id_hash, label, platform, timestamp, timestamp),
        ).fetchone()
    )
    if row is None:
        message = "Receiver device upsert did not return a row id."
        raise sqlite3.IntegrityError(message)
    return row[0]


def _revoke_active_v2_tokens_for_device(
    connection: sqlite3.Connection,
    device_id: int,
    timestamp: str,
) -> None:
    _ = connection.execute(
        """
        update receiver_tokens
        set revoked_at = ?
        where revoked_at is null
          and receiver_token_id in (
              select receiver_token_id
              from receiver_token_devices
              where receiver_device_id = ?
          )
        """,
        (timestamp, device_id),
    )


def _generate_invitation_secret() -> str:
    return f"{INVITATION_SECRET_PREFIX}{secrets.token_urlsafe(INVITATION_SECRET_BYTES)}"


def _generate_invitation_code() -> str:
    code = "".join(
        secrets.choice(INVITATION_CODE_ALPHABET) for _ in range(INVITATION_CODE_LENGTH)
    )
    return _format_normalized_code(code)


def _normalize_secret(value: str) -> str:
    normalized = value.strip()
    if not normalized:
        raise PairingInvitationError(GENERIC_INVITATION_ERROR)
    return normalized


def _normalize_code(value: str) -> str:
    normalized = "".join(
        character
        for character in value.upper()
        if not character.isspace() and character != "-"
    )
    if len(normalized) != INVITATION_CODE_LENGTH or any(
        character not in INVITATION_CODE_ALPHABET for character in normalized
    ):
        raise PairingInvitationError(GENERIC_INVITATION_ERROR)
    return normalized


def _format_invitation_code(value: str) -> str:
    return _format_normalized_code(_normalize_code(value))


def _format_normalized_code(value: str) -> str:
    return f"{value[:5]}-{value[5:10]}-{value[10:]}"


def _split_code(value: str) -> tuple[str, str]:
    return (
        value[:INVITATION_CODE_SELECTOR_LENGTH],
        value[INVITATION_CODE_SELECTOR_LENGTH:],
    )


def _hash_invitation_secret(value: str) -> str:
    return hashlib.sha256(f"health-bridge-pairing:secret:{value}".encode()).hexdigest()


def _hash_code_secret(selector: str, secret: str, salt: bytes) -> str:
    material = f"health-bridge-pairing:code:{selector}:{secret}".encode()
    return hashlib.scrypt(
        material,
        salt=salt,
        n=CODE_SCRYPT_N,
        r=CODE_SCRYPT_R,
        p=CODE_SCRYPT_P,
        maxmem=CODE_SCRYPT_MAXMEM,
        dklen=CODE_SCRYPT_DKLEN,
    ).hex()


def _validate_receiver_url(value: str) -> str:
    parsed = urlsplit(value)
    if parsed.scheme not in {"http", "https"} or not parsed.netloc:
        message = "Receiver URL must use http or https and include a host."
        raise PairingInvitationError(message)
    return value


def receiver_mount_prefix(path: str) -> str | None:
    suffix = "/v1/batches"
    return path.removesuffix(suffix) if path.endswith(suffix) else None


def receiver_endpoint_url(receiver_url: str, endpoint: str) -> str:
    parsed = urlsplit(receiver_url)
    prefix = receiver_mount_prefix(parsed.path) or ""
    return urlunsplit((parsed.scheme, parsed.netloc, prefix + endpoint, "", ""))


def _normalized_now(value: datetime | None) -> datetime:
    now = datetime.now(tz=UTC) if value is None else value
    if now.tzinfo is None:
        message = "Pairing invitation time must include a timezone."
        raise PairingInvitationError(message)
    return now.astimezone(UTC).replace(microsecond=0)


def _format_utc(value: datetime) -> str:
    return value.astimezone(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def _require_native_invitation(
    lookup: InvitationLookupRow, expected_id: str | None
) -> None:
    if expected_id is not None and (
        lookup[0] != expected_id
        or lookup[2] != ""
        or lookup[10] != "mailbox"
        or lookup[9] is not None
    ):
        raise PairingInvitationError(GENERIC_INVITATION_ERROR)


def _validate_native_redemption(
    connection: sqlite3.Connection,
    lookup: InvitationLookupRow,
    native_invitation_id: str | None,
    native_request_sha256: str | None,
) -> None:
    _require_native_invitation(lookup, native_invitation_id)
    if lookup[2] == "" and (
        native_invitation_id is None or native_request_sha256 is None
    ):
        raise PairingInvitationError(GENERIC_INVITATION_ERROR)
    if lookup[8] is not None and native_request_sha256 is not None:
        row = TypeAdapter[tuple[str | None] | None](
            tuple[str | None] | None
        ).validate_python(
            connection.execute(
                """select native_request_sha256 from pairing_invitation_redemptions
            where pairing_invitation_id = ?""",
                (lookup[0],),
            ).fetchone()
        )
        if row != (native_request_sha256,):
            raise PairingInvitationError(GENERIC_INVITATION_ERROR)


def cancel_native_invitation(  # noqa: PLR0913 - exact authenticated request binding.
    db_path: Path,
    *,
    invitation_id: str,
    invitation_secret: str,
    installation_id: str,
    device_credential: str,
    request_sha256: str,
    before_commit: Callable[[], None] | None = None,
) -> None:
    """Tombstone one authenticated request; revoke only its committed credential."""
    initialize_database(db_path)
    timestamp = _format_utc(_normalized_now(None))
    with connect_database(db_path) as connection:
        _ = connection.execute("begin immediate")
        row = TypeAdapter[tuple[str | None, str | None] | None](
            tuple[str | None, str | None] | None
        ).validate_python(
            connection.execute(
                """select redeemed_at, native_cancel_sha256 from pairing_invitations
                where pairing_invitation_id = ? and invitation_secret_hash = ?
                  and transport = 'mailbox' and receiver_url = ''""",
                (
                    invitation_id,
                    _hash_invitation_secret(_normalize_secret(invitation_secret)),
                ),
            ).fetchone()
        )
        if row is None or (row[1] is not None and row[1] != request_sha256):
            raise PairingInvitationError(GENERIC_INVITATION_ERROR)
        if row[0] is not None:
            token = TypeAdapter[tuple[int] | None](tuple[int] | None).validate_python(
                connection.execute(
                    """select redemption.receiver_token_id
                from pairing_invitation_redemptions redemption
                join receiver_devices device using (receiver_device_id)
                join receiver_tokens token using (receiver_token_id)
                join receiver_token_devices mapping
                  on mapping.receiver_token_id = redemption.receiver_token_id
                 and mapping.receiver_device_id = redemption.receiver_device_id
                where pairing_invitation_id = ? and native_request_sha256 = ?
                  and device.installation_id_hash = ? and token.token_hash = ?
                  and mailbox_enrollment_sha256 is not null""",
                    (
                        invitation_id,
                        request_sha256,
                        _hash_installation_id(
                            _normalize_installation_id(installation_id)
                        ),
                        hash_receiver_token(
                            _normalize_device_credential(device_credential)
                        ),
                    ),
                ).fetchone()
            )
            if token is None:
                raise PairingInvitationError(GENERIC_INVITATION_ERROR)
            _ = connection.execute(
                """update receiver_tokens set revoked_at = coalesce(revoked_at, ?)
                where receiver_token_id = ?""",
                (timestamp, token[0]),
            )
        _ = connection.execute(
            """update pairing_invitations set revoked_at = coalesce(revoked_at, ?),
            native_cancel_sha256 = ? where pairing_invitation_id = ?""",
            (timestamp, request_sha256, invitation_id),
        )
        if before_commit is not None:
            before_commit()
