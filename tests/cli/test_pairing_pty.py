import errno
import json
import os
import pty
import subprocess
import sys
from pathlib import Path
from typing import cast

import pytest

from tests.cli.pairing_support import credentials, issue, page, prepare
from tests.cli.test_pairing_presentation import decode_terminal

# Give the backend three copies of the controlling terminal, as Node does.
# Keep the machine response separate from the terminal byte stream.
_CHILD = r"""
import os,sys,termios
from unittest.mock import Mock
from health_bridge import cli_setup_pairing, cli_ui
os.setsid()
import fcntl
fcntl.ioctl(3,termios.TIOCSCTTY,0)
termios.tcsetwinsize(3,(int(sys.argv[1]),int(sys.argv[2])))
os.dup2(3,4)
os.dup2(3,5)
cli_setup_pairing.route_verified=Mock(return_value=True)
raise SystemExit(cli_ui.main())
"""


def session(snapshot: str, method: str, columns: int, rows: int) -> tuple[bytes, str]:
    request = json.dumps(
        {
            "schema_version": 1,
            "operation": "pairing_present",
            "snapshot": snapshot,
            "method": method,
            "confirmed": True,
        }
    )
    master, slave = pty.openpty()
    try:
        with subprocess.Popen(
            [
                sys.executable,
                "-I",
                "-c",
                _CHILD.replace("os.setsid()", f"os.setsid(); os.dup2({slave},3)"),
                str(rows),
                str(columns),
            ],
            pass_fds=(slave,),
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env={**os.environ, "NO_COLOR": "1"},
        ) as child:
            os.close(slave)
            slave = -1
            assert child.stdin
            _ = child.stdin.write(request.encode())
            child.stdin.close()
            data = bytearray()
            while True:
                try:
                    chunk = os.read(master, 65536)
                except OSError as exc:
                    if exc.errno != errno.EIO:
                        raise
                    break
                if not chunk:
                    break
                data.extend(chunk)
            assert child.wait(timeout=8) == 0
            assert child.stdout
            assert child.stderr
            assert child.stderr.read() == b""
            return cast("bytes", child.stdout.read()), data.decode().replace("\r", "")
    finally:
        os.close(master)
        if slave >= 0:
            os.close(slave)


def test_resize_and_manual_are_the_same_private_invitation(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _ = prepare(tmp_path, monkeypatch)
    view = issue()
    link, code = credentials()
    before = page().stat()
    small, hidden = session(view.snapshot, "qr", 52, 24)
    assert not hidden
    fields = cast("dict[str,object]", json.loads(small)["result"])
    assert isinstance(fields["rows"], int)
    assert isinstance(fields["columns"], int)
    assert fields["state"] == "small"
    frame, display = session(view.snapshot, "qr", fields["columns"], fields["rows"])
    assert decode_terminal(display) == link
    manual, shown = session(view.snapshot, "manual", 80, 24)
    assert code in shown
    assert link not in shown
    assert code not in display
    for stream in (small, frame, manual):
        assert code.encode() not in stream
        assert link.encode() not in stream
        assert b"hbi_" not in stream
    assert os.path.samestat(before, page().stat())
    assert before.st_mtime_ns == page().stat().st_mtime_ns
