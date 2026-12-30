from __future__ import annotations

import json
from datetime import UTC, datetime
from pathlib import Path
from typing import TYPE_CHECKING, Final

import pytest

from health_bridge.contract import delivery_v1 as delivery
from health_bridge.contract.batch_v1 import Workout
from health_bridge.receiver.batch_acceptance import BatchAcceptanceInput
from health_bridge.receiver.direct_http_acceptance import (
    DirectBatchPayloadInvalid,
    DirectHTTPAcceptance,
)
from health_bridge.receiver.source_binding import PHONE_SOURCE_PREFIX
from health_bridge.receiver.tokens import ReceiverTokenPrincipal
from health_bridge.receiver.workout_heart_rate import (
    WorkoutHeartRate,
    reconcile_heart_rate,
)
from tests.contract.delivery_v1_support import error_code
from tests.fixture_helpers import FIXTURE_PATH

if TYPE_CHECKING:
    from tests.contract.delivery_v1_support import Contexts

pytest_plugins = ("tests.contract.delivery_v1_fixtures",)

FIXTURES = Path("tests/fixtures")
REQUEST: Final = (FIXTURES / "workout_heart_rate_request.synthetic.json").read_bytes()
RESPONSE = FIXTURES / "workout_heart_rate_response.synthetic.json"
PHONE = ReceiverTokenPrincipal("a" * 64, token_id=1)
CURRENT = Workout(
    client_record_id="hk-workout-00000000-0000-4000-8000-000000000001",
    source_key=PHONE_SOURCE_PREFIX + "a" * 64,
    workout_type="walking",
    start_time="2001-01-01T00:00:00Z",
    end_time="2001-01-01T00:02:00Z",
    duration_seconds=90,
    energy_kcal=0,
)
NOW = datetime(2001, 1, 1, 0, 5, tzinfo=UTC)


def match(
    payload: bytes = REQUEST,
    *,
    principal: ReceiverTokenPrincipal = PHONE,
    summary: Workout | None = CURRENT,
    previous: WorkoutHeartRate | None = None,
) -> WorkoutHeartRate | None:
    return reconcile_heart_rate(
        payload,
        principal=principal,
        current=summary,
        previous=previous,
        received_at=NOW,
    )


def test_exact_summary_and_statistics_without_source_identifiers() -> None:
    result = match()
    assert result is not None
    assert result.workout == CURRENT
    assert result.workout.energy_kcal == 0
    assert result.workout.distance_meters is None
    response = result.model_dump_json(exclude={"workout"}, exclude_none=True)
    assert json.loads(response) == json.loads(RESPONSE.read_bytes())


def test_matching_times_do_not_authorize_other_records() -> None:
    assert match(summary=None) is None
    assert match(principal=ReceiverTokenPrincipal(None)) is None
    assert match(principal=ReceiverTokenPrincipal("a" * 64)) is None
    assert match(principal=ReceiverTokenPrincipal("b" * 64, token_id=2)) is None
    assert match(REQUEST.replace(b"phone", b"watch")) is None
    assert match(REQUEST.replace(b"000000000001", b"000000000002")) is None
    assert match(REQUEST.replace(b'"energy_kcal": 0', b'"distance_meters": 0')) is None


def test_idempotence_and_strictly_newer_replacement() -> None:
    first = match()
    assert first is not None
    assert match(previous=first) is first
    different = REQUEST.replace(b"100.5", b"101.5")
    assert match(different, previous=first) is None
    assert match(REQUEST.replace(b"00:03", b"00:06"), previous=first) is None
    sparse = different.replace(b'    "minimum": 80,\n', b"")
    correction = sparse.replace(b"00:03", b"00:04")
    revised = match(correction, previous=first)
    assert revised is not None
    assert revised.heart_rate_bpm.average == 101.5
    assert revised.heart_rate_bpm.minimum is None
    assert match(correction, previous=revised) is revised
    assert match(previous=revised) is None
    foreign = first.model_copy(
        update={"workout": CURRENT.model_copy(update={"source_key": "synthetic.other"})}
    )
    assert match(correction, previous=foreign) is None


@pytest.mark.parametrize(
    "value",
    [b"null", b"false", b'"90"', b"0", b"-1", b"79", b"121", b"NaN", b"1e999"],
)
def test_invalid_statistics(value: bytes) -> None:
    assert match(REQUEST.replace(b"100.5", value)) is None


def test_correction_requires_the_current_summary() -> None:
    earlier = match()
    assert earlier is not None
    corrected = CURRENT.model_copy(update={"duration_seconds": 85})
    assert match(summary=corrected, previous=earlier) is None
    new = REQUEST.replace(b"00:03", b"00:04").replace(b": 90,", b": 85,")
    assert match(new, previous=earlier) is None
    result = match(new, summary=corrected, previous=earlier)
    assert result is not None
    assert result.workout == corrected


def test_closed_request_shape() -> None:
    assert match(REQUEST.replace(b"00:03", b"00:01")) is None
    assert match(REQUEST.replace(b"100.5", b'90, "average": 91')) is None
    assert match(REQUEST.replace(b"100.5", b'90, "samples": []')) is None
    assert match(REQUEST.split(b'"minimum"')[0] + b"}}") is None


def test_shipping_batch_readers_reject_proposal(
    tmp_path: Path, contexts: Contexts
) -> None:
    db = tmp_path / "unopened.sqlite"
    legacy = FIXTURE_PATH.read_bytes()
    nested = legacy.replace(
        b'"workout_type":', b'"heart_rate_bpm": {"average": 90}, "workout_type":'
    )
    seal, opening, _, _ = contexts
    for body, principal in ((REQUEST, PHONE), (nested, ReceiverTokenPrincipal(None))):
        submitted = BatchAcceptanceInput(body, principal)
        result = DirectHTTPAcceptance(db).accept(submitted)
        assert isinstance(result, DirectBatchPayloadInvalid)
        envelope = delivery.create_delivery_envelope(body, seal)
        with pytest.raises(delivery.DeliveryProtocolError) as exc:
            _ = delivery.open_delivery_envelope(envelope.to_bytes(), opening)
        assert error_code(exc) == "payload_invalid"
    assert not db.exists()
