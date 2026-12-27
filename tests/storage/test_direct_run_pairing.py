import json
import subprocess
from pathlib import Path

import pytest

from health_bridge.contract import HealthBridgeBatchV1
from health_bridge.ingest import ingest_fixture
from health_bridge.receiver.batch_acceptance import (
    BatchAcceptanceCore,
    BatchAcceptanceInput,
    PreparedBatch,
)
from health_bridge.receiver.tokens import (
    authenticate_receiver_token_principal,
    create_receiver_token,
)
from health_bridge.storage import database
from health_bridge.storage.database import connect_database, initialize_database
from health_bridge.storage.sqlite_rows import fetch_one_int
from tests.receiver.test_legacy_http_contract import (
    FIXTURE_PATH,
    post_raw_batch,
    running_receiver,
)
from tests.receiver.test_receiver_source_binding import (
    INSTALLATION_A,
    TOKEN_A,
    pair,
    with_source_key,
)


def phone_batch() -> bytes:
    return (
        with_source_key(
            HealthBridgeBatchV1.model_validate_json(FIXTURE_PATH.read_bytes()),
            "apple_health.phone",
        )
        .model_dump_json()
        .encode()
    )


def _count(db: Path) -> int:
    with connect_database(db) as connection:
        return fetch_one_int(
            connection,
            "select count(*) from sync_runs where direct_token_id is not null",
        )


@pytest.mark.parametrize("version", [14, 17, 18])
def test_nullable_upgrade_never_guesses_history(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, version: int
) -> None:
    db = tmp_path / "store"
    with monkeypatch.context() as patch:
        patch.setattr(database, "MIGRATION_IDS", database.MIGRATION_IDS[:version])
        _ = ingest_fixture(db, FIXTURE_PATH)
    initialize_database(db)
    initialize_database(db)
    assert _count(db) == 0
    with connect_database(db) as cx:
        assert fetch_one_int(cx, "select count(*) from sync_runs") == 1
        assert (
            fetch_one_int(
                cx,
                """select count(*) from schema_migrations
                where migration_id='018_direct_run_pairing'""",
            )
            == 1
        )


def test_authenticated_commit_replay_and_wire_privacy(tmp_path: Path) -> None:
    db = tmp_path / "store"
    pair(db, installation_id=INSTALLATION_A, token=TOKEN_A, suffix="a")
    principal = authenticate_receiver_token_principal(db, TOKEN_A)
    assert principal
    assert principal.token_id
    assert _count(db) == 0
    with running_receiver(db) as port:
        for _ in range(2):
            result = post_raw_batch(port, TOKEN_A, phone_batch())
            assert result.status == 202
            assert b"token" not in result.body
            assert b"hash" not in result.body
    with connect_database(db) as cx:
        assert (
            fetch_one_int(
                cx,
                """select count(*) from sync_runs where direct_token_id=?
                and origin='direct' and status='succeeded'""",
                (str(principal.token_id),),
            )
            == 2
        )
    request: dict[str, object] = {
        "jsonrpc": "2.0",
        "id": 1,
        "method": "tools/call",
        "params": {"name": "get_bridge_status", "arguments": {}},
    }
    mcp = subprocess.run(
        ["health-bridge", "mcp", "start", "--db", str(db)],
        input=json.dumps(request) + "\n",
        capture_output=True,
        text=True,
        check=True,
        timeout=15,
    )
    assert "direct_token_id" not in mcp.stdout
    assert "receiver_token_id" not in mcp.stdout
    assert "token_hash" not in mcp.stdout
    assert TOKEN_A not in mcp.stdout
    assert "structuredContent" in mcp.stdout or "content" in mcp.stdout


def test_unbound_direct_has_no_attribution(tmp_path: Path) -> None:
    db = tmp_path / "store"
    issued = create_receiver_token(db, label="fixture")
    with running_receiver(db) as port:
        assert (
            post_raw_batch(port, issued.token, FIXTURE_PATH.read_bytes()).status == 202
        )
    assert _count(db) == 0


def test_revoked_after_preparation_is_not_a_receipt(tmp_path: Path) -> None:
    db = tmp_path / "store"
    pair(db, installation_id=INSTALLATION_A, token=TOKEN_A, suffix="a")
    principal = authenticate_receiver_token_principal(db, TOKEN_A)
    assert principal
    prepared = BatchAcceptanceCore.prepare(
        BatchAcceptanceInput(phone_batch(), principal)
    )
    assert isinstance(prepared, PreparedBatch)
    with connect_database(db) as cx:
        _ = cx.execute("update receiver_tokens set revoked_at=created_at")
    _ = BatchAcceptanceCore.commit(db, prepared, "receiver")
    assert _count(db) == 0


def test_rollback_keeps_failed_run_unattributed(tmp_path: Path) -> None:
    db = tmp_path / "store"
    pair(db, installation_id=INSTALLATION_A, token=TOKEN_A, suffix="a")
    with connect_database(db) as cx:
        _ = cx.execute("""create trigger reject_run
            before update of direct_token_id on sync_runs
            begin select raise(abort,'synthetic failure'); end""")
    with running_receiver(db) as port:
        assert post_raw_batch(port, TOKEN_A, phone_batch()).status == 500
    assert _count(db) == 0
    with connect_database(db) as cx:
        assert (
            fetch_one_int(cx, "select count(*) from sync_runs where status='failed'")
            == 1
        )
        assert fetch_one_int(cx, "select count(*) from samples") == 0
