import hashlib
import json
import re
import sys
from pathlib import Path
from zipfile import ZipFile

import pytest

from health_bridge import __version__
from scripts import render_homebrew_formula as tap

ROOT = Path(__file__).parents[2]
PREFIX = "https://files.pythonhosted.org/packages/ab/cd/" + "e" * 60 + "/"


@pytest.fixture
def release(tmp_path: Path) -> tuple[Path, Path]:
    wheel = tmp_path / f"apple_health_ai_bridge-{__version__}-py3-none-any.whl"
    entry = b"// synthetic renderer"
    manifest = {
        "version": __version__,
        "files": {"health-bridge.mjs": hashlib.sha256(entry).hexdigest()},
    }
    with ZipFile(wheel, "w") as archive:
        archive.writestr("health_bridge/_clack/health-bridge.mjs", entry)
        archive.writestr("health_bridge/_clack/manifest.json", json.dumps(manifest))
    metadata = {
        "info": {"name": "apple-health-ai-bridge", "version": __version__},
        "urls": [
            {
                "filename": wheel.name,
                "url": PREFIX + wheel.name,
                "digests": {"sha256": hashlib.sha256(wheel.read_bytes()).hexdigest()},
                "yanked": False,
            }
        ],
    }
    record = tmp_path / "pypi.json"
    _ = record.write_text(json.dumps(metadata))
    return wheel, record


def test_formula_uses_locked_runtime_wheels(release: tuple[Path, Path]) -> None:
    wheel, record = release
    formula = tap.render(ROOT, wheel, record)
    assert formula == tap.render(ROOT, wheel, record)
    assert 'depends_on "node"' in formula
    assert 'depends_on "python@3.13"' in formula
    assert "depends_on arch: :arm64" in formula
    assert 'ENV["PIP_NO_INDEX"] = "1"' in formula
    assert (
        'pip_install_and_link buildpath/"apple_health_ai_bridge-#{version}' in formula
    )
    assert "health-bridge doctor --json" in formula
    assert 'resource "colorama"' not in formula
    assert 'resource "pytest"' not in formula
    assert formula.count('resource "pycparser"') == 1
    assert formula.count('resource "typing-extensions"') == 1
    mac, linux = formula.split("  on_linux do")
    arm, intel = linux.split("    on_intel do")
    for section, platform in (
        (mac, "macosx_11_0_arm64"),
        (arm, "manylinux_2_17_aarch64"),
        (intel, "manylinux_2_17_x86_64"),
    ):
        assert section.count(platform) == 3
        assert section.count("-cp313-cp313-") == 2
        assert section.count("-cp311-abi3-") == 1
    pattern = r'url "([^"]+)", using: :nounzip\s+sha256 "(\w+)"'
    sources = [(m[1], m[2]) for m in re.finditer(pattern, formula)]
    assert len(sources) == 25
    assert sources[0] == (
        PREFIX + wheel.name,
        hashlib.sha256(wheel.read_bytes()).hexdigest(),
    )
    lock = (ROOT / "uv.lock").read_text()
    for url, digest in sources[1:]:
        assert f'url = "{url}", hash = "sha256:{digest}"' in lock


@pytest.mark.parametrize(
    ("old", "new"),
    [
        ("false", "true"),
        (__version__, "99.0.1"),
        ("pythonhosted.org", "example.invalid"),
        ("sha256", "md5"),
    ],
)
def test_invalid_pypi_record_is_rejected(
    release: tuple[Path, Path], old: str, new: str
) -> None:
    wheel, record = release
    _ = record.write_text(record.read_text().replace(old, new))
    with pytest.raises((ValueError, KeyError)):
        _ = tap.render(ROOT, wheel, record)


def test_changed_release_never_overwrites_tap(
    release: tuple[Path, Path],
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
) -> None:
    wheel, record = release
    _ = wheel.write_bytes(b"changed")
    output = tmp_path / "health-bridge.rb"
    _ = output.write_text("previous")
    monkeypatch.setattr(
        sys,
        "argv",
        [
            "render",
            "--wheel",
            str(wheel),
            "--pypi-json",
            str(record),
            "--output",
            str(output),
        ],
    )
    with pytest.raises(SystemExit) as error:
        tap.main()
    assert error.value.code == 2
    assert "SHA-256" in capsys.readouterr().err
    assert output.read_text() == "previous"


def test_changed_bundle_rejected(release: tuple[Path, Path]) -> None:
    wheel, record = release
    previous = hashlib.sha256(wheel.read_bytes()).hexdigest()
    with ZipFile(wheel, "w") as archive:
        archive.writestr(
            "health_bridge/_clack/manifest.json",
            json.dumps(
                {"version": __version__, "files": {"health-bridge.mjs": "wrong"}}
            ),
        )
        archive.writestr("health_bridge/_clack/health-bridge.mjs", b"changed")
    _ = record.write_text(
        record.read_text().replace(
            previous, hashlib.sha256(wheel.read_bytes()).hexdigest()
        )
    )
    with pytest.raises(ValueError, match="_clack digest"):
        _ = tap.render(ROOT, wheel, record)


def test_wheel_priority_is_independent_of_lock_order() -> None:
    def wheel(tags: str) -> tap.Wheel:
        return tap.Wheel(url=f"{PREFIX}example-1-{tags}.whl", hash="sha256:" + "0" * 64)

    tags = tap.Target("Linux", "aarch64", tap.ARM).tags()
    preferred = wheel("cp311-abi3-manylinux_2_17_aarch64")
    other = (
        wheel("cp39-abi3-manylinux2014_aarch64"),
        wheel("cp313-cp313t-manylinux2014_aarch64"),
    )
    for choices in ((*other, preferred), (preferred, *other)):
        package = tap.Package(name="example", version="1", wheels=choices)
        assert tap.select_wheel(package, tags) == preferred
    for choices in (
        (preferred, preferred),
        (wheel("cp313-cp313-manylinux2014_x86_64"),),
    ):
        package = tap.Package(name="example", version="1", wheels=choices)
        with pytest.raises(ValueError, match="wheel for example"):
            _ = tap.select_wheel(package, tags)


def test_runtime_markers_use_target_and_require_matching_lock() -> None:
    project = tap.Project(
        name="apple-health-ai-bridge", version="2.0.0", dependencies=("example>=1",)
    )
    root = tap.Package(
        name=project.name,
        version=project.version,
        dependencies=(tap.Dependency(name="example"),),
    )
    wheel = tap.Wheel(
        url=f"{PREFIX}example-1-py3-none-any.whl", hash="sha256:" + "a" * 64
    )
    package = tap.Package(
        name="example",
        version="1",
        wheels=(wheel,),
        dependencies=(
            tap.Dependency(name="native", marker="sys_platform == 'darwin'"),
        ),
    )
    linux = tap.Target("Linux", "aarch64", tap.ARM)
    assert tap.resources(project, [root, package], linux) == {"example": wheel}
    with pytest.raises(ValueError, match="locked package for native"):
        _ = tap.resources(
            project, [root, package], tap.Target("Darwin", "arm64", tap.MAC)
        )
    with pytest.raises(ValueError, match=r"uv\.lock does not match"):
        _ = tap.resources(
            project, [root.model_copy(update={"version": "1.0.0"}), package], linux
        )
