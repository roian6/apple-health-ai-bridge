import hashlib
import json
import os
import sqlite3
from collections.abc import Generator
from contextlib import closing, contextmanager
from pathlib import Path
from threading import Thread
from typing import TYPE_CHECKING, cast
from urllib.error import HTTPError
from urllib.request import Request, urlopen

import pytest
from pydantic import TypeAdapter

if TYPE_CHECKING:
    from http.client import HTTPResponse

from health_bridge.contract import HealthBridgeBatchV1
from health_bridge.contract.batch_v1 import SyncCursor
from health_bridge.receiver.invitations import (
    create_pairing_invitation,
    redeem_pairing_invitation,
)
from health_bridge.receiver.server import build_receiver_server, server_port
from health_bridge.receiver.tokens import create_receiver_token

INSTALLATION_A = "00000000-0000-4000-8000-000000000001"
INSTALLATION_B = "00000000-0000-4000-8000-000000000002"
TOKEN_A = "hb_" + "a" * 64
TOKEN_B = "hb_" + "b" * 64
ERROR_BODY_ADAPTER = TypeAdapter(dict[str, str])
COUNT_ROW_ADAPTER = TypeAdapter(tuple[int])


def canonical_source_key(installation_id: str) -> str:
    digest = hashlib.sha256(
        f"health-bridge-pairing:installation:{installation_id}".encode()
    ).hexdigest()
    return f"apple_health.phone.{digest}"


@contextmanager
def running_receiver(db_path: Path) -> Generator[str, None, None]:
    server = build_receiver_server(db_path, host="127.0.0.1", port=0)
    thread = Thread(
        target=server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True
    )
    thread.start()
    try:
        yield f"http://127.0.0.1:{server_port(server)}/v1/batches"
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=5)


def pair(db_path: Path, *, installation_id: str, token: str, suffix: str) -> None:
    invitation = create_pairing_invitation(
        db_path,
        label=f"iphone-{suffix}",
        receiver_url="https://health.example.test/v1/batches",
        invitation_secret=f"hbi_{suffix}_synthetic_secret",
        invitation_code=("ABCDE-FGHJK-MNPQR" if suffix == "a" else "RSTUV-WXYZ2-34567"),
    )
    _ = redeem_pairing_invitation(
        db_path,
        installation_id=installation_id,
        device_credential=token,
        platform="ios",
        invitation_secret=invitation.invitation_secret,
    )


def with_source_key(batch: HealthBridgeBatchV1, source_key: str) -> HealthBridgeBatchV1:
    return batch.model_copy(
        update={
            "sources": tuple(
                source.model_copy(update={"source_key": source_key})
                for source in batch.sources
            ),
            "samples": tuple(
                sample.model_copy(update={"source_key": source_key})
                for sample in batch.samples
            ),
            "workouts": tuple(
                workout.model_copy(update={"source_key": source_key})
                for workout in batch.workouts
            ),
            "sleep_sessions": tuple(
                session.model_copy(update={"source_key": source_key})
                for session in batch.sleep_sessions
            ),
            "deleted_records": tuple(
                deleted.model_copy(update={"source_key": source_key})
                for deleted in batch.deleted_records
            ),
            "sync": batch.sync.model_copy(
                update={
                    "cursors": tuple(
                        cursor.model_copy(update={"source_key": source_key})
                        for cursor in batch.sync.cursors
                    )
                }
            ),
        }
    )


def post_batch(url: str, token: str, batch: HealthBridgeBatchV1) -> int:
    return post_bytes(url, token, batch.model_dump_json().encode())


def post_bytes(
    url: str, token: str, data: bytes, *, expected_counts: Path | None = None
) -> int:
    request = Request(
        url,
        data=data,
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
        },
        method="POST",
    )
    with cast("HTTPResponse", urlopen(request, timeout=5)) as response:
        body = response.read()
        if expected_counts is not None:
            assert response.headers.get_content_type() == "application/json"
            counts = TypeAdapter(dict[str, int]).validate_json(
                expected_counts.read_bytes()
            )
            receipt = TypeAdapter(dict[str, int | str]).validate_json(body, strict=True)
            assert receipt == {"status": "succeeded", "source": "receiver", **counts}
        return int(response.status)


def test_v2_tokens_bind_all_claimed_sources_to_the_paired_installation(
    tmp_path: Path,
) -> None:
    db_path = tmp_path / "receiver.sqlite"
    pair(db_path, installation_id=INSTALLATION_A, token=TOKEN_A, suffix="a")
    pair(db_path, installation_id=INSTALLATION_B, token=TOKEN_B, suffix="b")
    fixture = HealthBridgeBatchV1.model_validate_json(
        Path("fixtures/health_bridge_batch_v1.synthetic.json").read_bytes()
    )
    shared_claim = with_source_key(fixture, "apple_health.phone")

    with running_receiver(db_path) as url:
        assert post_batch(url, TOKEN_A, shared_claim) == 202
        assert post_batch(url, TOKEN_B, shared_claim) == 202

        mismatched_claim = with_source_key(
            fixture,
            f"apple_health.phone.{INSTALLATION_A}",
        )
        try:
            _ = post_batch(url, TOKEN_B, mismatched_claim)
        except HTTPError as error:
            mismatch_status = error.code
            mismatch_body = ERROR_BODY_ADAPTER.validate_python(json.loads(error.read()))
            error.close()
        else:
            message = "cross-installation source claim unexpectedly succeeded"
            raise AssertionError(message)

        target_id = fixture.samples[0].client_record_id
        b_delete = with_source_key(
            fixture.model_copy(
                update={
                    "samples": (),
                    "workouts": (),
                    "sleep_sessions": (),
                    "deleted_records": (
                        fixture.deleted_records[0].model_copy(
                            update={"client_record_id": target_id}
                        ),
                    ),
                    "sync": fixture.sync.model_copy(update={"cursors": ()}),
                }
            ),
            "apple_health.phone",
        )
        assert post_batch(url, TOKEN_B, b_delete) == 202

    with closing(sqlite3.connect(db_path)) as connection, connection:
        source_keys = connection.execute(
            "select source_key from sources order by source_key"
        ).fetchall()
        samples_by_source = connection.execute(
            """
            select sources.source_key, count(*)
            from samples join sources using (source_id)
            group by sources.source_key order by sources.source_key
            """
        ).fetchall()
        a_target_count = COUNT_ROW_ADAPTER.validate_python(
            connection.execute(
                """
                select count(*)
                from samples join sources using (source_id)
                where samples.client_record_id = ?
                  and sources.source_key = ?
                """,
                (target_id, canonical_source_key(INSTALLATION_A)),
            ).fetchone()
        )

    assert mismatch_status == 403
    assert mismatch_body == {"error": "source_principal_mismatch"}
    assert source_keys == sorted(
        [
            (canonical_source_key(INSTALLATION_A),),
            (canonical_source_key(INSTALLATION_B),),
        ]
    )
    assert len(samples_by_source) == 2
    assert a_target_count == (1,)


def test_unmapped_legacy_token_cannot_claim_private_phone_namespace(
    tmp_path: Path,
) -> None:
    db_path = tmp_path / "receiver.sqlite"
    token = "hb_" + "c" * 64
    _ = create_receiver_token(db_path, label="legacy", token=token)
    fixture = HealthBridgeBatchV1.model_validate_json(
        Path("fixtures/health_bridge_batch_v1.synthetic.json").read_bytes()
    )
    phone_claim = with_source_key(fixture, "apple_health.phone")

    with running_receiver(db_path) as url:
        try:
            _ = post_batch(url, token, phone_claim)
        except HTTPError as error:
            status = error.code
            body = ERROR_BODY_ADAPTER.validate_python(json.loads(error.read()))
            error.close()
        else:
            message = "legacy token unexpectedly claimed private phone namespace"
            raise AssertionError(message)

    assert status == 403
    assert body == {"error": "source_principal_mismatch"}


def test_paired_sleep_conflict_only_for_older_ordered_reset(tmp_path: Path) -> None:
    db = tmp_path / "sleep.sqlite"
    pair(db, installation_id=INSTALLATION_A, token=TOKEN_A, suffix="a")
    fixture = HealthBridgeBatchV1.model_validate_json(
        Path("fixtures/health_bridge_batch_v1.synthetic.json").read_bytes()
    )
    source = f"apple_health.phone.{INSTALLATION_A}"
    batch = with_source_key(fixture, source)

    def submission(epoch: int | None) -> HealthBridgeBatchV1:
        cursors = [
            SyncCursor(
                source_key=source,
                cursor_kind="anchored_sleep_sync",
                cursor_value="synthetic",
            )
        ]
        if epoch is not None:
            cursors.append(
                SyncCursor(
                    source_key=source,
                    cursor_kind="anchored_sleep_baseline_reset",
                    cursor_value=f"v2:{epoch}",
                )
            )
        return batch.model_copy(
            update={
                "samples": (),
                "workouts": (),
                "deleted_records": (),
                "sync": batch.sync.model_copy(update={"cursors": tuple(cursors)}),
            }
        )

    with running_receiver(db) as url, closing(sqlite3.connect(db)) as connection:
        for stored in (8, 2**64 - 3, 2**64 - 1):
            assert post_batch(url, TOKEN_A, submission(stored)) == 202
            assert post_batch(url, TOKEN_A, submission(stored)) == 202
            assert post_batch(url, TOKEN_A, submission(None)) == 202
            with pytest.raises(HTTPError) as exc:
                _ = post_batch(url, TOKEN_A, submission(7 if stored == 8 else 8))
            with closing(exc.value) as rejection:
                assert rejection.code == 409
                assert rejection.headers.get_content_type() == "application/json"
                assert json.loads(rejection.read()) == {
                    "error": "sleep_baseline_reset_epoch_conflict",
                    "minimum_reset_epoch": stored,
                }
            assert connection.execute(
                """select cursor_value from sync_cursors
                   where cursor_kind='anchored_sleep_baseline_reset'"""
            ).fetchall() == [(f"v2:{stored}",)]


def _assert_mixed_source_replay(tmp_path: Path, replay: Path) -> None:
    # Paired aliases collapse before the Receiver computes every distinct count.
    mixed_db = tmp_path / "mixed.sqlite"
    pair(mixed_db, installation_id=INSTALLATION_A, token=TOKEN_A, suffix="a")
    expected = replay / "mixed.counts.json"
    with (
        running_receiver(mixed_db) as url,
        closing(sqlite3.connect(mixed_db)) as mixed_db_connection,
    ):
        for name in (
            "mixed",
            "mixed-hex-prefix",
            "mixed-underscore",
            "mixed-no-metadata",
            "mixed-blood_respiratory",
            "mixed-environmental",
            "mixed-fitness",
            "mixed-other",
            "mixed-provider_specific",
        ):
            mixed = (replay / f"{name}.json").read_bytes()
            if name in {"mixed-hex-prefix", "mixed-underscore"}:
                suffix = (
                    b"0x000000000040008000000000000001"
                    if name == "mixed-hex-prefix"
                    else b"0000000_000040008000000000000001"
                )
                assert suffix in mixed
                foreign = mixed.replace(suffix, suffix[:-1] + b"2")
                with pytest.raises(HTTPError) as exc:
                    _ = post_bytes(url, TOKEN_A, foreign)
                with closing(exc.value) as rejection:
                    assert rejection.code == 403
                    assert json.loads(rejection.read()) == {
                        "error": "source_principal_mismatch"
                    }
            for _ in range(2):
                assert post_bytes(url, TOKEN_A, mixed, expected_counts=expected) == 202
                assert mixed_db_connection.execute(
                    """select (select count(*) from sources),
                              (select count(*) from health_types),
                              (select count(*) from samples),
                              (select count(*) from workouts),
                              (select count(*) from sleep_sessions),
                              (select count(*) from deleted_records),
                              (select count(*) from sync_cursors)"""
                ).fetchone() == (1, 4, 3, 1, 1, 1, 1)


def test_native_direct_packing_parity_and_retry(tmp_path: Path) -> None:
    """Use the same empty scratch directory for the Swift exporter and this test."""
    replay = os.environ.get("HEALTH_BRIDGE_SYNTHETIC_REPLAY")
    if not replay:
        pytest.skip("Set HEALTH_BRIDGE_SYNTHETIC_REPLAY for the Swift export")

    _assert_mixed_source_replay(tmp_path, Path(replay))

    # Exclude only surrogate row IDs and server ingestion timestamps.
    queries = (
        "select source_key, name, kind, bundle_id, device_model from sources",
        """select type_code, display_name, category, default_unit,
                  sensitivity from health_types order by type_code""",
        """select source_id, type_code, client_record_id, start_time,
                  end_time, value, unit, metadata_json
           from samples order by type_code""",
        """select source_id, cursor_kind, cursor_value
           from sync_cursors order by cursor_kind""",
        "select * from daily_projection_owners order by type_code",
        "select * from daily_projection_records order by type_code, client_record_id",
        "select * from daily_projection_fences order by type_code, fingerprint",
        "select * from daily_projection_replays order by fingerprint",
    )
    snapshots: list[list[object]] = []
    for stream, count in (("single", 13), ("packed", 2)):
        db = tmp_path / f"{stream}.sqlite"
        pair(db, installation_id=INSTALLATION_A, token=TOKEN_A, suffix="a")
        bodies = [
            (Path(replay) / f"{stream}-{index}.json").read_bytes()
            for index in range(count)
        ]
        with running_receiver(db) as url, closing(sqlite3.connect(db)) as connection:
            for attempt in (1, 2):
                for index, body in enumerate(bodies):
                    counts = Path(replay) / f"{stream}-{index}.counts.json"
                    assert post_bytes(url, TOKEN_A, body, expected_counts=counts) == 202
                rows = [connection.execute(sql).fetchall() for sql in queries]
                assert [len(table) for table in rows[:7]] == [1, 13, 3, 3, 13, 3, 13]
                assert connection.execute(
                    "select count(*) from daily_projection_fences where uncertain=1"
                ).fetchone() == (10,)
                assert connection.execute(
                    "select count(*) from sync_runs where status='succeeded'"
                ).fetchone() == (count * attempt,)
                snapshots.append(list(rows))
                assert snapshots[-1] == snapshots[0]

    # Single, byte-split, multi-chunk, and two raw Steps with a legacy day.
    for stream, count, survivors, tombstones in (
        ("0", 1, 0, 1),
        ("499", 2, 499, 1),
        ("1000", 3, 1_000, 1),
        ("steps", 1, 0, 3),
    ):
        bodies = [
            (Path(replay) / f"collision-{stream}-{index}.json").read_bytes()
            for index in range(count)
        ]
        deleted = [
            item
            for body in bodies
            for item in HealthBridgeBatchV1.model_validate_json(body).deleted_records
        ]
        assert len(deleted) == tombstones
        db = tmp_path / f"collision-{stream}.sqlite"
        pair(db, installation_id=INSTALLATION_A, token=TOKEN_A, suffix="a")
        with running_receiver(db) as url, closing(sqlite3.connect(db)) as connection:
            for _ in range(2):
                for body in bodies:
                    assert post_bytes(url, TOKEN_A, body) == 202
                for item in deleted:
                    assert connection.execute(
                        """select
                            (select count(*) from samples where client_record_id=?),
                            (select count(*) from deleted_records
                             where record_family='sample' and client_record_id=?)""",
                        (item.client_record_id, item.client_record_id),
                    ).fetchone() == (0, 1)
                assert connection.execute(
                    "select count(*) from samples"
                ).fetchone() == (survivors,)
                assert connection.execute(
                    "select count(*) from daily_projection_fences where uncertain=1"
                ).fetchone() == (0,)
