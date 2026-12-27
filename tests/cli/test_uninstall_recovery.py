import json
import subprocess
import sysconfig
from dataclasses import replace
from pathlib import Path
from unittest.mock import Mock

import pytest
from pydantic import TypeAdapter

from health_bridge import cli_lifecycle, cli_removal, connect_probe
from health_bridge.cli_installation import (
    Installation,
    config_directory,
    inspect_installation,
)
from health_bridge.cli_maintenance import maintain
from health_bridge.cli_service import Job
from health_bridge.cli_setup_lock import SetupTransaction, setup_transaction
from health_bridge.cli_setup_runtime import receiving
from health_bridge.cli_tailscale import ServeResult, ServeState, pending_proof
from health_bridge.cli_ui_protocol import ClientInput, PlanInput, PrepareInput
from health_bridge.storage import initialize_database
from health_bridge.storage.database import connect_database
from health_bridge.storage.sqlite_rows import fetch_one_int
from tests.cli import pairing_support
from tests.cli.pairing_support import manual
from tests.cli.service_support import owned
from tests.cli.test_connect_transactions import apply
from tests.storage.test_inspection_locks import tree


@pytest.fixture
def home(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    tmp_path.chmod(0o700)
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.delenv("XDG_CONFIG_HOME", raising=False)
    return tmp_path


def saved() -> Installation:
    record = inspect_installation().installation
    assert record
    return record


def test_fresh_foreign_are_never_adopted(home: Path) -> None:
    for action in ("uninstall", "update"):
        for confirmed in (False, True):
            assert maintain(action, apply=confirmed).state in (
                "nothing_to_remove",
                "unavailable",
            )
            assert not list(home.iterdir())
    initialize_database(inspect_installation().db)
    before = tree(home)
    assert maintain("uninstall", apply=True).state == "conflict"
    assert maintain("update", apply=True).state == "unavailable"
    assert tree(home) == before


def test_keep_records_keys_and_restore_only_after_consent(
    home: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    db = manual(home, monkeypatch)
    assert pairing_support.issue().state == "pending"
    page = pairing_support.page()
    pairing_support.redeem(db)
    record = saved()
    helper = home / "helper"
    _ = helper.write_text("helper unchanged")
    backup = config_directory() / "profile-test.bak"
    _ = backup.write_text("unchanged")
    before = tree(home)
    preview = maintain("uninstall")
    assert preview.state == "preview"
    assert tree(home) == before
    assert maintain("uninstall", apply=True, snapshot="a" * 64).state == "invalid"
    assert tree(home) == before
    db_before = db.read_bytes()
    result = maintain("uninstall", apply=True, snapshot=preview.snapshot)
    assert result.state == "removed"
    assert not page.exists()
    assert helper.read_text() == "helper unchanged"
    assert backup.read_text() == "unchanged"
    assert db.read_bytes() == db_before
    assert saved().primary_phone == record.primary_phone
    assert saved().db_identity == record.db_identity
    with connect_database(db) as cx:
        assert (
            fetch_one_int(
                cx, "select count(*) from receiver_tokens where revoked_at is null"
            )
            == 1
        )
    snapshot = tree(home)
    assert maintain("uninstall", apply=True).state == "nothing_to_remove"
    offer = maintain("restore")
    assert offer.state == "preview"
    assert tree(home) == snapshot
    assert maintain("restore", apply=True, snapshot=offer.snapshot).state == "restored"
    assert saved().phase == "interrupted"
    assert saved().db_identity == record.db_identity
    assert saved().primary_phone == record.primary_phone
    plan = receiving(PlanInput(route="resume"))
    assert plan.state == "resume"
    assert (
        receiving(
            PrepareInput(
                route="resume",
                snapshot=plan.snapshot,
                confirmed=True,
                background=False,
                serve_confirmed=False,
                grant_confirmed=False,
            )
        ).state
        == "manual"
    )


def test_pending_invitation_is_retired_without_deleting_the_store(
    home: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    db = manual(home, monkeypatch)
    assert pairing_support.issue().state == "pending"
    path = pairing_support.page()
    before = tree(home)
    preview = maintain("uninstall")
    assert "Revoke unused pairing invitations" in " ".join(preview.changes)
    assert tree(home) == before
    assert maintain("uninstall", apply=True).state == "removed"
    assert not path.exists()
    assert saved().pairing_page is None
    with connect_database(db) as cx:
        assert (
            fetch_one_int(
                cx,
                "select count(*) from pairing_invitations where revoked_at is not null",
            )
            == 1
        )


def test_modified_invitation_is_left_alone(
    home: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _ = manual(home, monkeypatch)
    assert pairing_support.issue().state == "pending"
    path = pairing_support.page()
    _ = path.write_bytes(b"changed")
    assert maintain("uninstall", apply=True).state == "conflict"
    assert path.read_bytes() == b"changed"


def test_uninstall_preview_names_entry_and_preserves_profile(
    home: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _ = manual(home, monkeypatch)
    monkeypatch.setattr(connect_probe, "smoke", Mock(return_value=True))
    profile = home / ".claude.json"
    unrelated = b'{"theme":"dark"}\n'
    _ = profile.write_bytes(unrelated)
    profile.chmod(0o600)
    inputs = ClientInput(client="claude-code", scope="user", host="local")
    assert apply(inputs).state == "saved"
    before = tree(home)
    preview = maintain("uninstall")
    assert preview.state == "preview"
    assert f"Remove entry · Claude Code · {profile}" in preview.changes
    assert tree(home) == before
    assert (
        maintain("uninstall", apply=True, snapshot=preview.snapshot).state == "removed"
    )
    assert profile.read_bytes() == unrelated


def test_changed_profile_is_preserved_and_retry_is_scoped(
    home: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _ = manual(home, monkeypatch)
    monkeypatch.setattr(connect_probe, "smoke", Mock(return_value=True))
    paths = [home / "one.json", home / "two.json"]
    for path in paths:
        assert (
            apply(ClientInput(client="cursor", config=str(path), host="local")).state
            == "saved"
        )
    owned_bytes = paths[0].read_bytes()
    _ = paths[0].write_bytes(owned_bytes.replace(b"--db", b"--changed"))
    result = maintain("uninstall", apply=True)
    assert result.state == "partial"
    assert str(paths[0]) in " ".join(result.outcomes)
    assert b"--changed" in paths[0].read_bytes()
    assert json.loads(paths[1].read_text()) == {}
    assert saved().removal_pending
    assert receiving(PlanInput(route="resume")).state == "conflict"
    _ = paths[0].write_bytes(owned_bytes)
    assert maintain("uninstall", apply=True).state == "removed"
    assert json.loads(paths[0].read_text()) == {}
    assert saved().phase == "retained"


def test_service_failure_and_retry(home: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    service = owned(home, monkeypatch)
    service.job = Job(loaded=True, scheduled=True, pid=44)
    with monkeypatch.context() as patch:
        patch.setattr(service, "run", Mock(side_effect=OSError))
        assert maintain("uninstall", apply=True).state == "partial"
    assert service.path.exists()
    assert not cli_lifecycle.control("start").ok
    assert not cli_lifecycle.control("restart").ok
    assert maintain("uninstall", apply=True).state == "removed"
    assert not service.path.exists()
    assert service.actions == ["disable", "stop"]
    assert saved().service_receipt is None


def test_changed_service_or_scheduled_missing_file_preserved(
    home: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    service = owned(home, monkeypatch)
    _ = service.path.write_bytes(b"foreign")
    assert maintain("uninstall", apply=True).state == "conflict"
    assert service.path.read_bytes() == b"foreign"
    service.path.unlink()
    service.job = replace(service.job, scheduled=True)
    assert maintain("uninstall", apply=True).state == "conflict"
    assert not service.actions


@pytest.mark.parametrize("borrowed", [False, True])
def test_listener_requires_exact_receipt(
    home: Path, monkeypatch: pytest.MonkeyPatch, *, borrowed: bool
) -> None:
    db = manual(home, monkeypatch)
    record = saved()
    assert record.receiving
    route = record.receiving.model_copy(
        update={
            "route": "tailscale",
            "create_serve": not borrowed,
            "upload": "https://synthetic.demo.ts.net:8443/v1/batches",
        }
    )
    receipt = "a" * 32
    with setup_transaction(db) as tx:
        tx.checkpoint(
            record.model_copy(
                update={
                    "receiving": route,
                    "route_receipt": None if borrowed else receipt,
                }
            )
        )
    current = ServeResult(
        ServeState.OWNED,
        "synthetic.demo.ts.net",
        "http://127.0.0.1:8765",
        "b" * 64,
        receipt,
    )
    discover = Mock(return_value=current)
    monkeypatch.setattr(cli_removal, "discover", discover)
    rollback = Mock(return_value=ServeResult(ServeState.REMOVED))
    monkeypatch.setattr(cli_removal, "rollback", rollback)
    preview = maintain("uninstall")
    assert preview.state == "preview"
    rollback.assert_not_called()
    if not borrowed:
        discover.return_value = ServeResult(ServeState.BORROWED)
        assert maintain("uninstall", apply=True).state == "conflict"
        rollback.assert_not_called()
        discover.return_value = replace(
            current, state=ServeState.PENDING, receipt_id=""
        )
        proof = Mock(return_value=(pending_proof("b" * 32, current), None))
        monkeypatch.setattr(cli_removal, "read_receipt", proof)
        assert maintain("uninstall", apply=True).state == "conflict"
        rollback.assert_not_called()
        proof.return_value = (pending_proof(receipt, current), None)
    assert maintain("uninstall", apply=True).state == "removed"
    if borrowed:
        rollback.assert_not_called()
        discover.assert_not_called()
    else:
        rollback.assert_called_once_with(8765, receipt, confirmed=True)


@pytest.mark.parametrize("action", ["update", "uninstall"])
def test_non_tty_and_closed_output(
    home: Path, monkeypatch: pytest.MonkeyPatch, action: str
) -> None:
    db = manual(home, monkeypatch)
    cli = Path(sysconfig.get_path("scripts")) / "health-bridge"
    env = {"HOME": str(home), "PATH": ""}
    before = tree(home)
    for redirect in ("1>&-", "0<&-", "2>&-"):
        result = subprocess.run(
            [
                "/bin/sh",
                "-c",
                f'exec "$@" {redirect}',
                "sh",
                str(cli),
                action,
                "--json",
            ],
            capture_output=True,
            env=env,
            timeout=10,
            check=False,
        )
        assert result.returncode == (1 if redirect == "1>&-" else 0)
        assert not result.stderr
        if result.stdout:
            view = TypeAdapter(dict[str, object]).validate_json(result.stdout)
            assert view["schema_version"] == 1
            assert view["state"] == (
                "preview" if action == "uninstall" else "up_to_date"
            )
    plain = subprocess.run(
        [str(cli), action], capture_output=True, env=env, timeout=10, check=True
    )
    assert (b"--apply" if action == "uninstall" else b"uv tool install") in plain.stdout
    assert tree(home) == before
    assert db.exists()


@pytest.mark.parametrize("route", [False, True])
def test_removal_retry_after_effect_before_checkpoint(
    home: Path, monkeypatch: pytest.MonkeyPatch, *, route: bool
) -> None:
    db = manual(home, monkeypatch)
    listener = ServeResult(
        ServeState.OWNED,
        "synthetic.demo.ts.net",
        "http://127.0.0.1:8765",
        "b" * 64,
        "a" * 32,
    )
    discover = Mock(return_value=listener)
    rollback = Mock(return_value=ServeResult(ServeState.REMOVED))
    monkeypatch.setattr(cli_removal, "discover", discover)
    monkeypatch.setattr(cli_removal, "rollback", rollback)
    if route:
        record = saved()
        assert record.receiving
        settings = record.receiving.model_copy(
            update={
                "route": "tailscale",
                "create_serve": True,
                "upload": "https://synthetic.demo.ts.net:8443/v1/batches",
            }
        )
        with setup_transaction(db) as tx:
            tx.checkpoint(
                record.model_copy(
                    update={"receiving": settings, "route_receipt": listener.receipt_id}
                )
            )
    else:
        assert pairing_support.issue().state == "pending"
    checkpoint = SetupTransaction.checkpoint

    def fail_after_intent(tx: SetupTransaction, record: Installation) -> None:
        if tx.saved and tx.saved.removal_pending:
            raise OSError
        checkpoint(tx, record)

    with monkeypatch.context() as patch:
        patch.setattr(SetupTransaction, "checkpoint", fail_after_intent)
        assert maintain("uninstall", apply=True).state == "partial"
    assert saved().removal_pending
    discover.return_value = replace(listener, state=ServeState.REQUIRED, receipt_id="")
    assert maintain("uninstall", apply=True).state == "removed"
    assert rollback.call_count == int(route)
    assert saved().pairing_page is None
    assert saved().route_receipt is None
    assert maintain("restore").state == "preview"
