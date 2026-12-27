"""Resolve the public console script without trusting shell aliases or wrappers."""

import os
import shlex
import shutil
import sys
import sysconfig
from pathlib import Path


def installed_command(*args: str, absolute: bool = False) -> str:
    """Resolve this interpreter's console script, including in isolated children."""
    if any(not arg.isprintable() for arg in args):
        raise ValueError
    scripts = Path(sysconfig.get_path("scripts"))
    entry = scripts / "health-bridge"
    if (
        not entry.is_absolute()
        or not str(entry).isprintable()
        or entry.is_symlink()
        or not entry.is_file()
        or not os.access(entry, os.X_OK)
        or Path(sys.executable).parent.resolve() != scripts.resolve()
        or any(
            part in {".cache", "archive-v0", "environments-v2"} for part in entry.parts
        )
    ):
        raise ValueError
    # A stable uv tool symlink survives a new shell without activating the
    # environment. An activated venv or an unrelated PATH entry cannot prove that.
    public = Path.home() / ".local/bin/health-bridge"
    on_path = shutil.which("health-bridge")
    name = str(entry)
    if not absolute and on_path == str(public) and public.samefile(entry):
        name = "health-bridge"
    return shlex.join([name, *args])


def doctor_retry_command(db: Path | None) -> str:
    """Do not reconstruct an implicit target or disclose configuration paths."""
    config = os.getenv("XDG_CONFIG_HOME")
    if db is None or (config and Path(config) != Path.home() / ".config"):
        return ""
    return installed_command("doctor", "--db", str(db.absolute()), absolute=True)


def setup_command() -> str:
    entry = Path(sysconfig.get_path("scripts")) / "health-bridge"
    if not Path(sys.argv[0]).samefile(entry):
        raise ValueError
    return installed_command("setup")


def setup_help_command() -> str:
    return setup_command() + " --help"
