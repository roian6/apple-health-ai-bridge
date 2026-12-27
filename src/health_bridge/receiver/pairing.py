import base64
import json
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import ClassVar, Final, Literal, Self
from urllib.parse import parse_qs, urlencode, urlparse
from uuid import UUID

from pydantic import BaseModel, ConfigDict, Field, ValidationError, model_validator

from health_bridge.receiver._mailbox_key_models import (
    MailboxIdentity,
    strict_base64url_encode,
)
from health_bridge.receiver.invitations import (
    IssuedPairingInvitation,
    create_pairing_invitation,
)
from health_bridge.receiver.mailbox_bootstrap import BootstrapDescriptor
from health_bridge.receiver.mailbox_keys import MailboxKeyStore
from health_bridge.receiver.tokens import create_receiver_token
from health_bridge.receiver.transports import ReceiverTransport

PAIRING_SCHEMA_ID: Final = "health_bridge.receiver_pairing.v1"
PAIRING_SCHEMA_VERSION: Final = "1.0.0"
PAIRING_INVITATION_SCHEMA_ID: Final = "health_bridge.receiver_pairing_invitation.v2"
PAIRING_INVITATION_SCHEMA_VERSION: Final = "2.0.0"
PAIRING_DEEP_LINK_SCHEME: Final = "healthbridge"
PAIRING_DEEP_LINK_HOST: Final = "pair"
PAIRING_WARNING: Final = (
    "This pairing bundle contains a receiver bearer-token secret. "
    "Import it on your own device, then keep it out of chat, Git, wiki, and logs."
)
PAIRING_INVITATION_WARNING: Final = (
    "This setup contains a temporary, single-use invitation. "
    "Keep it private and open it on your own iPhone before it expires."
)
EMPTY_BEARER_MESSAGE: Final = "Pairing bundle bearer credential must not be empty."
INVALID_DEEP_LINK_MESSAGE: Final = "Pairing deep link must use healthbridge://pair."
MISSING_PAYLOAD_MESSAGE: Final = "Pairing deep link is missing payload."
INVALID_PAYLOAD_MESSAGE: Final = "Pairing deep link payload is invalid."
INVALID_URL_SCHEME_MESSAGE: Final = "Pairing receiver URL must use http or https."
INVALID_URL_HOST_MESSAGE: Final = "Pairing receiver URL must include a host."
CROSS_ORIGIN_REDEEM_MESSAGE: Final = (
    "Pairing redeem URL must use the same origin as the receiver URL."
)


def _exclude_direct_transport(value: ReceiverTransport) -> bool:
    return value is ReceiverTransport.DIRECT


def _exclude_missing_bootstrap(value: BootstrapDescriptor | None) -> bool:
    return value is None


def _exclude_missing_mailbox_protocol(value: Literal[1] | None) -> bool:
    return value is None


class ReceiverPairingBundleError(ValueError):
    def __init__(self, message: str) -> None:
        super().__init__(message)
        self.message: str = message


class ReceiverPairingBundle(BaseModel):
    model_config: ClassVar[ConfigDict] = ConfigDict(frozen=True, extra="forbid")

    schema_id: Literal["health_bridge.receiver_pairing.v1"] = PAIRING_SCHEMA_ID
    schema_version: Literal["1.0.0"] = PAIRING_SCHEMA_VERSION
    label: str
    receiver_url: str
    bearer_token: str
    token_prefix: str
    created_at: str
    warning: str = Field(default=PAIRING_WARNING)

    @classmethod
    def build(
        cls,
        *,
        label: str,
        receiver_url: str,
        bearer_token: str,
        token_prefix: str,
        created_at: str,
    ) -> Self:
        _validate_receiver_url(receiver_url)
        if not bearer_token.strip():
            raise ReceiverPairingBundleError(EMPTY_BEARER_MESSAGE)
        return cls(
            label=label,
            receiver_url=receiver_url,
            bearer_token=bearer_token,
            token_prefix=token_prefix,
            created_at=created_at,
        )


class ReceiverPairingInvitationPayload(BaseModel):
    model_config: ClassVar[ConfigDict] = ConfigDict(frozen=True, extra="forbid")

    schema_id: Literal["health_bridge.receiver_pairing_invitation.v2"] = (
        PAIRING_INVITATION_SCHEMA_ID
    )
    schema_version: Literal["2.0.0"] = PAIRING_INVITATION_SCHEMA_VERSION
    label: str
    receiver_url: str | None = None
    redeem_url: str | None = None
    mailbox_bootstrap: BootstrapDescriptor | None = Field(
        default=None, exclude_if=_exclude_missing_bootstrap
    )
    invitation_secret: str
    expires_at: str
    transport: ReceiverTransport = Field(
        default=ReceiverTransport.DIRECT,
        exclude_if=_exclude_direct_transport,
    )
    mailbox_protocol_version: Literal[1] | None = Field(
        default=None,
        exclude_if=_exclude_missing_mailbox_protocol,
    )

    @model_validator(mode="after")
    def require_consistent_transport(self) -> Self:
        if self.mailbox_bootstrap is not None:
            if (
                self.transport is not ReceiverTransport.MAILBOX
                or self.mailbox_protocol_version != 1
                or self.receiver_url is not None
                or self.redeem_url is not None
            ):
                raise ReceiverPairingBundleError(INVALID_PAYLOAD_MESSAGE)
        else:
            _validate_pairing_urls(self.receiver_url or "", self.redeem_url or "")
        match self.transport:
            case ReceiverTransport.DIRECT if self.mailbox_protocol_version is None:
                return self
            case ReceiverTransport.MAILBOX if self.mailbox_protocol_version == 1:
                return self
            case ReceiverTransport.DIRECT | ReceiverTransport.MAILBOX:
                raise ReceiverPairingBundleError(INVALID_PAYLOAD_MESSAGE)

    @classmethod
    def build(  # noqa: PLR0913 - wire payload fields remain explicit.
        cls,
        *,
        label: str,
        receiver_url: str | None,
        redeem_url: str | None,
        invitation_secret: str,
        expires_at: str,
        transport: ReceiverTransport = ReceiverTransport.DIRECT,
        mailbox_bootstrap: BootstrapDescriptor | None = None,
    ) -> Self:
        if mailbox_bootstrap is None:
            _validate_pairing_urls(receiver_url or "", redeem_url or "")
        if not invitation_secret.strip():
            raise ReceiverPairingBundleError(INVALID_PAYLOAD_MESSAGE)
        return cls(
            label=label,
            receiver_url=receiver_url,
            redeem_url=redeem_url,
            invitation_secret=invitation_secret,
            expires_at=expires_at,
            transport=transport,
            mailbox_bootstrap=mailbox_bootstrap,
            mailbox_protocol_version=(
                1 if transport is ReceiverTransport.MAILBOX else None
            ),
        )


class ReceiverPairingInvitationBundle(BaseModel):
    model_config: ClassVar[ConfigDict] = ConfigDict(frozen=True, extra="forbid")

    schema_id: Literal["health_bridge.receiver_pairing_invitation.v2"] = (
        PAIRING_INVITATION_SCHEMA_ID
    )
    schema_version: Literal["2.0.0"] = PAIRING_INVITATION_SCHEMA_VERSION
    invitation_id: str
    label: str
    receiver_url: str | None
    redeem_url: str | None
    mailbox_bootstrap: BootstrapDescriptor | None = Field(
        default=None, exclude_if=_exclude_missing_bootstrap
    )
    invitation_secret: str
    invitation_code: str
    created_at: str
    expires_at: str
    transport: ReceiverTransport = Field(
        default=ReceiverTransport.DIRECT,
        exclude_if=_exclude_direct_transport,
    )
    mailbox_protocol_version: Literal[1] | None = Field(
        default=None,
        exclude_if=_exclude_missing_mailbox_protocol,
    )
    warning: str = Field(default=PAIRING_INVITATION_WARNING)

    def qr_payload(self) -> ReceiverPairingInvitationPayload:
        return ReceiverPairingInvitationPayload.build(
            label=self.label,
            receiver_url=self.receiver_url,
            redeem_url=self.redeem_url,
            invitation_secret=self.invitation_secret,
            expires_at=self.expires_at,
            transport=self.transport,
            mailbox_bootstrap=self.mailbox_bootstrap,
        )


def create_receiver_pairing_bundle(
    db_path: Path,
    *,
    label: str,
    receiver_url: str,
    token: str | None = None,
    created_at: str | None = None,
) -> ReceiverPairingBundle:
    _validate_receiver_url(receiver_url)
    issued = create_receiver_token(db_path, label=label, token=token)
    return ReceiverPairingBundle.build(
        label=issued.label,
        receiver_url=receiver_url,
        bearer_token=issued.token,
        token_prefix=issued.token_prefix,
        created_at=created_at or _utc_now(),
    )


def create_receiver_pairing_invitation_bundle(  # noqa: PLR0913 - deterministic test hooks.
    db_path: Path,
    *,
    label: str,
    receiver_url: str | None,
    transport: ReceiverTransport | Literal["direct", "mailbox"] = (
        ReceiverTransport.DIRECT
    ),
    now: datetime | None = None,
    expires_in: timedelta | None = None,
    invitation_secret: str | None = None,
    invitation_code: str | None = None,
    mailbox_key_store: MailboxKeyStore | None = None,
) -> ReceiverPairingInvitationBundle:
    invitation_ttl = timedelta(minutes=20) if expires_in is None else expires_in
    identity = (
        (mailbox_key_store or MailboxKeyStore.production()).load_or_create()
        if receiver_url is None
        and ReceiverTransport(transport) is ReceiverTransport.MAILBOX
        else None
    )
    issued = create_pairing_invitation(
        db_path,
        label=label,
        receiver_url=receiver_url,
        transport=transport,
        now=now,
        expires_in=invitation_ttl,
        invitation_secret=invitation_secret,
        invitation_code=invitation_code,
    )
    return invitation_bundle(issued, identity)


def invitation_bundle(
    issued: IssuedPairingInvitation, identity: MailboxIdentity | None = None
) -> ReceiverPairingInvitationBundle:
    bootstrap = None
    if identity is not None:
        bootstrap = BootstrapDescriptor(
            invitation_id=UUID(issued.invitation_id).hex,
            receiver_signing_public_key=strict_base64url_encode(
                identity.signing_public_key
            ),
            receiver_agreement_public_key=strict_base64url_encode(
                identity.agreement_public_key
            ),
        )
    return ReceiverPairingInvitationBundle(
        invitation_id=issued.invitation_id,
        label=issued.label,
        receiver_url=issued.receiver_url,
        redeem_url=issued.redeem_url,
        invitation_secret=issued.invitation_secret,
        invitation_code=issued.invitation_code,
        created_at=issued.created_at,
        expires_at=issued.expires_at,
        transport=issued.transport,
        mailbox_bootstrap=bootstrap,
        mailbox_protocol_version=(
            1 if issued.transport is ReceiverTransport.MAILBOX else None
        ),
    )


def pairing_deep_link(
    bundle: ReceiverPairingBundle | ReceiverPairingInvitationBundle,
) -> str:
    payload: ReceiverPairingBundle | ReceiverPairingInvitationPayload
    if isinstance(bundle, ReceiverPairingInvitationBundle):
        payload = bundle.qr_payload()
    else:
        payload = bundle
    json_payload = json.dumps(
        payload.model_dump(mode="json", exclude_none=True),
        sort_keys=True,
        separators=(",", ":"),
    ).encode("utf-8")
    encoded_payload = (
        base64.urlsafe_b64encode(json_payload).rstrip(b"=").decode("ascii")
    )
    return (
        f"{PAIRING_DEEP_LINK_SCHEME}://{PAIRING_DEEP_LINK_HOST}?"
        f"{urlencode({'payload': encoded_payload})}"
    )


def pairing_bundle_from_deep_link(deep_link: str) -> ReceiverPairingBundle:
    decoded = _decoded_deep_link_payload(deep_link)
    try:
        bundle = ReceiverPairingBundle.model_validate_json(decoded)
    except (ValueError, ValidationError, json.JSONDecodeError) as exc:
        raise ReceiverPairingBundleError(INVALID_PAYLOAD_MESSAGE) from exc
    _validate_receiver_url(bundle.receiver_url)
    return bundle


def pairing_invitation_from_deep_link(
    deep_link: str,
) -> ReceiverPairingInvitationPayload:
    decoded = _decoded_deep_link_payload(deep_link)
    try:
        invitation = ReceiverPairingInvitationPayload.model_validate_json(decoded)
    except (ValueError, ValidationError, json.JSONDecodeError) as exc:
        raise ReceiverPairingBundleError(INVALID_PAYLOAD_MESSAGE) from exc
    return invitation


def _decoded_deep_link_payload(deep_link: str) -> bytes:
    parsed = urlparse(deep_link)
    if (
        parsed.scheme != PAIRING_DEEP_LINK_SCHEME
        or parsed.netloc != PAIRING_DEEP_LINK_HOST
    ):
        raise ReceiverPairingBundleError(INVALID_DEEP_LINK_MESSAGE)
    payloads = parse_qs(parsed.query).get("payload")
    if not payloads:
        raise ReceiverPairingBundleError(MISSING_PAYLOAD_MESSAGE)
    payload = payloads[0]
    padded_payload = payload + "=" * (-len(payload) % 4)
    try:
        return base64.urlsafe_b64decode(padded_payload.encode("ascii"))
    except ValueError as exc:
        raise ReceiverPairingBundleError(INVALID_PAYLOAD_MESSAGE) from exc


def _validate_pairing_urls(receiver_url: str, redeem_url: str) -> None:
    _validate_receiver_url(receiver_url)
    _validate_receiver_url(redeem_url)
    receiver = urlparse(receiver_url)
    redeem = urlparse(redeem_url)
    if (receiver.scheme.lower(), receiver.netloc.lower()) != (
        redeem.scheme.lower(),
        redeem.netloc.lower(),
    ):
        raise ReceiverPairingBundleError(CROSS_ORIGIN_REDEEM_MESSAGE)


def _validate_receiver_url(receiver_url: str) -> None:
    parsed = urlparse(receiver_url)
    if parsed.scheme not in {"http", "https"}:
        raise ReceiverPairingBundleError(INVALID_URL_SCHEME_MESSAGE)
    if not parsed.netloc:
        raise ReceiverPairingBundleError(INVALID_URL_HOST_MESSAGE)


def _utc_now() -> str:
    return datetime.now(tz=UTC).replace(microsecond=0).strftime("%Y-%m-%dT%H:%M:%SZ")
