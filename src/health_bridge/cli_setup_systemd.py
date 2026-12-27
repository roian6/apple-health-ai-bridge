"""Linux systemd user manager for a single receipt-scoped receiver."""

import os
import shlex
from dataclasses import dataclass
from pathlib import Path
from typing import Final

from health_bridge.cli_installation import Installation, check_parent, present
from health_bridge.cli_service import PORT, Job, account, arguments, verify
from health_bridge.cli_setup_network import local_command
from health_bridge.private_files import ensure_private_directory

LINGER: Final = 'sudo loginctl enable-linger "$USER"'
_PROPERTIES = (
    "Id,LoadState,FragmentPath,ActiveState,SubState,MainPID,Job,ExecStart,"
    "Environment,DropInPaths,NeedDaemonReload,User,UnitFileState"
)


def _systemctl(*args: str) -> str:
    result = local_command(["/usr/bin/systemctl", "--user", *args], user_bus=True)
    if result.code or result.timed_out:
        raise ValueError
    return result.stdout.decode()


def advice() -> tuple[bool, str]:
    user = account()
    if not _systemctl("show", "--property=Version").startswith("Version="):
        raise ValueError
    try:
        result = local_command(
            ["/usr/bin/loginctl", "show-user", user, "-p", "Linger", "--value"]
        )
    except (ValueError, OSError):
        return True, ""
    return True, LINGER if result.code == 0 and result.stdout.strip() == b"no" else ""


def _quote(value: str) -> str:
    if not value.isprintable():
        raise ValueError
    return (
        '"' + value.replace("\\", "\\\\").replace('"', '\\"').replace("%", "%%") + '"'
    )


def _process(pid: int, args: list[str]) -> Path:
    process = Path("/proc") / str(pid)
    if (
        pid <= 1
        or process.stat().st_uid != os.getuid()
        or not (process / "exe").samefile(args[0])
        or (process / "cmdline").read_bytes()
        != b"".join(os.fsencode(a) + b"\0" for a in args)
    ):
        raise ValueError
    return process


def _fields(text: str) -> dict[str, str]:
    pairs = [line.split("=", 1) for line in text.splitlines()]
    values = dict(pairs)
    if len(values) != len(pairs) or values.keys() - set(_PROPERTIES.split(",")):
        raise ValueError
    return values


@dataclass(frozen=True, slots=True)
class Systemd:
    record: Installation
    upgrading: bool = False
    interpreter: str | None = None

    @property
    def path(self) -> Path:
        return (
            Path(self.record.canonical_home)
            / ".config/systemd/user"
            / f"health-bridge-{self.record.service_receipt}.service"
        )

    @property
    def link(self) -> Path:
        return self.path.parent / "default.target.wants" / self.path.name

    def content(self) -> bytes:
        # ':' disables all systemd environment substitution in ExecStart.
        command = " ".join(
            _quote(arg) for arg in arguments(self.record, interpreter=self.interpreter)
        )
        home = _quote("HOME=" + self.record.canonical_home)
        return (
            "[Unit]\nDescription=Health Bridge Direct receiver\n"
            "[Service]\nType=exec\n"
            f"Environment={home}\nExecStart=:{command}\n"
            "UMask=0077\nStandardOutput=null\nStandardError=null\n"
            "[Install]\nWantedBy=default.target\n"
        ).encode()

    @staticmethod
    def reload() -> None:
        # Only the current user manager caches the previous unit definition.
        _ = _systemctl("daemon-reload")

    def _scheduled(self) -> bool:
        check_parent(self.link.parent)
        if not present(self.link):
            return False
        if self.link.lstat().st_uid != os.getuid() or self.link.readlink() != self.path:
            raise ValueError
        return True

    def _identity(self, fields: dict[str, str]) -> None:
        cmd = fields.get("ExecStart", "")
        args = arguments(self.record, interpreter=self.interpreter)
        expected = " ".join(args)
        if (
            fields.get("LoadState") != "loaded"
            or fields.get("FragmentPath") != str(self.path)
            or fields.get("User") not in {"", account(), str(self.record.uid)}
            or fields.get("NeedDaemonReload") != "no"
            or fields.get("UnitFileState") not in {"enabled", "disabled"}
            or shlex.split(fields.get("Environment", ""))
            != ["HOME=" + self.record.canonical_home]
            or not cmd.startswith("{ path=" + args[0] + " ; argv[]=" + expected + " ; ")
            or cmd.count("argv[]=") != 1
        ):
            raise ValueError

    def _status(self) -> tuple[dict[str, str], bool]:
        fields = _fields(
            _systemctl("show", "--all", "--property=" + _PROPERTIES, self.path.name)
        )
        if fields.get("Id") != self.path.name or fields.get("DropInPaths") != "":
            raise ValueError
        return fields, self._scheduled()

    def _absent(self, fields: dict[str, str], *, scheduled: bool) -> bool:
        return (
            fields.get("LoadState") == "not-found"
            and not present(self.path)
            and not scheduled
            and not fields.get("Job")
            and fields.get("MainPID", "0") == "0"
            and fields.get("UnitFileState", "") in {"", "disabled", "not-found"}
        )

    def removed_failed(self) -> bool:
        """Only the recorded unit may leave a failure after daemon-reload."""
        settings = self.record.receiving
        if (
            not self.upgrading
            or self.record.uid != os.getuid()
            or not self.record.service_receipt
            or not settings
            or not settings.service_file
            or settings.service_file.path != str(self.path)
        ):
            return False
        fields, scheduled = self._status()
        return (
            self._absent(fields, scheduled=scheduled)
            and fields.get("MainPID") == "0"
            and fields.get("ActiveState") == "failed"
            and fields.get("FragmentPath", "") in {"", str(self.path)}
            and fields.get("User", "") in {"", account(), str(self.record.uid)}
            and fields.get("NeedDaemonReload", "no") == "no"
        )

    def reset_removed_failure(self) -> None:
        if self.removed_failed():
            _ = _systemctl("reset-failed", self.path.name)

    def inspect(self) -> Job:
        fields, scheduled = self._status()
        if (
            self._absent(fields, scheduled=scheduled)
            and fields.get("ActiveState", "inactive") == "inactive"
        ):
            return Job(loaded=False, scheduled=False)
        self._identity(fields)
        if self.upgrading and (fields["UnitFileState"] == "enabled") != scheduled:
            # A schedule outside the exact recorded user link is not ours.
            raise ValueError
        pid = int(fields.get("MainPID", ""))
        state = fields.get("ActiveState")
        if fields.get("Job") or state in {"activating", "deactivating", "reloading"}:
            return Job(loaded=True, scheduled=scheduled, pid=pid, pending=True)
        if state == "active" and fields.get("SubState") == "running":
            _ = _process(pid, arguments(self.record, interpreter=self.interpreter))
        elif state not in {"inactive", "failed"} or pid:
            raise ValueError
        return Job(loaded=True, scheduled=scheduled, pid=pid)

    def schedule(self, *, enabled: bool) -> None:
        verify(self.record, self, allow_upgrade=self.upgrading)
        if self._scheduled() == enabled:
            return
        if enabled:
            ensure_private_directory(self.link.parent)
            self.link.symlink_to(self.path)
        else:
            self.link.unlink()
        if self.upgrading:
            self.reload()

    def run(self, job: Job, *, start: bool) -> None:
        verify(self.record, self, allow_upgrade=self.upgrading)
        if job.pending or job != self.inspect():
            raise ValueError
        _ = _systemctl("start" if start else "stop", self.path.name)

    def listening(self, pid: int) -> bool:
        args = arguments(self.record, interpreter=self.interpreter)
        process = _process(pid, args)
        sockets = {str(fd.readlink()) for fd in (process / "fd").iterdir()}
        host = args[-3]
        key = bytes(reversed(bytes(map(int, host.split("."))))).hex().upper()
        for row in (process / "net/tcp").read_text().splitlines()[1:]:
            columns = row.split()
            if (
                columns[1] == f"{key}:{PORT:04X}"
                and columns[3] == "0A"
                and f"socket:[{columns[9]}]" in sockets
            ):
                return True
        return False
