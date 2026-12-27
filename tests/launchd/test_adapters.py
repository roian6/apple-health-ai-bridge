import subprocess
from pathlib import Path

from health_bridge.launchd.adapters import LaunchctlAdapter
from health_bridge.launchd.models import LAUNCH_AGENT_LABEL


def test_explicit_direct_domain_never_changes_mailbox_label() -> None:
    calls: list[list[str]] = []

    def run(argv: list[str], **_options: object) -> subprocess.CompletedProcess[str]:
        calls.append(argv)
        return subprocess.CompletedProcess(argv, 0, "", "")

    label = "health-bridge-direct-" + "b" * 32
    executable = Path("/bin/launchctl")
    direct = LaunchctlAdapter(
        launchctl=executable, uid=501, timeout_seconds=1, runner=run, label=label
    )
    legacy = LaunchctlAdapter(
        launchctl=executable, uid=501, timeout_seconds=1, runner=run
    )
    _ = direct.session()
    _ = direct.schedule(enabled=False)
    _ = direct.bootout()
    _ = direct.kickstart()
    _ = legacy.inspect()
    _ = legacy.kickstart()
    assert calls == [
        [str(executable), "print", "gui/501"],
        [str(executable), "disable", "gui/501/" + label],
        [str(executable), "bootout", "gui/501/" + label],
        [str(executable), "kickstart", "gui/501/" + label],
        [str(executable), "print", "gui/501/" + LAUNCH_AGENT_LABEL],
        [str(executable), "kickstart", "-k", "gui/501/" + LAUNCH_AGENT_LABEL],
    ]
