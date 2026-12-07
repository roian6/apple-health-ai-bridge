import json
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
AUDIT_PATH = ROOT / "scripts/public-release-audit.py"
GROK_BOT_ICON = ROOT / "assets/clients/grok-bot.png"


def run_strict_audit(
    tmp_path: Path,
    candidate_content: str | bytes,
    *,
    candidate_path: str = "candidate.txt",
) -> subprocess.CompletedProcess[str]:
    git = shutil.which("git")
    assert git is not None
    script = tmp_path / "scripts/public-release-audit.py"
    script.parent.mkdir(parents=True)
    _ = shutil.copy2(AUDIT_PATH, script)
    candidate = tmp_path / candidate_path
    candidate.parent.mkdir(parents=True, exist_ok=True)
    if isinstance(candidate_content, bytes):
        _ = candidate.write_bytes(candidate_content)
    else:
        _ = candidate.write_text(candidate_content, encoding="utf-8")
    _ = subprocess.run([git, "init", "-q"], cwd=tmp_path, check=True)
    _ = subprocess.run(
        [git, "add", "scripts/public-release-audit.py", candidate_path],
        cwd=tmp_path,
        check=True,
    )
    return subprocess.run(
        [sys.executable, str(script), "--strict", "--max-marker-lines", "0"],
        cwd=tmp_path,
        check=False,
        text=True,
        capture_output=True,
    )


def test_strict_audit_allows_grok_bot_icon(tmp_path: Path) -> None:
    result = run_strict_audit(
        tmp_path,
        GROK_BOT_ICON.read_bytes(),
        candidate_path="assets/clients/grok-bot.png",
    )

    assert result.returncode == 0
    assert "unreviewed_binaryish_tracked_files=0" in result.stdout.splitlines()


@pytest.mark.parametrize(
    "candidate_path",
    ["assets/clients/other.png", "assets/brand/grok-bot.png"],
)
def test_strict_audit_rejects_grok_bot_icon_at_other_paths(
    tmp_path: Path,
    candidate_path: str,
) -> None:
    result = run_strict_audit(
        tmp_path, GROK_BOT_ICON.read_bytes(), candidate_path=candidate_path
    )

    assert result.returncode == 2
    lines = result.stdout.splitlines()
    assert "unreviewed_binaryish_tracked_files=1" in lines
    assert f"BINARYISH {json.dumps(str(Path(candidate_path)))}" in lines


def test_strict_audit_blocks_and_redacts_literal_device_credential(
    tmp_path: Path,
) -> None:
    credential = "hb_" + ("Z" * 48)

    result = run_strict_audit(tmp_path, f"device_credential={credential}\n")

    assert result.returncode == 3
    assert "literal-device-credential" in result.stdout
    assert credential not in result.stdout
    assert "[REDACTED local denylist match]" in result.stdout


def test_strict_audit_blocks_synthetic_prefix_extension(tmp_path: Path) -> None:
    placeholder = "hb_synthetic_" + ("Z" * 40)

    result = run_strict_audit(tmp_path, f"device_credential={placeholder}\n")

    assert result.returncode == 3
    assert "literal-device-credential" in result.stdout
    assert placeholder not in result.stdout


def test_strict_audit_allows_exact_official_mcp_registry_name(
    tmp_path: Path,
) -> None:
    registry_owner = "github.roian6"
    registry_name = f"io.{registry_owner}/health-bridge"

    result = run_strict_audit(
        tmp_path,
        f'{{"name":"{registry_name}"}}\n',
        candidate_path="server.json",
    )

    assert result.returncode == 0
    assert "strict_blockers=0" in result.stdout


def test_strict_audit_still_blocks_other_registry_like_names(
    tmp_path: Path,
) -> None:
    registry_owner = "github.someone-else"
    registry_name = f"io.{registry_owner}/health-bridge"

    result = run_strict_audit(
        tmp_path,
        f'{{"name":"{registry_name}"}}\n',
        candidate_path="server.json",
    )

    assert result.returncode == 3
    assert "non-neutral-bundle-literal" in result.stdout


@pytest.mark.parametrize(
    "candidate_path",
    [".github/CONTRIBUTING.md", ".github/SECURITY.md"],
)
def test_strict_audit_keeps_relocated_public_documents_in_scope(
    tmp_path: Path,
    candidate_path: str,
) -> None:
    # Given
    candidate_text = "dog" + "food"

    # When
    result = run_strict_audit(
        tmp_path,
        candidate_text,
        candidate_path=candidate_path,
    )

    # Then
    assert result.returncode == 3
    assert "private-dogfood-language" in result.stdout
