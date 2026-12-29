import os
import plistlib
import sys
from pathlib import Path
from typing import cast
from unittest.mock import Mock

import pytest

from health_bridge import cli_lifecycle, cli_setup_runtime
from health_bridge import cli_setup_launchd as mac
from health_bridge.cli_installation import inspect_installation
from health_bridge.cli_service import Job, arguments
from health_bridge.cli_setup_network import CommandOutput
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


@pytest.mark.parametrize("position", [0, 49, None])
def test_gui_schedule_table(
    agent: mac.LaunchAgent, monkeypatch: pytest.MonkeyPatch, position: int | None
) -> None:
    # Preserve print-disabled formatting and distribution with synthetic labels.
    rows = {
        agent.label if n == position else f"example.job.{n}": n < 26 for n in range(50)
    }
    table = (
        "disabled services = {\n"
        + "".join(
            f'\t"{label}" => {"enabled" if enabled else "disabled"}\n'
            for label, enabled in rows.items()
        )
        + "}\n"
    )
    monkeypatch.setattr(
        LaunchctlAdapter, "disabled", Mock(return_value=LaunchctlResult(0, table, ""))
    )
    monkeypatch.setattr(
        LaunchctlAdapter,
        "inspect",
        Mock(return_value=LaunchctlResult(113, "", "Could not find service")),
    )
    assert agent.inspect() == Job(loaded=False, scheduled=position == 0)


@pytest.mark.parametrize(
    ("change", "expected"),
    [
        (None, True),
        (("state = running", "state = waiting"), False),
        (("pid = 123", "pid = 124"), False),
        (("health-bridge", "other"), False),
        (("--db", "--service-config"), False),
        (("--db\n\t\t", "--db="), True),
        (("--mailbox-root\n\t\t", "--mailbox-root="), True),
        (("\n\t\t/private/", "=/private/"), True),
        (("--db", "--db=/other\n\t\t--db"), False),
        (("--mailbox-root", "--mailbox-root=/other\n\t\t--mailbox-root"), False),
        (("--db", "--service-config=/config\n\t\t--db"), False),
        (("--db", "--service-config\n\t\t/config\n\t\t--db"), False),
        (("--mailbox-root\n\t\t/private/cloud", "--mailbox-root=relative"), False),
        (("--db\n\t\t/private/example database", "--db="), False),
        (("--mailbox-root", "--other"), False),
        (("receiver", "unrelated"), False),
    ],
)
def test_external_mailbox_inspection(
    monkeypatch: pytest.MonkeyPatch,
    change: tuple[str, str] | None,
    expected: bool,
) -> None:
    domain = f"gui/{os.getuid()}"
    label = "example.mailbox.custom"
    target = f"{domain}/{label}"
    listing = (
        f"{domain} = {{\n\tservices = {{\n"
        "\t\t    -      0 \texample.mailbox.stopped\n"
        "\t\t  101      0 \texample.other\n"
        f"\t\t  123      0 \t{label}\n\t}}\n}}\n"
    )
    job = (
        f"{target} = {{\n\tstate = running\n\targuments = {{\n"
        "\t\t/opt/launcher\n\t\t/opt/health-bridge\n\t\treceiver\n\t\tstart\n"
        "\t\t--db\n\t\t/private/example database\n"
        "\t\t--mailbox-root\n\t\t/private/cloud\n\t}\n\tpid = 123\n}\n"
    )
    if change:
        job = job.replace(*change)

    def inspect(argv: list[str], *, timeout: float) -> CommandOutput:
        assert timeout > 0
        assert argv[:2] == ["/bin/launchctl", "print"]
        output = {domain: listing, target: job}[argv[2]]
        return CommandOutput(0, output.encode(), b"")

    monkeypatch.setattr(sys, "platform", "darwin")
    monkeypatch.setattr(mac, "account", lambda: "example")
    monkeypatch.setattr(mac, "local_command", inspect)
    assert mac.external_mailbox_running(None) is expected
    assert mac.external_mailbox_running(Path("/private/example database")) is expected
    assert not mac.external_mailbox_running(Path("/private/other"))
    monkeypatch.setattr(mac, "local_command", Mock(side_effect=OSError))
    assert not mac.external_mailbox_running(None)


@pytest.mark.parametrize(
    ("value", "scheduled"),
    [("false", True), ("true", False), ("enabled", True), ("disabled", False)],
)
def test_scheduled_unloaded(
    agent: mac.LaunchAgent,
    monkeypatch: pytest.MonkeyPatch,
    value: str,
    *,
    scheduled: bool,
) -> None:
    monkeypatch.setattr(
        LaunchctlAdapter,
        "inspect",
        Mock(return_value=LaunchctlResult(113, "", "Could not find service")),
    )
    assert agent.inspect() == Job(loaded=False, scheduled=False)
    rows = ['"other" => false', f'"{agent.label}" => {value}']
    table = "disabled services = {\n\t" + "\n\t".join(rows) + "\n}"
    monkeypatch.setattr(
        LaunchctlAdapter, "disabled", Mock(return_value=LaunchctlResult(0, table, ""))
    )
    assert agent.inspect() == Job(loaded=False, scheduled=scheduled)


@pytest.mark.parametrize(
    "value", ["unknown", "1", "false extra", "true!", "", 'false\n"{label}" => true']
)
def test_unverified_override_is_not_absent(
    agent: mac.LaunchAgent, monkeypatch: pytest.MonkeyPatch, value: str
) -> None:
    line = f'"{agent.label}" => {value.format(label=agent.label)}'
    monkeypatch.setattr(
        LaunchctlAdapter,
        "disabled",
        Mock(
            return_value=LaunchctlResult(
                0, "disabled services = {\n" + line + "\n}", ""
            )
        ),
    )
    with pytest.raises(ValueError, match=r"^$"):
        _ = agent.inspect()


def job_output(agent: mac.LaunchAgent, state: str) -> str:
    args = arguments(agent.record)
    return (
        (
            f"gui/{os.getuid()}/{agent.label} = {{\n\tpath = {agent.path}\n"
            f"\tprogram = {args[0]}\n\targuments = {{\n\t\t"
        )
        + "\n\t\t".join(args)
        + "\n\t}\n"
        + f"\t\tHOME => {Path.home()}\n\tstate = {state}\n}}"
    )


@pytest.mark.parametrize("drift", ["none", "argv", "home", "domain", "path", "label"])
def test_exact_gui_job(
    agent: mac.LaunchAgent, monkeypatch: pytest.MonkeyPatch, drift: str
) -> None:
    text = job_output(agent, "waiting")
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


def simulated_session(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, *, fail_first: bool
) -> tuple[Mock, list[str]]:
    local(tmp_path, monkeypatch)
    actions: list[str] = []
    monkeypatch.setattr(
        cli_setup_runtime, "_support", Mock(return_value=(True, "", ""))
    )
    monkeypatch.setattr(cli_lifecycle, "manager", mac.LaunchAgent)
    monkeypatch.setattr(mac, "gui_available", lambda: True)
    unloaded = LaunchctlResult(113, "", "Could not find service")
    inspect = Mock(return_value=unloaded)
    monkeypatch.setattr(LaunchctlAdapter, "inspect", inspect)
    monkeypatch.setattr(mac, "_pid_matches", Mock())
    monkeypatch.setattr(mac.LaunchAgent, "listening", Mock(return_value=True))
    monkeypatch.setattr(
        cli_setup_runtime,
        "read_report",
        Mock(return_value=Mock(service="recent_heartbeat")),
    )
    monkeypatch.setattr(
        cli_setup_runtime, "check_installation_listener", Mock(return_value=True)
    )
    monkeypatch.setattr(
        cli_setup_runtime,
        "probe_route",
        Mock(
            return_value=Mock(local_health=True, route_health=True, capabilities=True)
        ),
    )

    def start(path: Path) -> LaunchctlResult:
        if fail_first and len(actions) == 1:
            return LaunchctlResult(5, "", "error")
        record = inspect_installation().installation
        assert record
        service = mac.LaunchAgent(record)
        assert path == service.path
        inspect.return_value = LaunchctlResult(
            0, job_output(service, "running\n\tpid = 42"), ""
        )
        return LaunchctlResult(0, "", "")

    def stop() -> LaunchctlResult:
        inspect.return_value = unloaded
        return LaunchctlResult(0, "", "")

    def schedule(_adapter: LaunchctlAdapter, *, enabled: bool) -> LaunchctlResult:
        actions.append("false" if enabled else "true")
        return LaunchctlResult(0, "", "")

    def disabled(_adapter: LaunchctlAdapter) -> LaunchctlResult:
        record = inspect_installation().installation
        assert record
        label = mac.LaunchAgent(record).label
        line = f'"{label}" => {actions[-1]}' if actions else ""
        return LaunchctlResult(0, "disabled services = {\n" + line + "\n}", "")

    monkeypatch.setattr(LaunchctlAdapter, "disabled", disabled)
    monkeypatch.setattr(LaunchctlAdapter, "schedule", schedule)
    monkeypatch.setattr(LaunchctlAdapter, "bootout", Mock(side_effect=stop))
    bootstrap = Mock(side_effect=start)
    monkeypatch.setattr(LaunchctlAdapter, "bootstrap", bootstrap)
    return bootstrap, actions


@pytest.mark.parametrize("fail_first", [False, True])
def test_guided_bootstrap_and_login_recovery(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, *, fail_first: bool
) -> None:
    bootstrap, actions = simulated_session(tmp_path, monkeypatch, fail_first=fail_first)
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
    bootstrap.assert_called_once()
    saved = inspect_installation().installation
    assert saved
    assert saved.receiving
    service = mac.LaunchAgent(saved)
    assert (
        cast("dict[str,object]", plistlib.loads(service.path.read_bytes()))["Disabled"]
        is True
    )
    if fail_first:
        assert result.state == "paused"
        assert actions == ["false", "true"]
        assert saved.receiving.stopped
        assert not service.inspect().scheduled
        assert cli_lifecycle.control("start").ok
    else:
        assert result.state == "ready"
        assert saved.phase == "saved"
        assert not saved.receiving.stopped
    assert service.inspect().scheduled
    assert cli_lifecycle.control("stop").ok
    assert not service.inspect().scheduled
    assert actions == ["false", "true"] * (2 if fail_first else 1)
