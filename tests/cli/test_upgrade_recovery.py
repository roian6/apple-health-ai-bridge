from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock

import pytest

from health_bridge import __version__, cli_helper_setup, cli_upgrade, connect_probe
from health_bridge.cli_installation import (
    RECORD,
    FileIdentity,
    State,
    config_directory,
    inspect_installation,
)
from health_bridge.cli_maintenance import maintain
from health_bridge.cli_setup_lock import SetupTransaction, setup_transaction
from health_bridge.cli_ui_protocol import ClientInput
from health_bridge.mailbox import helper_lifecycle
from health_bridge.storage import database
from health_bridge.storage._database_locks import database_lifecycle_lock
from health_bridge.storage._query_database import connect_query_database
from health_bridge.storage.sqlite_rows import fetch_one_int
from tests.cli.pairing_support import manual
from tests.cli.test_connect_transactions import apply
from tests.cli.test_uninstall_recovery import saved
from tests.storage.test_inspection_locks import tree


@pytest.fixture
def home(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    tmp_path.chmod(0o700)
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.delenv("XDG_CONFIG_HOME", raising=False)
    monkeypatch.delenv("CODEX_HOME", raising=False)
    return tmp_path


@pytest.mark.parametrize("release", [14, 17])
def test_migration_precedes_reconciliation(
    home: Path, monkeypatch: pytest.MonkeyPatch, release: int
) -> None:
    with monkeypatch.context() as patch:
        patch.setattr(database, "MIGRATION_IDS", database.MIGRATION_IDS[:release])
        db = manual(home, patch)
    prior = tree(home)
    original = db.read_bytes()
    plan = maintain("update")
    assert plan.state == "preview"
    assert tree(home) == prior
    with database_lifecycle_lock(db, exclusive=False, create=False):
        assert maintain("update", apply=True).state == "unavailable"
    assert db.read_bytes() == original
    assert not list(config_directory().glob("before-update-*.sqlite"))
    result = maintain("update", apply=True)
    assert result.state == "updated"
    (backup,) = config_directory().glob("before-update-*.sqlite")
    assert backup.stat().st_mode & 0o777 == 0o600
    assert backup.read_bytes() == original
    with connect_query_database(db, existing_only=True) as cx:
        assert fetch_one_int(cx, "select count(*) from schema_migrations") == len(
            database.MIGRATION_IDS
        )
    after = tree(home)
    assert maintain("update", apply=True).state == "up_to_date"
    assert tree(home) == after


def test_failed_schema_step_does_not_commit(
    home: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    with monkeypatch.context() as patch:
        patch.setattr(database, "MIGRATION_IDS", database.MIGRATION_IDS[:-1])
        db = manual(home, patch)
    original = db.read_bytes()
    monkeypatch.setattr(
        cli_upgrade, "apply_upgrade_steps", Mock(side_effect=ValueError)
    )
    assert maintain("update", apply=True).state == "partial"
    assert db.read_bytes() == original
    (backup,) = config_directory().glob("before-update-*.sqlite")
    assert backup.read_bytes() == original


@pytest.mark.parametrize(
    "newer",
    [
        "pragma user_version=999",
        "insert into schema_migrations(migration_id) values ('999_future')",
    ],
)
def test_newer_database_is_untouched(
    home: Path, monkeypatch: pytest.MonkeyPatch, newer: str
) -> None:
    db = manual(home, monkeypatch)
    with database.connect_database(db) as cx:
        _ = cx.execute(newer)
    before = tree(home)
    for confirmed in (False, True):
        result = maintain("update", apply=confirmed)
        assert result.state == "incompatible"
        assert "older receiver" in result.message
    assert tree(home) == before


def test_metadata_and_profile_recovery(
    home: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    db = manual(home, monkeypatch)
    smoke = Mock(return_value=True)
    monkeypatch.setattr(connect_probe, "smoke", smoke)
    request = ClientInput(client="codex", scope="user", host="local")
    assert apply(request).state == "saved"
    path = home / ".codex/config.toml"
    record = saved()
    with setup_transaction(db) as tx:
        tx.checkpoint(record.model_copy(update={"package_version": "0.9"}))
    smoke.reset_mock()
    before = tree(home)
    plan = maintain("update")
    assert plan.state == "preview"
    assert str(path) in " ".join(plan.changes)
    assert tree(home) == before
    smoke.assert_not_called()
    old = path.read_bytes()
    with monkeypatch.context() as patch:
        patch.setattr(SetupTransaction, "checkpoint", Mock(side_effect=OSError))
        result = maintain("update", apply=True)
    assert result.state == "partial"
    assert "Restored" in " ".join(result.outcomes)
    assert path.read_bytes() == old
    smoke.assert_called_once()
    assert saved().package_version == "0.9"
    assert maintain("update", apply=True).state == "updated"
    assert saved().package_version == __version__
    assert smoke.call_count == 2
    after = tree(home)
    assert maintain("update", apply=True).state == "up_to_date"
    assert tree(home) == after


def test_foreign_change_after_plan_blocks_upgrade(
    home: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    db = manual(home, monkeypatch)
    monkeypatch.setattr(connect_probe, "smoke", Mock(return_value=False))
    request = ClientInput(client="claude-code", scope="user", host="local")
    assert apply(request).state == "saved"
    record = saved()
    with setup_transaction(db) as tx:
        tx.checkpoint(record.model_copy(update={"package_version": "0.8"}))
    preview = maintain("update")
    path = home / ".claude.json"
    _ = path.write_bytes(path.read_bytes().replace(b"--db", b"--different"))
    before = tree(home)
    result = maintain("update", apply=True, snapshot=preview.snapshot)
    assert result.state == "unavailable"
    assert str(path) in " ".join(result.kept)
    assert tree(home) == before


def test_pre_metadata_installation_upgrade_preserves_old_identity(
    home: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _ = manual(home, monkeypatch)
    record = saved()
    manifest = config_directory() / RECORD
    _ = manifest.write_text(record.model_dump_json(exclude={"package_version"}))
    assert saved().package_version == ""
    assert maintain("update").state == "preview"
    assert maintain("update", apply=True).state == "updated"
    assert saved() == record


def test_mac_helper_version_check_is_read_only(
    home: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    db = manual(home, monkeypatch)
    previous = saved()
    with setup_transaction(db) as tx:
        tx.checkpoint(
            previous.model_copy(
                update={"transport": "icloud-mailbox", "receiving": None}
            )
        )
    monkeypatch.setattr(cli_helper_setup, "supported", lambda: True)
    helper = helper_lifecycle
    check = Mock()
    monkeypatch.setattr(helper, "installed_manifest", check)
    install = Mock()
    monkeypatch.setattr(helper, "install_helper", install)
    before = tree(home)
    assert maintain("update", apply=True).state == "incompatible"
    assert tree(home) == before
    install.assert_not_called()
    assert inspect_installation().installation


@pytest.mark.parametrize("restore", [False, True])
def test_retained_reinstall_requires_verified_consent(
    home: Path, monkeypatch: pytest.MonkeyPatch, restore: bool
) -> None:
    db = manual(home, monkeypatch)
    assert maintain("uninstall", apply=True).state == "removed"
    record = saved()
    previous = FileIdentity(
        path=str(home / "gone/bin/health-bridge"), device=1, inode=2
    )
    old = record.model_copy(update={"executable": previous, "package_version": "0.9"})
    manifest = config_directory() / RECORD
    _ = manifest.write_text(old.model_dump_json())
    before = tree(home)
    data = db.read_bytes()
    assert inspect_installation().state == State.RETAINED
    assert maintain("uninstall", apply=True).state == "nothing_to_remove"
    assert maintain("update").state == maintain("restore").state == "preview"
    for platform in ("darwin", "linux"):
        with monkeypatch.context() as patch:
            patch.setattr(cli_upgrade, "sys", SimpleNamespace(platform=platform))
            preview = maintain("update")
            assert (
                preview.message == f"Apply this update to Health Bridge {__version__}?"
            )
            assert ("Mac helper" in " ".join(preview.kept)) == (platform == "darwin")
    action = "restore" if restore else "update"
    plan = maintain(action)
    assert maintain(action, apply=True, snapshot="0" * 64).state == "invalid"
    assert tree(home) == before
    result = maintain(action, apply=True, snapshot=plan.snapshot)
    reconciled = saved()
    if restore:
        assert result.state == "restored"
        assert reconciled.phase == "interrupted"
        assert reconciled.executable == record.executable
    else:
        assert result.state == "updated"
        assert reconciled == record
        assert maintain("update", apply=True).state == "up_to_date"
        assert maintain("uninstall").state == "nothing_to_remove"
    assert reconciled.package_version == __version__
    assert reconciled.db_identity == record.db_identity
    assert reconciled.installation_id == record.installation_id
    assert db.read_bytes() == data


def test_retained_reinstall_refuses_newer_store(
    home: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    db = manual(home, monkeypatch)
    assert maintain("uninstall", apply=True).state == "removed"
    with database.connect_database(db) as cx:
        _ = cx.execute("pragma user_version=999")
    before = tree(home)
    assert maintain("restore", apply=True).state == "conflict"
    assert maintain("update", apply=True).state == "incompatible"
    assert tree(home) == before
