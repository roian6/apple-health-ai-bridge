"""Synthetic ownership, consent and rollback checks for installed client entries."""

import json
from pathlib import Path
from unittest.mock import Mock

import pytest
from pydantic import TypeAdapter

from health_bridge import cli_installation, connect_probe
from health_bridge import connect_config as files
from health_bridge.cli_client_maintenance import inspect_clients
from health_bridge.cli_connections import ProfileRef, connection
from health_bridge.cli_installation import FileIdentity, Installation, config_directory
from health_bridge.cli_setup_lock import setup_transaction
from health_bridge.cli_ui_protocol import ClientInput
from health_bridge.connect_adapters import ADAPTERS
from health_bridge.connect_probe import Origin
from health_bridge.connect_profiles import descriptor, parse
from health_bridge.storage import initialize_database
from tests.cli import test_cli_installation_state as installations
from tests.cli.test_connect_transactions import apply


@pytest.fixture
def saved(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Installation:
    tmp_path.chmod(0o700)
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.delenv("XDG_CONFIG_HOME", raising=False)
    return installations.save(tmp_path)


@pytest.fixture
def smoke(monkeypatch: pytest.MonkeyPatch) -> Mock:
    mock = Mock(return_value=True)
    monkeypatch.setattr(connect_probe, "smoke", mock)
    return mock


def _connect(folder: Path, client: str = "cursor") -> Path:
    path = folder / ("custom profile" + ADAPTERS[client].suffixes[0])
    inputs = ClientInput(client=client, config=str(path), host="local")
    assert apply(inputs).state == "saved"
    return path


def _upgrade(folder: Path, patch: pytest.MonkeyPatch) -> FileIdentity:
    executable = folder / "new" / "health-bridge"
    executable.parent.mkdir(mode=0o700)
    executable.touch(mode=0o700)
    selected = FileIdentity.capture(executable)
    patch.setattr(connect_probe, "stable_entry", Mock(return_value=selected))
    return selected


def _receipt() -> Path:
    (path,) = config_directory().glob("connection-*.json")
    return path


@pytest.mark.parametrize(
    "client", [key for key, adapter in ADAPTERS.items() if adapter.format != "gui"]
)
def test_upgrade_undo_and_uninstall_every_file_adapter(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    saved: Installation,
    smoke: Mock,
    client: str,
) -> None:
    path = _connect(tmp_path, client)
    original = path.read_bytes()
    receipt = _receipt()
    assert receipt.stat().st_mode & 0o777 == 0o600
    smoke.reset_mock()
    before = path.stat()
    assert inspect_clients(saved, upgrade=True)[0].state == "unchanged"
    new = _upgrade(tmp_path, monkeypatch)
    (change,) = inspect_clients(saved, upgrade=True)
    assert change.state == "change"
    assert str(path) in change.label
    assert path.stat().st_mtime_ns == before.st_mtime_ns
    smoke.assert_not_called()
    with setup_transaction(Path(saved.db_identity.path)):
        undo = change.apply()
        adapter = ADAPTERS[client]
        origin = Origin(new, saved.db_identity)
        assert parse(adapter, path.read_bytes()).descriptor == descriptor(
            client, adapter, origin
        )
        smoke.assert_called_once_with(origin)
        assert (
            inspect_clients(saved.model_copy(update={"executable": new}), upgrade=True)[
                0
            ].state
            == "unchanged"
        )
        assert any(
            backup.read_bytes() == original
            for backup in receipt.parent.glob("profile-*.bak")
        )
        undo()
        assert path.read_bytes() == original
        (remove,) = inspect_clients(saved, upgrade=False)
        assert remove.state == "change"
        restore = remove.apply()
        assert not parse(adapter, path.read_bytes()).entry
        assert not receipt.exists()
        restore()
        assert path.read_bytes() == original
        assert inspect_clients(saved, upgrade=False)[0].state == "change"


def test_proof_failure_restores_entry_and_receipt(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, saved: Installation, smoke: Mock
) -> None:
    path = _connect(tmp_path)
    original = path.read_bytes()
    _ = _upgrade(tmp_path, monkeypatch)
    (change,) = inspect_clients(saved, upgrade=True)
    smoke.side_effect = OSError
    with pytest.raises(RuntimeError, match="Restored"):
        _ = change.apply()
    assert path.read_bytes() == original
    assert inspect_clients(saved, upgrade=True)[0].state == "change"
    assert inspect_clients(saved, upgrade=False)[0].state == "change"


def test_metadata_only_change_is_verified_without_profile_rewrite(
    tmp_path: Path, saved: Installation, smoke: Mock
) -> None:
    path = _connect(tmp_path)
    receipt = _receipt()
    # Verification can advance atime. Compare bytes and the exact file
    # identities, including nanosecond change and modification times.
    before = files.read(path, private=True), files.read(receipt, private=True)
    assert all(before)
    smoke.reset_mock()
    (plan,) = inspect_clients(
        saved.model_copy(update={"package_version": ""}), upgrade=True
    )
    assert plan.state == "change"
    rollback = plan.apply()
    smoke.assert_called_once()
    rollback()
    assert before == (files.read(path, private=True), files.read(receipt, private=True))


def test_concurrent_edits_preserved_before_and_after_publication(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, saved: Installation, smoke: Mock
) -> None:
    path = _connect(tmp_path)
    _ = _upgrade(tmp_path, monkeypatch)
    (change,) = inspect_clients(saved, upgrade=True)
    original = path.read_bytes()
    _ = path.write_bytes(original + b"\n")
    with pytest.raises(files.ChangedError):
        _ = change.apply()
    assert path.read_bytes() == original + b"\n"
    (change,) = inspect_clients(saved, upgrade=True)
    undo = change.apply()
    published = path.read_text()
    _ = path.write_text('{"foreign":true}')
    with pytest.raises(files.ChangedError):
        undo()
    assert path.read_text() == '{"foreign":true}'
    assert inspect_clients(saved, upgrade=True)[0].state == "conflict"
    # The entry was removed in place. Only tracking may be retired.
    assert inspect_clients(saved, upgrade=False)[0].state == "retire"
    assert path.read_text() == '{"foreign":true}'
    _ = path.write_text(published.replace("--db", "--other"))
    assert inspect_clients(saved, upgrade=True)[0].state == "conflict"
    assert inspect_clients(saved, upgrade=False)[0].state == "conflict"
    assert smoke.call_count == 2


def test_other_database_and_installation_are_out_of_scope(
    tmp_path: Path, saved: Installation, smoke: Mock
) -> None:
    db = tmp_path / "other.db"
    initialize_database(db)
    path = tmp_path / "other.json"
    assert (
        apply(
            ClientInput(client="amp", config=str(path), db=str(db), host="local")
        ).state
        == "saved"
    )
    smoke.assert_called_once()
    assert inspect_clients(saved, upgrade=False) == ()
    assert inspect_clients(saved, upgrade=True) == ()
    _ = _connect(tmp_path)
    elsewhere = saved.model_copy(update={"installation_id": "9" * 32})
    assert inspect_clients(elsewhere, upgrade=False) == ()


@pytest.mark.parametrize("custom", [True, False])
def test_legacy_only_when_verified_default(
    tmp_path: Path, saved: Installation, smoke: Mock, *, custom: bool
) -> None:
    inputs = ClientInput(
        client="claude-code",
        scope="user",
        host="local",
        config=str(tmp_path / "private.json") if custom else "",
    )
    path = Path(apply(inputs).path)
    receipt = _receipt()
    owner = TypeAdapter(dict[str, object]).validate_json(receipt.read_bytes())
    fields = {k: v for k, v in owner.items() if k not in {"client", "path", "owner"}}
    ref = ProfileRef.for_database(inputs.client, path, saved, saved.db_identity)
    fields.update(
        schema_version=1, scope=ref.scope(Origin(saved.executable, saved.db_identity))
    )
    _ = receipt.write_text(json.dumps(fields, sort_keys=True) + "\n")
    assert connection(inputs).state == "matching"
    (change,) = inspect_clients(saved, upgrade=False)
    if custom:
        assert change.state == "conflict"
        assert str(path) not in change.label
        with setup_transaction(Path(saved.db_identity.path)) as tx:
            tx.checkpoint(
                saved.model_copy(
                    update={"phase": "interrupted", "removal_pending": True}
                )
            )
        assert connection(inputs).state == "unavailable"
        assert apply(inputs.model_copy(update={"disconnect": True})).state == "removed"
    else:
        assert change.state == "change"
        _ = change.apply()
    assert not receipt.exists()
    smoke.assert_called_once()


@pytest.mark.parametrize(
    "issue", ["identity", "receipt", "hardlink", "mode", "unsafe", "profile"]
)
def test_drift_never_claimed(
    tmp_path: Path, saved: Installation, smoke: Mock, issue: str
) -> None:
    path = _connect(tmp_path)
    receipt = _receipt()
    if issue == "identity":
        other = tmp_path / "other"
        _ = other.write_bytes(path.read_bytes())
        other.chmod(0o600)
        _ = other.replace(path)
    elif issue == "receipt":
        _ = receipt.write_text("{}")
    elif issue == "hardlink":
        (tmp_path / "link").hardlink_to(receipt)
    elif issue == "mode":
        receipt.chmod(0o644)
    elif issue == "unsafe":
        _ = receipt.write_text(
            receipt.read_text().replace(str(path), "/unverified.json")
        )
    else:
        _ = path.write_text(path.read_text().replace("--db", "changed"))
    before = path.read_bytes(), receipt.read_bytes()
    for upgrade in [False, True]:
        (change,) = inspect_clients(saved, upgrade=upgrade)
        if issue == "identity" and not upgrade:
            assert change.state == "retire"
            continue
        assert change.state == "conflict"
        with pytest.raises(ValueError, match=r"^$"):
            _ = change.apply()
    assert before == (path.read_bytes(), receipt.read_bytes())
    smoke.assert_called_once()


def test_missing_old_entry_can_be_replaced(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, smoke: Mock
) -> None:
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.delenv("XDG_CONFIG_HOME", raising=False)
    with monkeypatch.context() as installed:
        old = _upgrade(tmp_path, installed)
        installed.setattr(
            cli_installation, "executable_identity", Mock(return_value=old)
        )
        installed.setattr(installations, "executable_identity", Mock(return_value=old))
        record = installations.save(tmp_path)
        path = _connect(tmp_path, "opencode")
    Path(old.path).unlink()
    assert old.path in path.read_text()
    (update,) = inspect_clients(record, upgrade=True)
    with setup_transaction(
        Path(record.db_identity.path), allow_upgrade=True, maintenance=True
    ):
        _ = update.apply()
    assert old.path not in path.read_text()
    assert connect_probe.stable_entry().path in path.read_text()
    assert smoke.call_count == 2


def test_failed_receipt_save_can_be_retried(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, saved: Installation, smoke: Mock
) -> None:
    path = _connect(tmp_path, "goose")
    original = path.read_bytes()
    receipt = _receipt()
    _ = _upgrade(tmp_path, monkeypatch)
    (update,) = inspect_clients(saved, upgrade=True)
    replace = files.replace
    failed = False

    def fail_once(
        path: Path, before: files.Snapshot | None, data: bytes
    ) -> files.Snapshot:
        nonlocal failed
        if path == receipt and not failed:
            failed = True
            raise OSError
        return replace(path, before, data)

    monkeypatch.setattr(files, "replace", fail_once)
    with pytest.raises(RuntimeError, match="Restored"):
        _ = update.apply()
    assert failed
    assert path.read_bytes() == original
    (retry,) = inspect_clients(saved, upgrade=True)
    assert retry.state == "change"
    _ = retry.apply()
    assert smoke.call_count == 3
