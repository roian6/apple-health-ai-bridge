import json
import os
import shlex
import subprocess
import sys
import sysconfig
from pathlib import Path

import pytest

from health_bridge import cli_ui_launcher as launcher
from health_bridge.cli_invocation import setup_help_command


@pytest.fixture
def assets(tmp_path: Path) -> Path:
    for name in launcher.FILES:
        path = tmp_path / name
        path.parent.mkdir(exist_ok=True, parents=True)
        _ = path.write_text(name)
    _ = (tmp_path / "manifest.json").write_bytes(launcher.manifest(tmp_path))
    launcher.verify_assets(tmp_path)
    return tmp_path


@pytest.mark.parametrize(
    "change",
    ["missing", "extra", "link", "revision", "duplicate", "bad", "digest", "version"],
)
def test_renderer_verification_rejects_drift(assets: Path, change: str) -> None:
    script = assets / "health-bridge.mjs"
    manifest = assets / "manifest.json"
    match change:
        case "missing":
            (assets / "node_modules/sisteransi/license").unlink()
        case "extra":
            (assets / "extra").touch()
        case "link":
            script.unlink()
            script.symlink_to(assets / "ui.mjs")
            _ = manifest.write_bytes(launcher.manifest(assets))
        case "digest":
            _ = script.write_bytes(b"")
        case "revision":
            _ = manifest.write_text(
                manifest.read_text().replace('"revision": 1', '"revision": 2')
            )
        case "version":
            _ = manifest.write_text(
                manifest.read_text().replace('"version": "', '"version": "invalid')
            )
        case "duplicate":
            _ = manifest.write_text('{"revision":1,' + manifest.read_text()[1:])
        case _:
            _ = manifest.write_text("{")
    with pytest.raises((ValueError, OSError)):
        launcher.verify_assets(assets)


@pytest.mark.parametrize(
    "variable",
    ["NODE_OPTIONS", "NODE_PATH", "PYTHONHOME", "PYTHONPATH", "PYTHONINSPECT"],
)
def test_launcher_strips_runtime_overrides(
    monkeypatch: pytest.MonkeyPatch, variable: str
) -> None:
    monkeypatch.setenv(variable, "private")
    monkeypatch.setenv("NO_COLOR", "1")
    env = launcher.clean_environment()
    assert variable not in env
    assert env["NO_COLOR"] == "1"


@pytest.mark.parametrize(
    ("version", "valid"),
    [
        ("v18.1.0", False),
        ("v21.9.9", False),
        ("v22.0.0", True),
        ("22", False),
        ("v22.1.0-beta", False),
        ("v26.2.1", True),
    ],
)
def test_node_version_probe(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, version: str, valid: bool
) -> None:
    monkeypatch.setenv("PATH", str(tmp_path))
    with pytest.raises(ValueError, match=r"^$"):
        _ = launcher.find_node({})
    node = tmp_path / "node"
    _ = node.write_text(f"#!/bin/sh\necho {version}\n")
    node.chmod(0o700)
    if valid:
        assert launcher.find_node({}) == str(node.resolve())
    elif version in {"v18.1.0", "v21.9.9"}:
        with pytest.raises(launcher.OldNodeError) as exc:
            _ = launcher.find_node({})
        assert str(exc.value) == version[1:]
    else:
        with pytest.raises(ValueError, match=r"^$"):
            _ = launcher.find_node({})


def test_substituted_python_is_rejected(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(sys, "executable", "/bin/echo")
    with pytest.raises((OSError, ValueError)):
        launcher.verify_interpreter({})


def test_copy_action_requires_same_installed_entry(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    scripts = tmp_path / "space ' 雪"
    scripts.mkdir()
    cli = scripts / "health-bridge"
    _ = cli.write_text("#!/bin/sh\nexit 0\n")
    cli.chmod(0o700)
    monkeypatch.setattr(sys, "argv", [str(cli)])
    monkeypatch.setattr(sys, "executable", str(scripts / "python"))

    def directory(_: str) -> str:
        return str(scripts)

    monkeypatch.setattr(sysconfig, "get_path", directory)
    monkeypatch.setenv("HOME", str(tmp_path))
    public = tmp_path / ".local/bin/health-bridge"
    public.parent.mkdir(parents=True)
    public.symlink_to(cli)
    monkeypatch.setenv("PATH", str(public.parent))
    assert setup_help_command() == "health-bridge setup --help"
    monkeypatch.setenv("PATH", str(scripts))
    assert shlex.split(setup_help_command()) == [str(cli), "setup", "--help"]
    public.unlink()
    public.touch()
    monkeypatch.setattr(sys, "argv", [str(public)])
    with pytest.raises(ValueError, match=r"^$"):
        _ = setup_help_command()


@pytest.mark.parametrize(
    ("args", "message"),
    [
        (["setup", "--guided"], "needs a terminal"),
        (["setup"], "--receiver-url"),
        (["setup", "--guided", "--json"], "without flag-based options"),
    ],
)
def test_dispatch_never_mutates_noninteractive_home(
    tmp_path: Path, args: list[str], message: str
) -> None:
    cli = Path(sysconfig.get_path("scripts")) / "health-bridge"
    result = subprocess.run(
        [str(cli), *args],
        cwd=tmp_path,
        capture_output=True,
        check=False,
        timeout=10,
        env={"HOME": str(tmp_path), "PATH": "", "NO_COLOR": "1"},
        text=True,
        stdin=subprocess.DEVNULL,
    )
    assert result.returncode == 2
    assert not result.stdout
    assert message in result.stderr
    assert not list(tmp_path.iterdir())


@pytest.mark.parametrize("redirect", ["0<&-", "1>&-", "2>&-"])
def test_guided_closed_descriptor_on_terminal(redirect: str) -> None:
    cli = Path(sysconfig.get_path("scripts")) / "health-bridge"
    master, slave = os.openpty()
    try:
        assert os.isatty(slave)
        result = subprocess.run(
            [
                "/bin/sh",
                "-c",
                f'exec "$@" {redirect}',
                "sh",
                str(cli),
                "setup",
                "--guided",
            ],
            stdin=slave,
            stdout=slave,
            stderr=subprocess.PIPE,
            timeout=10,
            check=False,
        )
    finally:
        os.close(slave)
        os.close(master)
    assert result.returncode == 2
    assert result.stderr == (
        b""
        if redirect == "2>&-"
        else b"Guided setup needs a terminal. Use health-bridge setup --help.\n"
    )


def test_guided_closed_stderr_reader() -> None:
    cli = Path(sysconfig.get_path("scripts")) / "health-bridge"
    reader, writer = os.pipe()
    os.close(reader)
    with os.fdopen(writer, "wb") as error:
        result = subprocess.run(
            [str(cli), "setup", "--guided"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=error,
            timeout=10,
            check=False,
        )
    assert result.returncode == 2
    assert result.stdout == b""


def _terminal(cli: Path, env: dict[str, str], *args: str) -> tuple[int, bytes]:
    master, slave = os.openpty()
    try:
        result = subprocess.run(
            [str(cli), *args],
            env=env,
            stdin=slave,
            stdout=slave,
            stderr=slave,
            check=False,
            timeout=10,
        )
        os.set_blocking(master, False)
        data = os.read(master, 8192)
    finally:
        os.close(slave)
        os.close(master)
    return result.returncode, data.replace(b"\r\n", b"\n")


@pytest.mark.skipif(
    sys.platform != "linux", reason="Requires byte-preserving filenames"
)
@pytest.mark.parametrize("key", ["HOME", "XDG_CONFIG_HOME"])
def test_non_utf8_scope_never_selects_replacement_directory(
    tmp_path: Path,
    key: str,
) -> None:
    cli = Path(sysconfig.get_path("scripts")) / "health-bridge"
    original = tmp_path / os.fsdecode(b"private-\xff")
    replacement = tmp_path / "private-\ufffd"
    original.mkdir(mode=0o700)
    replacement.mkdir(mode=0o700)
    config = replacement
    if key == "HOME":
        config = replacement / ".config"
        config.mkdir(mode=0o700)
    foreign = config / "health-bridge"
    foreign.mkdir(mode=0o700)
    (foreign / "guided.json").touch(mode=0o600)

    env = {"PATH": os.environ["PATH"], "HOME": str(tmp_path), key: str(original)}
    for args in (("doctor",), ("doctor", "--json")):
        plain = subprocess.run(
            [str(cli), *args], env=env, capture_output=True, check=True, timeout=10
        )
        assert not plain.stderr
        assert b"private-" not in plain.stdout
        if "--json" in args:
            assert json.loads(plain.stdout)["installation"] == "fresh"
        else:
            assert plain.stdout.startswith(b"Not set up yet")
        assert _terminal(cli, env, *args) == (0, plain.stdout)

    assert _terminal(cli, env, "setup", "--guided") == (
        1,
        b"Guided setup requires UTF-8 paths for HOME and XDG_CONFIG_HOME.\n",
    )
    assert not list(original.iterdir())


@pytest.mark.parametrize("action", ["connect", "disconnect"])
@pytest.mark.parametrize("key", ["HOME", "XDG_CONFIG_HOME"])
def test_unrenderable_root_stops_before_node(
    tmp_path: Path, action: str, key: str
) -> None:
    tmp_path.chmod(0o700)
    cli = Path(sysconfig.get_path("scripts")) / "health-bridge"
    node = tmp_path / "node"
    _ = node.write_text('#!/bin/sh\necho started > "$PATH/called"\necho v22.0.0\n')
    node.chmod(0o700)
    bad = tmp_path / "private\nfolder"
    bad.mkdir(mode=0o700)
    env = {"HOME": str(tmp_path), "PATH": str(tmp_path), key: str(bad)}
    assert _terminal(cli, env, action) == (
        2,
        b"Use printable UTF-8 paths for HOME and XDG_CONFIG_HOME.\n",
    )
    assert set(tmp_path.iterdir()) == {node, bad}
    assert not list(bad.iterdir())


def test_only_source_checkouts_get_the_build_hint(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capfd: pytest.CaptureFixture[str]
) -> None:
    def terminal(*, include_stderr: bool) -> bool:
        return include_stderr

    monkeypatch.setattr(launcher, "_has_terminal", terminal)
    monkeypatch.setattr(launcher, "ASSETS", tmp_path / "missing")
    for folder in ["src", "site-packages", "src"]:
        monkeypatch.setattr(
            launcher,
            "__file__",
            str(tmp_path / folder / "health_bridge" / "cli_ui_launcher.py"),
        )
        assert launcher.launch() == 1
        hint = capfd.readouterr().err
        script = tmp_path / "scripts/stage-clack.py"
        if folder == "src" and script.exists():
            assert (
                "npm --prefix node-cli ci --ignore-scripts --no-audit --no-fund" in hint
            )
            assert "scripts/stage-clack.py" in hint
        else:
            assert hint == "Reinstall Health Bridge to restore interactive setup.\n"
        script.parent.mkdir(exist_ok=True)
        script.touch()
