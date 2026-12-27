"""Exercise an in-place console replacement without modifying the test runner."""

import base64
import hashlib
import os
import sys
import sysconfig
from pathlib import Path
from unittest.mock import Mock

import pytest

from health_bridge import (
    __version__,
    cli,
    cli_lifecycle,
    cli_setup_runtime,
    connect_probe,
)
from health_bridge.cli_connections import connection
from health_bridge.cli_devices import manage_devices
from health_bridge.cli_doctor import diagnose
from health_bridge.cli_events import events
from health_bridge.cli_installation import (
    RECORD,
    State,
    config_directory,
    inspect_installation,
)
from health_bridge.cli_maintenance import maintain
from health_bridge.cli_service import arguments
from health_bridge.cli_ui_protocol import ClientInput, DeviceList, PlanInput
from health_bridge.storage import initialize_database
from tests.cli.pairing_support import manual
from tests.cli.service_support import owned
from tests.cli.test_connect_transactions import apply, confirm
from tests.cli.test_uninstall_recovery import saved as current_record
from tests.receiver.test_receiver_source_binding import INSTALLATION_A, TOKEN_A, pair


@pytest.fixture
def entry(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    """A private scripts directory with its own interpreter and installed RECORD."""
    tmp_path.chmod(0o700)
    scripts = tmp_path / "bin"
    scripts.mkdir(mode=0o700)
    python = scripts / "python"
    python.symlink_to(sys.executable)
    target = scripts / "health-bridge"
    data = f"#!{python}\nfrom health_bridge.cli import run\nrun()\n".encode()
    _ = target.write_bytes(data)
    target.chmod(0o755)
    library = tmp_path / "lib"
    metadata = library / f"apple_health_ai_bridge-{__version__}.dist-info"
    metadata.mkdir(mode=0o700, parents=True)
    _ = (metadata / "METADATA").write_text(
        f"Name: apple-health-ai-bridge\nVersion: {__version__}\n"
    )
    _ = (metadata / "entry_points.txt").write_text(
        "[console_scripts]\nhealth-bridge = health_bridge.cli:run\n"
    )
    digest = (
        base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=").decode()
    )
    _ = (metadata / "RECORD").write_text(
        f"../bin/health-bridge,sha256={digest},{len(data)}\n"
    )
    monkeypatch.setattr(sys, "executable", str(python))
    paths = {"scripts": str(scripts), "purelib": str(library)}
    monkeypatch.setattr(sysconfig, "get_path", paths.__getitem__)
    return target


def replace_entry(entry: Path) -> Path:
    original = entry.rename(entry.with_suffix(".previous"))
    _ = entry.write_bytes(original.read_bytes())
    entry.chmod(0o755)
    assert entry.stat().st_ino != original.stat().st_ino
    return original


def test_reinstalled_console_preserves_receiving(
    tmp_path: Path, entry: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    job = owned(tmp_path, monkeypatch)
    saved = inspect_installation()
    assert saved.installation
    pair(saved.db, installation_id=INSTALLATION_A, token=TOKEN_A, suffix="a")
    before = saved.db.stat()
    receipt = config_directory() / RECORD
    previous = receipt.read_bytes()
    service = job.path.stat()
    _ = replace_entry(entry)
    assert inspect_installation() == saved
    assert diagnose().paired_devices == 1
    assert manage_devices(DeviceList()).devices[0].active
    assert list(events(5, follow=False))
    monkeypatch.setattr(
        cli_setup_runtime, "_support", Mock(return_value=(True, "", ""))
    )
    assert cli_setup_runtime.receiving(PlanInput(route="resume")).state == "resume"
    assert receipt.read_bytes() == previous

    run = Mock()
    monkeypatch.setattr(cli, "run", run)
    monkeypatch.setattr(sys, "argv", ["cli.py", *arguments(saved.installation)[5:]])
    cli.run_job()
    run.assert_called_once_with()
    assert sys.argv[:3] == [str(entry), "receiver", "start"]
    assert cli_lifecycle.control("start").ok
    assert cli_lifecycle.control("restart").ok
    assert cli_lifecycle.control("stop").ok
    assert cli_lifecycle.control("start").ok
    assert job.actions == [
        "enable",
        "start",
        "stop",
        "start",
        "disable",
        "stop",
        "enable",
        "start",
    ]
    assert os.path.samestat(service, job.path.stat())
    assert os.path.samestat(before, saved.db.stat())
    assert inspect_installation() == saved
    assert manage_devices(DeviceList()).devices[0].active


@pytest.mark.parametrize(
    "change",
    [
        "script",
        "link",
        "hardlink",
        "unsafe",
        "parent",
        "entry_point",
        "version",
        "database",
        "config",
    ],
)
def test_reinstall_refuses_substitution(
    tmp_path: Path, entry: Path, change: str, monkeypatch: pytest.MonkeyPatch
) -> None:
    job = owned(tmp_path, monkeypatch)
    saved = inspect_installation()
    assert saved.installation
    monkeypatch.setattr(sys, "argv", ["cli.py", *arguments(saved.installation)[5:]])
    old = replace_entry(entry)
    metadata = next((tmp_path / "lib").glob("*.dist-info"))
    match change:
        case "script":
            _ = entry.write_bytes(entry.read_bytes() + b"# unrelated\n")
        case "link":
            entry.unlink()
            entry.symlink_to(old)
        case "hardlink":
            (tmp_path / "alias").hardlink_to(entry)
        case "unsafe":
            entry.chmod(0o777)
        case "parent":
            directory = entry.parent.rename(tmp_path / "other")
            entry.parent.symlink_to(directory)
        case "entry_point":
            _ = (metadata / "entry_points.txt").write_text(
                "[console_scripts]\nhealth-bridge = other:run\n"
            )
        case "version":
            _ = (metadata / "METADATA").write_text(
                "Name: apple-health-ai-bridge\nVersion: 0\n"
            )
        case "database":
            _ = saved.db.rename(tmp_path / "old")
            saved.db.touch(mode=0o600)
        case _:
            directory = config_directory()
            renamed = directory.rename(tmp_path / "old")
            directory.symlink_to(renamed)
    assert inspect_installation().state == State.AMBIGUOUS
    assert not cli_lifecycle.control("start").ok
    assert not job.actions
    assert manage_devices(DeviceList()).state == "unavailable"
    with pytest.raises(SystemExit) as result:
        cli.run_job()
    assert result.value.code == 1


def test_competing_installation_does_not_inherit_ownership(
    tmp_path: Path, entry: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    job = owned(tmp_path, monkeypatch)
    snapshot = inspect_installation()
    record = snapshot.installation
    assert record
    assert record.executable.path == str(entry)
    previous = record.executable.model_copy(
        update={"path": str(tmp_path / "other" / "health-bridge")}
    )
    _ = (config_directory() / RECORD).write_text(
        record.model_copy(update={"executable": previous}).model_dump_json()
    )
    assert inspect_installation().state == State.AMBIGUOUS
    assert not cli_lifecycle.control("start").ok
    assert not job.actions


def test_wrong_owner_refused(
    tmp_path: Path, entry: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    job = owned(tmp_path, monkeypatch)
    _ = replace_entry(entry)
    original = os.fstat

    def wrong_owner(fd: int) -> os.stat_result:
        info = original(fd)
        if os.path.samestat(info, entry.stat()):
            fields = list(info)
            fields[4] = os.getuid() + 1
            return os.stat_result(fields)
        return info

    monkeypatch.setattr(os, "fstat", wrong_owner)
    assert inspect_installation().state == State.AMBIGUOUS
    assert not cli_lifecycle.control("restart").ok
    assert not job.actions


@pytest.mark.parametrize("guided", [True, False])
def test_reinstall_preserves_connection_but_requires_fresh_consent(
    tmp_path: Path, entry: Path, monkeypatch: pytest.MonkeyPatch, *, guided: bool
) -> None:
    profile = tmp_path / "client.json"
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.delenv("XDG_CONFIG_HOME", raising=False)
    monkeypatch.setattr(connect_probe, "smoke", Mock(return_value=True))
    db = tmp_path / "receiver.sqlite"
    if guided:
        _ = owned(tmp_path, monkeypatch)
    else:
        initialize_database(db)
    selected = ClientInput(
        client="claude-code",
        config=str(profile),
        host="local",
        db="" if guided else str(db),
    )
    remove = selected.model_copy(update={"disconnect": True})
    for _ in range(2):
        assert apply(selected).state == "saved"
        before = profile.stat()
        old_consent = confirm(remove)
        _ = replace_entry(entry)
        assert connection(old_consent).state == "conflict"
        assert connection(selected).state == "matching"
        assert profile.stat().st_mtime_ns == before.st_mtime_ns
        assert os.path.samestat(profile.stat(), before)
        assert apply(remove).state == "removed"
        assert "health-bridge" not in profile.read_text()


@pytest.mark.parametrize("reconcile", [True, False])
def test_reinstall_allows_explicit_maintenance(
    tmp_path: Path, entry: Path, monkeypatch: pytest.MonkeyPatch, *, reconcile: bool
) -> None:
    db = manual(tmp_path, monkeypatch)
    pair(db, installation_id=INSTALLATION_A, token=TOKEN_A, suffix="a")
    selected = ClientInput(client="claude-code", scope="user", host="local")
    probe = Mock(return_value=True)
    monkeypatch.setattr(connect_probe, "smoke", probe)
    path = Path(apply(selected).path)
    before = path.stat()
    probe.reset_mock()
    prior = current_record()
    contents = db.read_bytes()
    _ = replace_entry(entry)
    assert current_record() == prior
    if reconcile:
        assert maintain("update").state == "preview"
        assert current_record() == prior
        assert maintain("update", apply=True).state == "updated"
        assert current_record().executable.inode == entry.stat().st_ino
        probe.assert_called_once()
        assert maintain("update", apply=True).state == "up_to_date"
    assert connection(selected).state == "matching"
    assert os.path.samestat(before, path.stat())
    assert before.st_mtime_ns == path.stat().st_mtime_ns
    assert maintain("uninstall", apply=True).state == "removed"
    assert "health-bridge" not in path.read_text()
    assert current_record().retained
    assert db.read_bytes() == contents
