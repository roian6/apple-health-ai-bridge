from pathlib import Path

import pytest

from health_bridge.cli_setup_pairing import pairing
from health_bridge.cli_ui_protocol import Finish
from health_bridge.receiver.tokens import authenticate_receiver_token_principal
from health_bridge.storage.database import connect_database
from health_bridge.storage.sqlite_rows import fetch_one_int
from tests.cli.pairing_support import issue, observe, page, prepare, redeem
from tests.receiver.test_legacy_http_contract import post_raw_batch, running_receiver
from tests.receiver.test_receiver_source_binding import (
    INSTALLATION_A,
    INSTALLATION_B,
    TOKEN_A,
    TOKEN_B,
    pair,
)
from tests.storage.test_direct_run_pairing import phone_batch


@pytest.fixture
def paired(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    db = prepare(tmp_path, monkeypatch)
    assert issue().state == "pending"
    redeem(db)
    assert observe().state == "paired"
    return db


def test_unrelated_phone_and_auth_only_do_not_count(paired: Path) -> None:
    pair(paired, installation_id=INSTALLATION_B, token=TOKEN_B, suffix="b")
    with running_receiver(paired) as port:
        assert post_raw_batch(port, TOKEN_B, phone_batch()).status == 202
        assert authenticate_receiver_token_principal(paired, TOKEN_A)
        assert observe().state == "paired"
        assert post_raw_batch(port, TOKEN_A, phone_batch()).status == 202
    assert observe().state == "received"


@pytest.mark.parametrize(
    "change", ["cursor", "deleted", "old", "failed", "mailbox", "revoked", "mapping"]
)
def test_only_matching_live_positive_direct_counts(paired: Path, change: str) -> None:
    with running_receiver(paired) as port:
        assert post_raw_batch(port, TOKEN_A, phone_batch()).status == 202
    with connect_database(paired) as cx:
        match change:
            case "cursor" | "deleted":
                _ = cx.execute(
                    """update sync_runs set sample_count=0,workout_count=0,
                    sleep_session_count=0,
                    deleted_record_count=?,sync_cursor_count=1""",
                    (int(change == "deleted"),),
                )
            case "old":
                _ = cx.execute("update sync_runs set direct_token_id=null")
            case "failed":
                _ = cx.execute("update sync_runs set status='failed'")
            case "mailbox":
                _ = cx.execute("update sync_runs set origin='mailbox'")
            case "revoked":
                _ = cx.execute("update receiver_tokens set revoked_at=created_at")
            case _:
                _ = cx.execute("delete from receiver_token_devices")
    assert observe().state == (
        "inactive" if change in {"mapping", "revoked"} else "paired"
    )


def test_new_generation_on_same_installation_invalidates_old_receipt(
    paired: Path,
) -> None:
    with running_receiver(paired) as port:
        assert post_raw_batch(port, TOKEN_A, phone_batch()).status == 202
    assert observe().state == "received"
    pair(paired, installation_id=INSTALLATION_A, token=TOKEN_B, suffix="b")
    assert observe().state == "inactive"


def test_only_remove_selected_verified_page_after_receipt(paired: Path) -> None:
    invitation = page()
    sibling = invitation.with_name("other.html")
    _ = sibling.write_text("other")
    request = Finish(snapshot=observe().snapshot, confirmed=True)
    assert pairing(request).state == "paired"
    assert invitation.exists()
    with running_receiver(paired) as port:
        assert post_raw_batch(port, TOKEN_A, phone_batch()).status == 202
    assert pairing(request).state == "received"
    assert not invitation.exists()
    assert sibling.read_text() == "other"
    assert observe().state == "received"


def test_earlier_pairing_is_receiver_status_only(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    db = prepare(tmp_path, monkeypatch)
    pair(db, installation_id=INSTALLATION_A, token=TOKEN_A, suffix="a")
    with running_receiver(db) as port:
        assert post_raw_batch(port, TOKEN_A, phone_batch()).status == 202
    assert observe().state == "existing_devices"
    assert issue().state == "existing_devices"
    with connect_database(db) as connection:
        assert (
            fetch_one_int(connection, "select count(*) from pairing_invitations") == 1
        )
        _ = connection.execute("update receiver_tokens set revoked_at=created_at")
    assert observe().state == "inactive"


def test_finish_rechecks_evidence_after_cleanup(
    paired: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    invitation = page()
    with running_receiver(paired) as port:
        assert post_raw_batch(port, TOKEN_A, phone_batch()).status == 202
    view = observe()
    assert view.state == "received"
    unlink = Path.unlink

    def revoke(path: Path, *, missing_ok: bool = False) -> None:
        unlink(path, missing_ok=missing_ok)
        if path == invitation:
            with connect_database(paired) as cx:
                _ = cx.execute("update receiver_tokens set revoked_at=created_at")

    monkeypatch.setattr(Path, "unlink", revoke)
    assert pairing(Finish(snapshot=view.snapshot, confirmed=True)).state == "inactive"
