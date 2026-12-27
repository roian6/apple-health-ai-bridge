from __future__ import annotations

from dataclasses import dataclass, field
from typing import TYPE_CHECKING, TypeAlias, final

from pydantic import ValidationError

from health_bridge.contract import HealthBridgeBatchV1
from health_bridge.ingest import (
    ingest_batch,
    ingest_batch_in_connection,
)
from health_bridge.receiver.source_binding import (
    SourcePrincipalMismatchError,
    bind_batch_to_principal,
)
from health_bridge.storage.daily_projections import (
    ProjectionObservationInvalidError,
    parse_observations,
)

if TYPE_CHECKING:
    import sqlite3
    from pathlib import Path

    from health_bridge.ingest import TransactionalIngestResult
    from health_bridge.receiver.tokens import ReceiverTokenPrincipal
    from health_bridge.storage.models import IngestResult


@dataclass(frozen=True, slots=True)
class BatchAcceptanceInput:
    exact_bytes: bytes
    principal: ReceiverTokenPrincipal


@dataclass(frozen=True, slots=True)
class PreparedBatch:
    exact_bytes: bytes
    batch: HealthBridgeBatchV1
    direct_token_id: int | None = field(default=None, repr=False)


@dataclass(frozen=True, slots=True)
class BatchPayloadInvalid:
    pass


@dataclass(frozen=True, slots=True)
class BatchPrincipalMismatch:
    pass


BatchPreparationResult: TypeAlias = (
    PreparedBatch | BatchPayloadInvalid | BatchPrincipalMismatch
)


@final
class BatchAcceptanceCore:
    @staticmethod
    def prepare(value: BatchAcceptanceInput) -> BatchPreparationResult:
        try:
            batch = HealthBridgeBatchV1.model_validate_json(value.exact_bytes)
        except ValidationError:
            return BatchPayloadInvalid()
        try:
            bound = bind_batch_to_principal(batch, value.principal)
        except SourcePrincipalMismatchError:
            return BatchPrincipalMismatch()
        try:
            _ = parse_observations(bound)
        except (ValidationError, ProjectionObservationInvalidError):
            return BatchPayloadInvalid()
        return PreparedBatch(
            exact_bytes=value.exact_bytes,
            batch=bound,
            direct_token_id=value.principal.token_id
            if value.principal.is_device_bound
            else None,
        )

    @staticmethod
    def commit(
        db_path: Path,
        prepared: PreparedBatch,
        source_name: str,
    ) -> IngestResult:
        return ingest_batch(
            db_path,
            prepared.batch,
            source_name,
            origin="direct",
            direct_token_id=prepared.direct_token_id,
        )

    @staticmethod
    def commit_in_connection(
        connection: sqlite3.Connection,
        prepared: PreparedBatch,
        source_name: str,
    ) -> TransactionalIngestResult:
        return ingest_batch_in_connection(
            connection, prepared.batch, source_name, origin="mailbox"
        )
