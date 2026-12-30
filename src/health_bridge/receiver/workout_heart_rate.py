"""Pure reconciliation for one completed workout. No transport or storage hooks."""

from __future__ import annotations

import re
from typing import TYPE_CHECKING, Self

from pydantic import ValidationError, model_validator

from health_bridge.contract._batch_json import BatchJsonError, validate_batch_json
from health_bridge.contract.batch_v1 import (
    OmittableNonNegativeFloat,
    StrictModel,
    UtcTimestamp,
    Workout,
    utc_datetime,
)
from health_bridge.receiver.source_binding import (
    LEGACY_PHONE_SOURCE_KEY,
    PHONE_SOURCE_PREFIX,
)

if TYPE_CHECKING:
    from datetime import datetime

    from health_bridge.receiver.tokens import ReceiverTokenPrincipal


class HeartRateBPM(StrictModel):
    minimum: OmittableNonNegativeFloat = None
    average: OmittableNonNegativeFloat = None
    maximum: OmittableNonNegativeFloat = None

    @model_validator(mode="after")
    def check_values(self) -> Self:
        ordered = (self.minimum, self.average, self.maximum)
        values = [value for value in ordered if value is not None]
        if not values or values[0] <= 0 or values != sorted(values):
            message = "Expected positive, ordered workout statistics"
            raise ValueError(message)
        return self


class WorkoutHeartRate(StrictModel):
    workout: Workout
    observed_at: UtcTimestamp
    heart_rate_bpm: HeartRateBPM


def reconcile_heart_rate(
    payload: bytes,
    *,
    principal: ReceiverTokenPrincipal,
    current: Workout | None,
    previous: WorkoutHeartRate | None,
    received_at: datetime,
) -> WorkoutHeartRate | None:
    """Match an independently resolved, unique live summary or withhold the result.

    The caller supplies trusted receiver time and device scope. None never means
    delete. The candidate conveys no receipt or permission to read.
    """
    installation = principal.installation_id_hash
    if (
        not installation
        or not re.fullmatch(r"[0-9a-f]{64}", installation)
        or principal.token_id is None
        or principal.token_id <= 0
        or current is None
        or current.source_key != PHONE_SOURCE_PREFIX + installation
        or received_at.utcoffset() is None
    ):
        return None
    try:
        validate_batch_json(payload.decode("utf-8"))
        candidate = WorkoutHeartRate.model_validate_json(payload)
    except (BatchJsonError, UnicodeDecodeError, ValidationError, RecursionError):
        return None

    expected = current.model_copy(update={"source_key": LEGACY_PHONE_SOURCE_KEY})
    observed = utc_datetime(candidate.observed_at)
    if (
        not re.fullmatch(
            r"hk-workout-[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}",
            current.client_record_id,
        )
        or candidate.workout != expected
        or current.duration_seconds <= 0
        or not utc_datetime(current.end_time) <= observed <= received_at
    ):
        return None
    bound = candidate.model_copy(update={"workout": current})
    if previous is None:
        return bound
    if (
        previous.workout.source_key != current.source_key
        or previous.workout.client_record_id != current.client_record_id
        or bound.observed_at <= previous.observed_at
    ):
        return previous if previous == bound else None
    return bound
