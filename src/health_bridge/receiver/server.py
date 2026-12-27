import json

# noqa: RUF100 -- no-excuse marker "# noqa: SIZE_OK": cohesive HTTP framing and mappings.
import sqlite3
import time
from collections import OrderedDict, deque
from collections.abc import Callable, Mapping
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from socket import socket
from threading import Lock
from typing import ClassVar, Final, Self, TypeAlias, assert_never, cast, final
from urllib.parse import urlparse

from pydantic import BaseModel, ConfigDict, ValidationError, model_validator
from typing_extensions import override

from health_bridge.contract.receiver_capabilities import RECEIVER_CAPABILITIES
from health_bridge.mailbox.connections import (
    MailboxConnectionError,
    MailboxConnectionErrorCode,
    MailboxConnectionStore,
)
from health_bridge.receiver._mailbox_key_models import (
    MailboxKeyStoreError,
)
from health_bridge.receiver.batch_acceptance import BatchAcceptanceInput
from health_bridge.receiver.diagnostics import (
    BatchSummary,
    Observation,
    Reason,
    ReceiverDiagnostics,
    Route,
)
from health_bridge.receiver.direct_http_acceptance import (
    DirectBatchAccepted,
    DirectBatchPayloadInvalid,
    DirectBatchPrincipalMismatch,
    DirectBatchSleepBaselineConflict,
    DirectBatchStorageUnavailable,
    DirectHTTPAcceptance,
)
from health_bridge.receiver.invitations import (
    PairingInvitationError,
    redeem_pairing_invitation,
)
from health_bridge.receiver.mailbox_keys import MailboxKeyStore
from health_bridge.receiver.mailbox_pairing import (
    MailboxProvisioningTransaction as _MailboxProvisioningTransaction,
)
from health_bridge.receiver.mailbox_pairing import (
    MailboxTransportUnavailableError,
)
from health_bridge.receiver.mailbox_runtime import MailboxRuntimeWorker
from health_bridge.receiver.service_generation import PROBE_HEADER
from health_bridge.receiver.tokens import (
    ReceiverTokenPrincipal,
    authenticate_receiver_token_principal,
)
from health_bridge.storage.database import (
    database_lifecycle_lock,
    initialize_database,
)
from health_bridge.storage.models import IngestResult

_MAILBOX_SHUTDOWN_ERROR = "mailbox_runtime_shutdown_incomplete"

MAX_BATCH_BYTES: Final = 5_000_000
MAX_PAIRING_REDEEM_BYTES: Final = 4_096
PAIRING_REDEEM_LIMIT: Final = 5
PAIRING_REDEEM_WINDOW_SECONDS: Final = 60
PAIRING_REDEEM_MAX_CLIENTS: Final = 1_024
JsonPayloadValue: TypeAlias = bool | int | str | None
JsonPayload: TypeAlias = dict[str, JsonPayloadValue]


class PairingRedeemRequest(BaseModel):
    model_config: ClassVar[ConfigDict] = ConfigDict(extra="forbid", frozen=True)

    invitation_secret: str | None = None
    invitation_code: str | None = None
    installation_id: str
    device_credential: str
    platform: str
    device_signing_public_key: str | None = None
    device_agreement_public_key: str | None = None

    @model_validator(mode="after")
    def exactly_one_credential(self) -> Self:
        if (self.invitation_secret is None) == (self.invitation_code is None):
            message = "exactly one invitation credential is required"
            raise ValueError(message)
        if (self.device_signing_public_key is None) != (
            self.device_agreement_public_key is None
        ):
            message = "mailbox device keys must be provided together"
            raise ValueError(message)
        return self


@final
class PairingRedeemRateLimiter:
    def __init__(
        self,
        *,
        max_attempts: int = PAIRING_REDEEM_LIMIT,
        window_seconds: float = PAIRING_REDEEM_WINDOW_SECONDS,
        max_clients: int = PAIRING_REDEEM_MAX_CLIENTS,
        clock: Callable[[], float] | None = None,
    ) -> None:
        self.max_attempts = max_attempts
        self.window_seconds = window_seconds
        self.max_clients = max_clients
        self.clock = time.monotonic if clock is None else clock
        self._attempts: OrderedDict[str, deque[float]] = OrderedDict()
        self._lock = Lock()

    def allow(self, client_key: str) -> bool:
        now = self.clock()
        cutoff = now - self.window_seconds
        with self._lock:
            attempts = self._attempts.get(client_key)
            if attempts is None:
                if len(self._attempts) >= self.max_clients:
                    _ = self._attempts.popitem(last=False)
                attempts = deque[float]()
                self._attempts[client_key] = attempts
            else:
                self._attempts.move_to_end(client_key)
            while attempts and attempts[0] <= cutoff:
                _ = attempts.popleft()
            if len(attempts) >= self.max_attempts:
                return False
            attempts.append(now)
            return True


class ReceiverHTTPServer(ThreadingHTTPServer):
    def __init__(  # noqa: PLR0913 - explicit transport dependencies.
        self,
        host: str,
        port: int,
        db_path: Path,
        *,
        mailbox_key_store: MailboxKeyStore | None = None,
        mailbox_connection_store: MailboxConnectionStore | None = None,
        mailbox_worker: MailboxRuntimeWorker | None = None,
    ) -> None:
        self.db_path: Path = db_path
        self._diagnostics_lock: Lock = Lock()
        self._diagnostics: ReceiverDiagnostics | None = None
        self._closed: bool = False
        self.mailbox_key_store: MailboxKeyStore | None = mailbox_key_store
        self.mailbox_connection_store: MailboxConnectionStore | None = (
            mailbox_connection_store
        )
        self.mailbox_worker: MailboxRuntimeWorker | None = mailbox_worker
        self.pairing_redeem_limiter: PairingRedeemRateLimiter = (
            PairingRedeemRateLimiter()
        )
        super().__init__((host, port), ReceiverRequestHandler)

    @property
    def diagnostics(self) -> ReceiverDiagnostics:
        """Bind counters and replay state to the active store, including QA servers."""
        with self._diagnostics_lock:
            recorder = self._diagnostics
            if self._closed:
                if recorder is None:
                    message = "receiver closed before startup"
                    raise RuntimeError(message)
                return recorder
            db = self.db_path
            if recorder is None or recorder.db_path != db:
                if recorder is not None:
                    recorder.close()
                recorder = ReceiverDiagnostics(db)
                self._diagnostics = recorder
            return recorder

    def _stop_diagnostics(self) -> None:
        with self._diagnostics_lock:
            self._closed = True
            recorder = self._diagnostics
        if recorder is not None:
            recorder.close()

    @override
    def server_close(self) -> None:
        self._stop_diagnostics()
        super().server_close()

    @override
    def serve_forever(self, poll_interval: float = 0.5) -> None:
        self.diagnostics.heartbeat()
        try:
            super().serve_forever(poll_interval)
        finally:
            self._stop_diagnostics()

    @override
    def service_actions(self) -> None:
        self.diagnostics.heartbeat()

    @override
    def handle_error(
        self,
        request: object,  # noqa: RUF100 -- stdlib override; no-excuse "# noqa: OBJECT_OK".
        client_address: object,  # noqa: RUF100 -- stdlib override; no-excuse "# noqa: OBJECT_OK".
    ) -> None:
        """Suppress socketserver's default traceback and client-address dump."""


class ReceiverRequestHandler(BaseHTTPRequestHandler):
    _started: int = 0
    _route: Route = Route.OTHER
    _reason: Reason | None = None
    _batch: BatchSummary | None = None

    def __init__(
        self,
        request: socket,
        client_address: tuple[str, int],
        server: ReceiverHTTPServer,
    ) -> None:
        # Authentication, ingest, replay detection and the response all
        # belong to one store, even if it is retired while we read the body.
        self._recorder: ReceiverDiagnostics = server.diagnostics
        super().__init__(request, client_address, server)

    @override
    def handle_one_request(self) -> None:
        self._started = time.monotonic_ns()
        self._route = Route.OTHER
        self._reason = None
        self._batch = None
        super().handle_one_request()

    @override
    def send_error(
        self, code: int, message: str | None = None, explain: str | None = None
    ) -> None:
        """Discard parser text that can contain the request line or headers."""
        self.close_connection: bool = True
        self._send_json(
            HTTPStatus(code), {"error": "protocol_error"}, {"Connection": "close"}
        )

    @override
    def log_request(self, code: int | str = "-", size: int | str = "-") -> None:
        """Observe the selected response, including stdlib HTTP parser errors."""
        if not isinstance(code, int) or code == HTTPStatus.OK:
            return
        self._recorder.record(
            Observation(
                self._route,
                HTTPStatus(code),
                (time.monotonic_ns() - self._started) // 1_000_000,
                self._reason,
                self._batch,
            )
        )

    @property
    def receiver_server(self) -> ReceiverHTTPServer:
        return cast("ReceiverHTTPServer", self.server)

    @override
    def log_message(
        self,
        format: str,
        *_args: object,  # noqa: RUF100 -- stdlib override; no-excuse "# noqa: OBJECT_OK".
    ) -> None:
        """Keep request paths and client addresses out of default stderr logs."""

    def do_GET(self) -> None:
        path = urlparse(self.path).path
        if path == "/v1/capabilities":
            self._route = Route.CAPABILITIES
            if self._authorize_batch_request() is None:
                return
            self._send_json(
                HTTPStatus.OK,
                RECEIVER_CAPABILITIES.model_dump(mode="json"),
                extra_headers={"Cache-Control": "no-store"},
            )
            return
        if path != "/health":
            self._send_json(HTTPStatus.NOT_FOUND, {"error": "not_found"})
            return
        self._route = Route.HEALTH
        receiver_server = getattr(self, "server", None)
        worker = (
            receiver_server.mailbox_worker
            if isinstance(receiver_server, ReceiverHTTPServer)
            else None
        )
        worker_error = None if worker is None else worker.health_error()
        if worker is not None and worker_error is not None:
            status = (
                HTTPStatus.INTERNAL_SERVER_ERROR
                if worker.terminal_error()
                else HTTPStatus.SERVICE_UNAVAILABLE
            )
            self._send_json(
                status,
                {
                    "status": "error" if worker.terminal_error() else "degraded",
                    "error": worker_error,
                    "service": "health-bridge-receiver",
                    "local_first_default": True,
                },
            )
            return
        self._send_json(
            HTTPStatus.OK,
            {
                "status": "ok",
                "service": "health-bridge-receiver",
                "local_first_default": True,
            },
            extra_headers=self._probe_headers(receiver_server)
            if isinstance(receiver_server, ReceiverHTTPServer)
            else None,
        )

    def _probe_headers(self, server: ReceiverHTTPServer) -> dict[str, str] | None:
        challenge = self.headers.get(PROBE_HEADER)
        if not challenge:
            return None
        host, port = cast("tuple[str,int]", server.server_address)
        if host != self.client_address[0]:
            return None
        reply = self._recorder.listener_reply(host, port, challenge)
        return {PROBE_HEADER: reply, "Cache-Control": "no-store"} if reply else None

    def do_POST(self) -> None:  # noqa: PLR0911
        path = urlparse(self.path).path
        if path == "/v1/pairing/redeem":
            self._route = Route.PAIRING
            self._handle_pairing_redeem()
            return
        if path != "/v1/batches":
            self._send_json(HTTPStatus.NOT_FOUND, {"error": "not_found"})
            return
        self._route = Route.BATCHES
        principal = self._authorize_batch_request()
        if principal is None:
            return
        body = self._read_body()
        if body is None:
            return
        result = DirectHTTPAcceptance(self._recorder.db_path).accept(
            BatchAcceptanceInput(exact_bytes=body, principal=principal)
        )
        # BasedPyright rejects an unreachable default; terminal assert_never follows.
        match result:  # noqa: RUF100 -- no-excuse marker "# noqa: MATCH_OK"
            case DirectBatchAccepted(ingest_result=ingest_result):
                agents = self.headers.get_all("User-Agent", [])
                self._batch = self._recorder.accepted(
                    ingest_result,
                    body,
                    principal.installation_id_hash,
                    agents[0] if len(agents) == 1 else None,
                )
                self._send_json(
                    HTTPStatus.ACCEPTED,
                    _response_for_ingest_result(ingest_result),
                )
                return
            case DirectBatchPayloadInvalid():
                self._send_json(
                    HTTPStatus.UNPROCESSABLE_ENTITY,
                    {"error": "payload does not match health_bridge.batch.v1 schema"},
                )
                return
            case DirectBatchPrincipalMismatch():
                self._send_json(
                    HTTPStatus.FORBIDDEN,
                    {"error": "source_principal_mismatch"},
                )
                return
            case DirectBatchSleepBaselineConflict(
                minimum_reset_epoch=minimum_reset_epoch
            ):
                self._send_json(
                    HTTPStatus.CONFLICT,
                    {
                        "error": "sleep_baseline_reset_epoch_conflict",
                        "minimum_reset_epoch": minimum_reset_epoch,
                    },
                )
                return
            case DirectBatchStorageUnavailable():
                self._send_json(
                    HTTPStatus.INTERNAL_SERVER_ERROR,
                    {"error": "records could not be stored"},
                )
                return
        assert_never(result)

    def _handle_pairing_redeem(self) -> None:
        client_key = self.client_address[0]
        if not self.receiver_server.pairing_redeem_limiter.allow(client_key):
            self._send_json(
                HTTPStatus.TOO_MANY_REQUESTS,
                {"error": "pairing_rate_limited"},
                extra_headers={"Retry-After": str(PAIRING_REDEEM_WINDOW_SECONDS)},
            )
            return
        body = self._read_body(
            max_bytes=MAX_PAIRING_REDEEM_BYTES,
            too_large_error="pairing_request_too_large",
        )
        if body is None:
            return
        try:
            payload = PairingRedeemRequest.model_validate_json(body)
            provisioning = _mailbox_provisioning_transaction(
                self.receiver_server,
                payload,
            )
            completion = redeem_pairing_invitation(
                self._recorder.db_path,
                invitation_secret=payload.invitation_secret,
                invitation_code=payload.invitation_code,
                installation_id=payload.installation_id,
                device_credential=payload.device_credential,
                platform=payload.platform,
                before_commit=provisioning,
            )
            mailbox_completion = provisioning.completion
        except (PairingInvitationError, ValidationError):
            self._reason = Reason.PAIRING_INVALID
            self._send_json(
                HTTPStatus.BAD_REQUEST,
                {"error": "pairing_invitation_invalid"},
            )
            return
        except MailboxConnectionError as exc:
            status, error = _mailbox_connection_error_response(exc)
            if status == HTTPStatus.BAD_REQUEST:
                self._reason = Reason.PAIRING_INVALID
            self._send_json(status, {"error": error})
            return
        except MailboxTransportUnavailableError:
            self._send_json(
                HTTPStatus.SERVICE_UNAVAILABLE,
                {"error": "mailbox_transport_unavailable"},
            )
            return
        except (MailboxKeyStoreError, sqlite3.Error, OSError):
            self._send_json(
                HTTPStatus.INTERNAL_SERVER_ERROR,
                {"error": "pairing_temporarily_unavailable"},
            )
            return
        response: JsonPayload = {
            "schema_id": "health_bridge.receiver_pairing_completion.v1",
            "schema_version": "1.0.0",
            "label": completion.label,
            "receiver_url": completion.receiver_url,
        }
        if mailbox_completion is not None:
            response.update(
                {
                    "mailbox_protocol_version": 1,
                    "mailbox_receiver_id": mailbox_completion.receiver_id,
                    "mailbox_device_id": mailbox_completion.device_id,
                    "mailbox_receiver_binding_id": (
                        mailbox_completion.receiver_binding_id
                    ),
                    "mailbox_connection_generation": (
                        mailbox_completion.connection_generation
                    ),
                    "mailbox_receiver_signing_public_key": (
                        mailbox_completion.receiver_signing_public_key
                    ),
                    "mailbox_receiver_agreement_public_key": (
                        mailbox_completion.receiver_agreement_public_key
                    ),
                    "mailbox_receiver_signing_key_id": (
                        mailbox_completion.receiver_signing_key_id
                    ),
                    "mailbox_receiver_agreement_key_id": (
                        mailbox_completion.receiver_agreement_key_id
                    ),
                }
            )
        self._send_json(HTTPStatus.OK, response)

    def _authorize_batch_request(self) -> ReceiverTokenPrincipal | None:
        try:
            principal = self._authenticated_principal()
        except (sqlite3.Error, OSError):
            self._reason = Reason.AUTH_UNAVAILABLE
            self._send_json(
                HTTPStatus.INTERNAL_SERVER_ERROR,
                {"error": "authentication_temporarily_unavailable"},
            )
            return None
        if principal is not None:
            return principal
        self._send_json(
            HTTPStatus.UNAUTHORIZED,
            {"error": "unauthorized"},
            extra_headers={"WWW-Authenticate": "Bearer"},
        )
        return None

    def _authenticated_principal(self) -> ReceiverTokenPrincipal | None:
        authorization = self.headers.get("Authorization", "")
        scheme, separator, token = authorization.partition(" ")
        # This is an empty parsed header field, not a credential literal.
        empty_token = token == ""  # nosec B105
        if separator == "" or scheme.lower() != "bearer" or empty_token:
            return None
        return authenticate_receiver_token_principal(
            self._recorder.db_path,
            token,
        )

    def _read_body(
        self,
        *,
        max_bytes: int = MAX_BATCH_BYTES,
        too_large_error: str = "batch_too_large",
    ) -> bytes | None:
        content_length_header = self.headers.get("Content-Length")
        if content_length_header is None:
            self._send_json(
                HTTPStatus.LENGTH_REQUIRED,
                {"error": "content_length_required"},
            )
            return None
        try:
            content_length = int(content_length_header)
        except ValueError:
            self._reason = Reason.INVALID_LENGTH
            self._send_json(
                HTTPStatus.BAD_REQUEST,
                {"error": "invalid_content_length"},
            )
            return None
        if content_length < 0:
            self._reason = Reason.INVALID_LENGTH
            self._send_json(
                HTTPStatus.BAD_REQUEST,
                {"error": "invalid_content_length"},
            )
            return None
        if content_length > max_bytes:
            self._send_json(
                HTTPStatus.REQUEST_ENTITY_TOO_LARGE,
                {"error": too_large_error},
            )
            return None
        return self.rfile.read(content_length)

    def _send_json(
        self,
        status: HTTPStatus,
        payload: Mapping[str, JsonPayloadValue],
        extra_headers: dict[str, str] | None = None,
    ) -> None:
        response_body = json.dumps(
            payload,
            sort_keys=True,
            separators=(",", ":"),
        ).encode("utf-8")
        try:
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(response_body)))
            if extra_headers is not None:
                for header_name, header_value in extra_headers.items():
                    self.send_header(header_name, header_value)
            self.end_headers()
            if getattr(self, "command", None) != "HEAD":
                _ = self.wfile.write(response_body)
        except (BrokenPipeError, ConnectionResetError):
            return


def build_receiver_server(
    db_path: Path,
    host: str,
    port: int,
    *,
    mailbox_key_store: MailboxKeyStore | None = None,
    mailbox_connection_store: MailboxConnectionStore | None = None,
) -> ReceiverHTTPServer:
    initialize_database(db_path)
    return ReceiverHTTPServer(
        host=host,
        port=port,
        db_path=db_path,
        mailbox_key_store=mailbox_key_store,
        mailbox_connection_store=mailbox_connection_store,
    )


def _mailbox_provisioning_transaction(
    server: ReceiverHTTPServer,
    payload: PairingRedeemRequest,
) -> _MailboxProvisioningTransaction:
    return _MailboxProvisioningTransaction(
        key_store=server.mailbox_key_store,
        connection_store=server.mailbox_connection_store,
        device_signing_public_key=payload.device_signing_public_key,
        device_agreement_public_key=payload.device_agreement_public_key,
    )


def _mailbox_connection_error_response(
    error: MailboxConnectionError,
) -> tuple[HTTPStatus, str]:
    if error.code is MailboxConnectionErrorCode.MALFORMED:
        return HTTPStatus.BAD_REQUEST, "mailbox_pairing_invalid"
    if error.code is MailboxConnectionErrorCode.CONFLICT:
        return HTTPStatus.CONFLICT, "mailbox_pairing_conflict"
    return HTTPStatus.INTERNAL_SERVER_ERROR, "pairing_temporarily_unavailable"


def serve_receiver(  # noqa: PLR0913 - transport dependencies are explicit.
    db_path: Path,
    host: str,
    port: int,
    *,
    mailbox_key_store: MailboxKeyStore | None = None,
    mailbox_connection_store: MailboxConnectionStore | None = None,
    mailbox_root: Path | None = None,
) -> None:
    initialize_database(db_path)
    worker = None
    if mailbox_root is not None:
        if mailbox_key_store is None or mailbox_connection_store is None:
            worker = MailboxRuntimeWorker(db_path=db_path, mailbox_root=mailbox_root)
        else:
            worker = MailboxRuntimeWorker(
                db_path=db_path,
                mailbox_root=mailbox_root,
                pairing_keys=mailbox_key_store,
                pairing_connections=mailbox_connection_store,
            )
    with (
        database_lifecycle_lock(db_path, exclusive=False, create=False),
        (
            ReceiverHTTPServer(
                host=host,
                port=port,
                db_path=db_path,
                mailbox_key_store=mailbox_key_store,
                mailbox_connection_store=mailbox_connection_store,
                mailbox_worker=worker,
            )
            if worker is not None
            else ReceiverHTTPServer(
                host=host,
                port=port,
                db_path=db_path,
                mailbox_key_store=mailbox_key_store,
                mailbox_connection_store=mailbox_connection_store,
            )
        ) as server,
    ):
        if worker is not None:
            worker.start()
        try:
            server.serve_forever()
        finally:
            if worker is not None and worker.stop() is False:
                raise RuntimeError(_MAILBOX_SHUTDOWN_ERROR)


def _response_for_ingest_result(result: IngestResult) -> dict[str, str | int]:
    return {
        "status": result.status,
        "source": "receiver",
        "source_count": result.source_count,
        "health_type_count": result.health_type_count,
        "sample_count": result.sample_count,
        "workout_count": result.workout_count,
        "sleep_session_count": result.sleep_session_count,
        "deleted_record_count": result.deleted_record_count,
        "sync_cursor_count": result.sync_cursor_count,
    }


def server_port(server: ReceiverHTTPServer) -> int:
    return cast("tuple[str, int]", server.server_address)[1]
