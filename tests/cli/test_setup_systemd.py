import os
import sys
from pathlib import Path

import pytest

from health_bridge import cli_setup_systemd as linux
from health_bridge.cli_service import account, arguments
from health_bridge.cli_setup_network import CommandOutput
from tests.cli.service_support import fixture


@pytest.fixture
def system(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> linux.Systemd:
    service = linux.Systemd(fixture(tmp_path, monkeypatch))
    monkeypatch.setattr(linux, "account", lambda: "synthetic")
    return service


def test_quoted_private_unit_and_wrong_home(system: linux.Systemd) -> None:
    content = system.content().decode()
    assert "ExecStart=:" in content
    assert '"receiver" "start"' in content
    assert 'Environment="HOME=' in content
    assert "StandardError=null" in content
    assert "default.target" in content
    assert system.path.is_relative_to(Path.home() / ".config/systemd/user")
    with pytest.raises(ValueError, match=r"^$"):
        _ = account()


@pytest.mark.parametrize("linger", ["yes", "no", "", "unknown"])
def test_linger_only_observed(
    system: linux.Systemd, monkeypatch: pytest.MonkeyPatch, linger: str
) -> None:
    calls: list[list[str]] = []

    def run(argv: list[str], *, user_bus: bool = False) -> CommandOutput:
        calls.append(argv)
        return CommandOutput(0, b"Version=255" if user_bus else linger.encode(), b"")

    monkeypatch.setattr(linux, "local_command", run)
    available, command = linux.advice()
    assert available
    assert command == ("" if linger != "no" else 'sudo loginctl enable-linger "$USER"')
    assert calls == [
        ["/usr/bin/systemctl", "--user", "show", "--property=Version"],
        ["/usr/bin/loginctl", "show-user", "synthetic", "-p", "Linger", "--value"],
    ]
    assert not system.path.exists()


def properties(service: linux.Systemd) -> dict[str, str]:
    args = " ".join(arguments(service.record))
    return {
        "Id": service.path.name,
        "LoadState": "loaded",
        "ActiveState": "inactive",
        "SubState": "dead",
        "User": "",
        "Job": "",
        "MainPID": "0",
        "DropInPaths": "",
        "NeedDaemonReload": "no",
        "FragmentPath": str(service.path),
        "UnitFileState": "disabled",
        "ExecStart": "{ path="
        + sys.executable
        + " ; argv[]="
        + args
        + " ; ignore_errors=no ; }",
        "Environment": "HOME=" + str(Path.home()),
    }


def mock_manager(patch: pytest.MonkeyPatch, fields: dict[str, str]) -> None:
    def run(argv: list[str], *, user_bus: bool = False) -> CommandOutput:
        assert user_bus
        assert argv[:3] == ["/usr/bin/systemctl", "--user", "show"]
        return CommandOutput(
            0, "\n".join(f"{k}={v}" for k, v in fields.items()).encode(), b""
        )

    patch.setattr(linux, "local_command", run)


@pytest.mark.parametrize(
    ("field", "changed"),
    [
        ("User", "other"),
        ("FragmentPath", "/etc/foreign"),
        ("DropInPaths", "foreign.conf"),
        ("ExecStart", "/bin/false"),
        ("NeedDaemonReload", "yes"),
        ("Environment", "HOME=/other"),
        ("Id", "other.service"),
        ("UnitFileState", "masked"),
        ("MainPID", "99999999"),
    ],
)
def test_unknown_unit_never_controlled(
    system: linux.Systemd, monkeypatch: pytest.MonkeyPatch, field: str, changed: str
) -> None:
    fields = properties(system)
    fields[field] = changed
    if field == "MainPID":
        fields.update(ActiveState="active", SubState="running")
    mock_manager(monkeypatch, fields)
    with pytest.raises((ValueError, OSError)):
        _ = system.inspect()


def test_scheduled_loaded_pending_and_wrong_process(
    system: linux.Systemd, monkeypatch: pytest.MonkeyPatch
) -> None:
    fields = properties(system)
    mock_manager(monkeypatch, fields)
    assert system.inspect().loaded
    assert not system.inspect().scheduled
    for folder in reversed(list(system.link.parents)):
        if folder.is_relative_to(Path.home()) and not folder.exists():
            folder.mkdir(mode=0o700)
    system.link.symlink_to(system.path)
    fields["UnitFileState"] = "enabled"
    assert system.inspect().scheduled
    fields["Job"] = "pending"
    assert system.inspect().pending
    fields.update(
        Job="", MainPID=str(os.getpid()), ActiveState="active", SubState="running"
    )
    with pytest.raises((ValueError, OSError)):
        _ = system.inspect()
