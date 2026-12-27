import json
import os
from pathlib import Path
from unittest.mock import Mock

import pytest
import zxingcpp

from health_bridge import cli_setup_pairing as setup
from health_bridge.cli_ui_protocol import Presentation
from health_bridge.receiver.pairing_setup_page import terminal_qr
from tests.cli.pairing_support import credentials, issue, observe, page, prepare
from tests.cli.test_setup_preflight import rpc


@pytest.mark.parametrize(
    "variable", ["SSH_CLIENT", "SSH_CONNECTION", "SSH_TTY", "STY", "TMUX", "ZELLIJ"]
)
def test_never_open_remote_or_multiplexed(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, variable: str
) -> None:
    _ = prepare(tmp_path, monkeypatch)
    monkeypatch.setenv("DISPLAY", ":1")
    monkeypatch.setenv(variable, "synthetic")
    run = Mock()
    monkeypatch.setattr("subprocess.run", run)
    view = issue()
    assert not view.desktop
    response = setup.pairing(
        Presentation(snapshot=view.snapshot, confirmed=True, method="open")
    )
    assert response.state == "open_failed"
    run.assert_not_called()


def test_reopen_preserves_bytes_and_identity(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _ = prepare(tmp_path, monkeypatch)
    first = issue()
    path = page()
    info = path.stat()
    opener = Mock(return_value=True)
    monkeypatch.setattr(setup, "_open_page", opener)
    for _ in range(2):
        assert (
            setup.pairing(
                Presentation(snapshot=first.snapshot, confirmed=True, method="open")
            ).state
            == "shown"
        )
    opener.assert_called_with(path)
    assert opener.call_count == 2
    assert os.path.samestat(info, path.stat())
    assert info.st_mtime_ns == path.stat().st_mtime_ns
    _ = path.write_text("changed")
    assert (
        setup.pairing(
            Presentation(snapshot=first.snapshot, confirmed=True, method="open")
        ).state
        == "conflict"
    )
    assert opener.call_count == 2


def test_no_machine_reveal(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    _ = prepare(tmp_path, monkeypatch)
    first = issue()
    link, code = credentials()
    monkeypatch.setattr(setup, "trusted_terminal", lambda: False)
    for method in ("manual", "qr", "open"):
        status, frame = rpc(
            "pairing_present", snapshot=first.snapshot, method=method, confirmed=True
        )
        assert status == 0
        assert json.loads(frame)["result"]["state"] == "conflict"
        assert code.encode() not in frame
        assert link.encode() not in frame
    assert (
        rpc("pairing_present", snapshot=first.snapshot, method="manual", confirmed=1)[0]
        == 2
    )
    assert observe().state == "pending"
    _, frame = rpc("pairing_observe")
    for secret in (link, code, str(page()), "hbi_"):
        assert secret.encode() not in frame


def decode_terminal(symbol: str) -> str:
    rows: list[bytes] = []
    for line in symbol.splitlines():
        modules = [" ▄▀█".index(c) for c in line[1:]]
        for mask in (2, 1):
            pixels = bytes(
                0 if value & mask else 255 for value in modules for _ in range(4)
            )
            rows.extend([pixels] * 4)
    bitmap = memoryview(b"".join(rows)).cast("B", (len(rows), len(rows[0])))
    decoded = zxingcpp.read_barcode(bitmap)
    assert decoded is not None
    return decoded.text


def test_terminal_qr_decodes_exact_invitation(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _ = prepare(tmp_path, monkeypatch)
    assert issue().state == "pending"
    link, _code = credentials()
    output, width, height = terminal_qr(link, color=False)
    assert width == len(output.splitlines()[0]) + 1
    assert height == len(output.splitlines()) + 5
    assert decode_terminal(output) == link
    assert all(
        line.startswith("   ") and line.endswith("  ") for line in output.splitlines()
    )
    color, columns, rows = terminal_qr(link, color=True)
    assert (columns, rows) == (width, height)
    assert (
        decode_terminal(color.replace("\x1b[30;47m", "").replace("\x1b[0m", "")) == link
    )
