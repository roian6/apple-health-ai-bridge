import io
import json
import os
import subprocess
import sys
from typing import TYPE_CHECKING, cast

import pytest

from health_bridge import __version__, cli_ui
from health_bridge.cli_ui_protocol import MAX_INPUT, MAX_OUTPUT, Operation, response

if TYPE_CHECKING:
    from pathlib import Path

CAPABILITIES = b'{"schema_version":1,"operation":"capabilities"}'


@pytest.mark.parametrize(
    "data",
    [
        b"",
        b"[]",
        b'{"schema_version":1,"operation":"doctor","db":"relative"}',
        b'{"schema_version":1,"operation":"doctor","db":null}',
        b'{"schema_version":1,"operation":"doctor","db":"/a","extra":true}',
        b'{"schema_version":1,"operation":"computer_readiness","db":"/a"}',
        b"\xff",
        b"{" * 5000,
        CAPABILITIES * 2,
        CAPABILITIES.ljust(MAX_INPUT + 1),
        CAPABILITIES.replace(b"capabilities", b"setup"),
        CAPABILITIES.replace(b"}", b',"operation":"capabilities"}'),
        CAPABILITIES.replace(b"}", b',"extra":"private"}'),
        *(
            CAPABILITIES.replace(b":1", b":" + number)
            for number in (
                b"0",
                b"2",
                b"1.0",
                b"true",
                b"1e400",
                b"NaN",
                b"Infinity",
                b"-Infinity",
            )
        ),
    ],
)
def test_invalid_frame_is_rejected_without_echo(data: bytes) -> None:
    source = io.BytesIO(data)
    assert cli_ui.exchange(source) == (
        2,
        b'{"schema_version":1,"operation":null,"error":"invalid_request"}',
    )
    assert source.tell() <= MAX_INPUT + 1


def test_exact_limit_returns_installed_capabilities() -> None:
    code, payload = cli_ui.exchange(io.BytesIO(CAPABILITIES.ljust(MAX_INPUT)))
    assert code == 0
    assert json.loads(payload) == {
        "schema_version": 1,
        "operation": "capabilities",
        "result": {
            "version": __version__,
            "revision": 1,
            "operations": [
                "capabilities",
                "computer_readiness",
                "doctor",
                "lan_interfaces",
                "route_validate",
                "route_probe",
                "tailscale_preflight",
                "tailscale_activate",
                "tailscale_rollback",
                "service_control",
                "service_logs",
                "receiving_status",
                "receiving_plan",
                "receiving_prepare",
                "pairing_observe",
                "pairing_prepare",
                "pairing_renew",
                "pairing_present",
                "pairing_finish",
                "helper_check",
                "helper_install",
                "cloud_plan",
                "cloud_prepare",
                "devices",
                "remove_device",
                "client_plan",
                "client_apply",
                "maintenance_plan",
                "maintenance_apply",
            ],
        },
    }


def test_single_isolated_request_leaves_no_state(tmp_path: "Path") -> None:
    result = subprocess.run(
        [sys.executable, "-I", "-B", "-m", "health_bridge.cli_ui"],
        cwd=tmp_path,
        input=b'{"schema_version":1,"operation":"computer_readiness"}',
        env={"HOME": str(tmp_path), "SSH_CONNECTION": "private", "PATH": ""},
        capture_output=True,
        check=True,
        timeout=5,
    )
    assert result.stderr == b""
    assert json.loads(result.stdout) == {
        "schema_version": 1,
        "operation": "computer_readiness",
        "result": {
            "host": {"darwin": "macOS", "linux": "Linux"}.get(sys.platform, "Other"),
            "tty": False,
            "installation": "fresh",
            "ssh": True,
            "python": f"{sys.version_info.major}.{sys.version_info.minor}",
        },
    }
    assert not list(tmp_path.iterdir())


@pytest.mark.parametrize(
    ("error", "status", "kind"),
    [
        (OSError, 1, "unavailable"),
        (KeyboardInterrupt, 130, "cancelled"),
        (cli_ui.TerminatedError, 143, "terminated"),
    ],
)
def test_observation_failure_is_normalized(
    monkeypatch: pytest.MonkeyPatch, error: type[BaseException], status: int, kind: str
) -> None:
    def fail(_: Operation) -> None:
        raise error

    monkeypatch.setattr(cli_ui, "observe", fail)
    code, payload = cli_ui.exchange(io.BytesIO(CAPABILITIES))
    assert code == status
    assert cast("object", json.loads(payload)) == {
        "schema_version": 1,
        "operation": "capabilities",
        "error": kind,
    }


def test_output_limits_and_exclusive_payload() -> None:
    operation = Operation.CAPABILITIES
    invalid: list[tuple[int, dict[str, object] | None]] = [
        (0, None),
        (1, {}),
        (42, None),
    ]
    for code, result in invalid:
        with pytest.raises(ValueError, match=r"^$"):
            _ = response(operation, code, result)
    with pytest.raises(ValueError, match=r"^$"):
        _ = response(operation, 0, {"value": "é" * (MAX_OUTPUT // 2)})
    with pytest.raises(ValueError, match="Out of range"):
        _ = response(operation, 0, {"value": float("nan")})


BACKEND = [sys.executable, "-I", "-B", "-m", "health_bridge.cli_ui"]


@pytest.mark.parametrize(
    ("redirect", "status"), [("0<&-", 1), ("1>&-", 1), ("2>&-", 0)]
)
def test_closed_backend_descriptor(redirect: str, status: int) -> None:
    result = subprocess.run(
        ["/bin/sh", "-c", f'exec "$@" {redirect}', "sh", *BACKEND],
        input=CAPABILITIES,
        capture_output=True,
        timeout=10,
        check=False,
    )
    assert result.returncode == status
    assert result.stderr == b""
    if redirect == "0<&-":
        assert result.stdout == response(None, 1)
    elif redirect == "1>&-":
        assert result.stdout == b""
    else:
        assert result.stdout == cli_ui.exchange(io.BytesIO(CAPABILITIES))[1]


def test_closed_input_stream_has_one_unavailable_frame() -> None:
    stream = io.BytesIO(CAPABILITIES)
    stream.close()
    assert cli_ui.exchange(stream) == (1, response(None, 1))


def test_backend_reader_gone_before_response() -> None:
    reader, writer = os.pipe()
    os.close(reader)
    with os.fdopen(writer, "wb") as output:
        result = subprocess.run(
            BACKEND,
            input=CAPABILITIES,
            stdout=output,
            stderr=subprocess.PIPE,
            timeout=10,
            check=False,
        )
    assert result.returncode == 1
    assert result.stderr == b""
