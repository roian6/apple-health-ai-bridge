"""Direct jobs and read-only Mailbox discovery in the user's graphical session."""

import os
import plistlib
import re
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Final

from health_bridge.cli_installation import Installation, present
from health_bridge.cli_service import PORT, Job, account, arguments, verify
from health_bridge.cli_setup_network import local_command
from health_bridge.launchd.adapters import LaunchctlAdapter, LaunchctlResult

GUIDANCE: Final = (
    "On Mac, check Login Items & Extensions and Firewall. For Wi-Fi, allow Local "
    "Network access. Sleep pauses receiving. After a FileVault restart, sign in."
)


def _adapter(label: str) -> LaunchctlAdapter:
    return LaunchctlAdapter(
        launchctl=Path("/bin/launchctl"),
        uid=os.getuid(),
        timeout_seconds=5,
        label=label,
    )


def _output(result: LaunchctlResult) -> str:
    if result.returncode:
        raise ValueError
    return result.stdout


def _schedule_override(text: str, label: str) -> bool | None:
    """Read one print-disabled override. The Boolean names the disabled state."""
    table = re.fullmatch(r"\s*disabled services\s*=\s*\{([^{}]*)\}\s*", text)
    if not table:
        raise ValueError
    scheduled = None
    for line in table[1].splitlines():
        if label not in line:
            continue
        row = re.fullmatch(
            r'\s*"([^"]+)"\s*=>\s*(true|false|enabled|disabled)\s*', line
        )
        if not row:
            raise ValueError
        if row[1] == label:
            if scheduled is not None:
                raise ValueError
            scheduled = row[2] in {"false", "enabled"}
    return scheduled


def gui_available() -> bool:
    session = _adapter("health-bridge-direct-" + "0" * 32).session()
    return session.returncode == 0 and session.stdout.startswith(
        f"gui/{os.getuid()} = {{"
    )


def _absolute_option(args: list[str], flag: str) -> str | None:
    """Require one unambiguous absolute path, in either option spelling."""
    value = None
    for index, arg in enumerate(args):
        name, separator, inline = arg.partition("=")
        if name != flag:
            continue
        if value is not None or (not separator and index + 1 == len(args)):
            return None
        value = inline if separator else args[index + 1]
    return value if value and value.startswith("/") else None


def _external_mailbox(text: str, target: str, pid: str, db: Path | None) -> bool:
    if (
        not text.startswith(f"{target} = {{\n")
        or re.findall(r"^\tstate = (.+)$", text, re.MULTILINE) != ["running"]
        or re.findall(r"^\tpid = (\d+)$", text, re.MULTILINE) != [pid]
    ):
        return False
    block = re.search(r"\n\targuments = \{\n((?:\t\t.+\n)+)\t\}", text)
    if not block:
        return False
    args = [line[2:] for line in block[1].splitlines()]
    # A launcher may precede the console script. Never follow argument paths.
    if any(arg.partition("=")[0] == "--service-config" for arg in args) or not any(
        Path(arg).name == "health-bridge"
        and args[i + 1 : i + 3] == ["receiver", "start"]
        for i, arg in enumerate(args[:2])
    ):
        return False
    database = _absolute_option(args, "--db")
    return (
        database is not None
        and _absolute_option(args, "--mailbox-root") is not None
        and (db is None or database == str(db.absolute()))
    )


def external_mailbox_running(db: Path | None) -> bool:
    """Recognize explicit Mailbox jobs without opening plists, configs or databases."""
    if sys.platform != "darwin":
        return False
    try:
        _ = account()
        domain = f"gui/{os.getuid()}"
        command = ["/bin/launchctl", "print"]
        result = local_command([*command, domain], timeout=1)
        if result.code:
            return False
        text = result.stdout.decode()
        services = text.partition("\n\tservices = {\n")[2].partition("\n\t}")[0]
        rows = re.finditer(
            r"^[ \t]*([1-9]\d*)[ \t]+\S+[ \t]+([\w.-]+)$", services, re.MULTILINE
        )
        # Limit inspections to plausible running jobs, even in a large GUI session.
        candidates = [
            (row[1], row[2])
            for row in rows
            if re.search(r"health[._-]?bridge|mailbox", row[2], re.IGNORECASE)
        ]
        for pid, label in candidates[:8]:
            target = f"{domain}/{label}"
            job = local_command([*command, target], timeout=1)
            if not job.code and _external_mailbox(job.stdout.decode(), target, pid, db):
                return True
    except (KeyError, OSError, ValueError, RuntimeError):
        return False
    return False


def _pid_matches(pid: int, args: list[str]) -> None:
    result = local_command(["/bin/ps", "-ww", "-p", str(pid), "-o", "uid=,command="])
    if (
        pid <= 1
        or result.code
        or result.stdout.decode().strip().split(maxsplit=1)
        != [str(os.getuid()), " ".join(args)]
    ):
        raise ValueError


@dataclass(frozen=True, slots=True)
class LaunchAgent:
    record: Installation
    upgrading: bool = False
    legacy_template: bool = False
    interpreter: str | None = None

    @property
    def label(self) -> str:
        return f"health-bridge-direct-{self.record.service_receipt}"

    @property
    def path(self) -> Path:
        return (
            Path(self.record.canonical_home)
            / "Library/LaunchAgents"
            / (self.label + ".plist")
        )

    def content(self) -> bytes:
        return plistlib.dumps(
            {
                "Label": self.label,
                "ProgramArguments": arguments(
                    self.record, interpreter=self.interpreter
                ),
                "RunAtLoad": True,
                # Publication alone must never arm a login start.
                **({} if self.legacy_template else {"Disabled": True}),
                "ProcessType": "Background",
                "EnvironmentVariables": {"HOME": self.record.canonical_home},
                "Umask": 0o077,
                "StandardOutPath": os.devnull,
                "StandardErrorPath": os.devnull,
            }
        )

    def _scheduled(self, agent: LaunchctlAdapter) -> bool:
        override = _schedule_override(_output(agent.disabled()), self.label)
        if override is None:
            return self.legacy_template and present(self.path)
        return override

    def inspect(self) -> Job:
        if self.record.uid != os.getuid() or not gui_available():
            raise ValueError
        agent = _adapter(self.label)
        scheduled = self._scheduled(agent)
        output = agent.inspect()
        if output.returncode and "Could not find service" in output.stderr:
            return Job(loaded=False, scheduled=scheduled)
        text = _output(output)
        args = arguments(self.record, interpreter=self.interpreter)
        if (
            not text.startswith(f"gui/{self.record.uid}/{self.label} = {{")
            or re.findall(r"^\s*path = (.+)$", text, re.MULTILINE) != [str(self.path)]
            or re.findall(r"^\s*program = (.+)$", text, re.MULTILINE) != [args[0]]
            or f"\n\t\tHOME => {self.record.canonical_home}\n" not in text
            or "\n\targuments = {\n\t\t" + "\n\t\t".join(args) + "\n\t}" not in text
        ):
            raise ValueError
        states = re.findall(r"^\tstate = (.+)$", text, re.MULTILINE)
        pids = [m[1] for m in re.finditer(r"^\tpid = (\d+)$", text, re.MULTILINE)]
        if states == ["running"] and len(pids) == 1:
            pid = int(pids[0])
            _pid_matches(pid, args)
            return Job(loaded=True, scheduled=scheduled, pid=pid)
        if not pids and states in (["not running"], ["waiting"], ["exited"]):
            return Job(loaded=True, scheduled=scheduled)
        return Job(loaded=True, scheduled=scheduled, pending=True)

    def schedule(self, *, enabled: bool) -> None:
        verify(self.record, self, allow_upgrade=self.upgrading)
        _ = _output(_adapter(self.label).schedule(enabled=enabled))

    def run(self, job: Job, *, start: bool) -> None:
        verify(self.record, self, allow_upgrade=self.upgrading)
        if job.pending or job != self.inspect():
            raise ValueError
        agent = _adapter(self.label)
        if not start:
            if job.loaded:
                _ = _output(agent.bootout())
        elif not job.loaded:
            _ = _output(agent.bootstrap(self.path))
        elif not job.pid:
            _ = _output(agent.kickstart())

    def listening(self, pid: int) -> bool:
        args = arguments(self.record, interpreter=self.interpreter)
        _pid_matches(pid, args)
        result = local_command(
            [
                "/usr/sbin/lsof",
                "-nP",
                "-a",
                "-p",
                str(pid),
                "-iTCP",
                "-sTCP:LISTEN",
                "-Fn",
            ]
        )
        return (
            result.code == 0
            and f"n{args[-3]}:{PORT}" in result.stdout.decode().splitlines()
        )
