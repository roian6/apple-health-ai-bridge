import os
import plistlib
from pathlib import Path
from typing import cast
from unittest.mock import Mock

import pytest

from health_bridge import cli_lifecycle, cli_setup_runtime
from health_bridge import cli_setup_launchd as mac
from health_bridge.cli_installation import inspect_installation
from health_bridge.cli_service import arguments
from health_bridge.cli_ui_protocol import PlanInput, PrepareInput
from health_bridge.launchd.adapters import LaunchctlAdapter, LaunchctlResult
from health_bridge.launchd.models import LAUNCH_AGENT_LABEL, LaunchdServiceError
from tests.cli.service_support import URL, fixture, local


@pytest.fixture
def agent(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> mac.LaunchAgent:
    result = mac.LaunchAgent(fixture(tmp_path, monkeypatch))
    monkeypatch.setattr(mac, "gui_available", lambda: True)
    monkeypatch.setattr(
        LaunchctlAdapter,
        "disabled",
        Mock(return_value=LaunchctlResult(0, "disabled services = {}", "")),
    )
    return result


def test_direct_plist_has_no_mailbox_identity(agent: mac.LaunchAgent) -> None:
    content = cast("dict[str,object]", plistlib.loads(agent.content()))
    assert content["Label"] == agent.label != LAUNCH_AGENT_LABEL
    assert content["ProgramArguments"] == arguments(agent.record)
    assert content["EnvironmentVariables"] == {"HOME": str(Path.home())}
    assert content["StandardErrorPath"] == os.devnull
    assert agent.path.parent == Path.home() / "Library/LaunchAgents"
    with pytest.raises(LaunchdServiceError):
        _ = LaunchctlAdapter(
            launchctl=Path("/bin/launchctl"),
            uid=os.getuid(),
            timeout_seconds=5,
            label="../other",
        )


def test_no_gui(agent: mac.LaunchAgent, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(mac, "gui_available", lambda: False)
    with pytest.raises(ValueError, match=r"^$"):
        _ = agent.inspect()


def test_scheduled_unloaded(
    agent: mac.LaunchAgent, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(
        LaunchctlAdapter,
        "inspect",
        Mock(return_value=LaunchctlResult(113, "", "Could not find service")),
    )
    assert not agent.inspect().loaded
    monkeypatch.setattr(
        LaunchctlAdapter,
        "disabled",
        Mock(
            return_value=LaunchctlResult(
                0, f'disabled services = {{\n"{agent.label}" => enabled\n}}', ""
            )
        ),
    )
    assert agent.inspect().scheduled
    assert not agent.inspect().loaded


@pytest.mark.parametrize("drift", ["none", "argv", "home", "domain", "path", "label"])
def test_exact_gui_job(
    agent: mac.LaunchAgent, monkeypatch: pytest.MonkeyPatch, drift: str
) -> None:
    args = arguments(agent.record)
    text = (
        (
            f"gui/{os.getuid()}/{agent.label} = {{\n\tpath = {agent.path}\n"
            f"\tprogram = {args[0]}\n\targuments = {{\n\t\t"
        )
        + "\n\t\t".join(args)
        + "\n\t}\n"
        + f"\t\tHOME => {Path.home()}\n\tstate = waiting\n}}"
    )
    if drift != "none":
        text = text.replace(
            {
                "argv": "--db",
                "domain": "gui/",
                "home": "HOME",
                "path": "path =",
                "label": agent.label,
            }[drift],
            "bad",
        )
    monkeypatch.setattr(
        LaunchctlAdapter, "inspect", Mock(return_value=LaunchctlResult(0, text, ""))
    )
    if drift == "none":
        assert agent.inspect().loaded
        assert not agent.inspect().pid
    else:
        with pytest.raises(ValueError, match=r"^$"):
            _ = agent.inspect()


def test_failed_initial_bootstrap_keeps_login_disabled(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    local(tmp_path, monkeypatch)
    actions: list[str] = []
    monkeypatch.setattr(
        cli_setup_runtime, "_support", Mock(return_value=(True, "", ""))
    )
    monkeypatch.setattr(cli_lifecycle, "manager", mac.LaunchAgent)
    monkeypatch.setattr(mac, "gui_available", lambda: True)
    monkeypatch.setattr(
        LaunchctlAdapter,
        "inspect",
        Mock(return_value=LaunchctlResult(113, "", "Could not find service")),
    )

    def schedule(_adapter: LaunchctlAdapter, *, enabled: bool) -> LaunchctlResult:
        actions.append("enabled" if enabled else "disabled")
        return LaunchctlResult(0, "", "")

    def disabled(_adapter: LaunchctlAdapter) -> LaunchctlResult:
        record = inspect_installation().installation
        assert record
        label = mac.LaunchAgent(record).label
        line = f'"{label}" => {actions[-1]}' if actions else ""
        return LaunchctlResult(0, "disabled services = {\n" + line + "\n}", "")

    monkeypatch.setattr(LaunchctlAdapter, "disabled", disabled)
    monkeypatch.setattr(LaunchctlAdapter, "schedule", schedule)
    bootstrap = Mock(return_value=LaunchctlResult(5, "", "error"))
    monkeypatch.setattr(LaunchctlAdapter, "bootstrap", bootstrap)
    plan = cli_setup_runtime.receiving(PlanInput(route="https", value=URL))
    result = cli_setup_runtime.receiving(
        PrepareInput(
            route="https",
            value=URL,
            snapshot=plan.snapshot,
            background=True,
            confirmed=True,
            serve_confirmed=False,
            grant_confirmed=False,
        )
    )
    assert result.state == "paused"
    bootstrap.assert_called_once()
    assert actions == ["enabled", "disabled"]
    saved = inspect_installation().installation
    assert saved
    assert saved.receiving
    assert saved.receiving.stopped
    service = mac.LaunchAgent(saved)
    assert not service.inspect().scheduled
    assert (
        cast("dict[str,object]", plistlib.loads(service.path.read_bytes()))["Disabled"]
        is True
    )
