from __future__ import annotations

import json
import re
import sqlite3
from contextlib import closing, contextmanager
from http.client import HTTPConnection, RemoteDisconnected
from http.server import BaseHTTPRequestHandler, HTTPServer
from io import BytesIO
from subprocess import run
from threading import Thread
from typing import TYPE_CHECKING
from urllib.parse import urlsplit

import pytest
import segno

from health_bridge.contract import HealthBridgeBatchV1
from health_bridge.contract.receiver_capabilities import RECEIVER_CAPABILITIES
from health_bridge.queries.models import TimeseriesResult
from health_bridge.receiver.batch_acceptance import BatchAcceptanceCore
from health_bridge.receiver.pairing import pairing_invitation_from_deep_link
from health_bridge.receiver.server import MAX_BATCH_BYTES
from health_bridge.receiver.tokens import create_receiver_token
from tests.cli.test_dev_device_session_cli import PAIRING_URL_PATTERN
from tests.cli.test_setup_cli import SetupCliOutput
from tests.mcp.committed_read_support import JSON_OBJECT
from tests.mcp.test_mcp_server import ToolCallResponse
from tests.receiver.test_legacy_http_contract import (
    FIXTURE_PATH,
    LEGACY_TOKEN,
    HttpObservation,
    post_raw_batch,
    running_receiver,
)
from tests.receiver.test_pairing_redeem_server import (
    SYNTHETIC_DEVICE_CREDENTIAL,
    PairingCompletionResponse,
    redeem_body,
)
from tests.receiver.test_receiver_source_binding import with_source_key

if TYPE_CHECKING:
    from collections.abc import Generator
    from pathlib import Path

    from health_bridge.receiver.batch_acceptance import PreparedBatch
    from health_bridge.storage.models import IngestResult


@contextmanager
def _private_route(backend: int, prefix: str) -> Generator[int, None, None]:
    """Forward the external path once, losing the first committed batch reply."""
    lost = False

    class Proxy(BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            self._forward()

        def do_POST(self) -> None:
            self._forward()

        def _forward(self) -> None:
            nonlocal lost
            if not self.path.startswith(prefix + "/"):
                self.send_error(404)
                return
            path = self.path.removeprefix(prefix)
            body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
            with closing(HTTPConnection("127.0.0.1", backend, timeout=5)) as upstream:
                upstream.request(self.command, path, body, dict(self.headers.items()))
                response = upstream.getresponse()
                data = response.read()
                if path == "/v1/batches" and response.status == 202 and not lost:
                    lost = True
                    return
                self.send_response(response.status)
                for key in ("Content-Type", "Content-Length", "Cache-Control"):
                    if value := response.getheader(key):
                        self.send_header(key, value)
                self.end_headers()
                _ = self.wfile.write(data)

    with HTTPServer(("127.0.0.1", 0), Proxy) as proxy:
        thread = Thread(target=proxy.serve_forever, args=(0.02,))
        thread.start()
        try:
            yield proxy.server_port
        finally:
            proxy.shutdown()
            thread.join(timeout=5)
            assert not thread.is_alive()


def _request(
    port: int, url: str, *, body: bytes | None = None, authenticated: bool = False
) -> bytes:
    headers = {"Content-Type": "application/json"} if body else {}
    if authenticated:
        headers["Authorization"] = f"Bearer {SYNTHETIC_DEVICE_CREDENTIAL}"
    path = urlsplit(url).path
    with closing(HTTPConnection("127.0.0.1", port, timeout=5)) as client:
        client.request("POST" if body else "GET", path, body, headers)
        response = client.getresponse()
        assert response.status == (202 if path.endswith("/v1/batches") else 200)
        assert response.getheader("Content-Type") == "application/json"
        if path.endswith("/capabilities"):
            assert response.getheader("Cache-Control") == "no-store"
        return response.read()


def _assert_readback(db: Path, batch: HealthBridgeBatchV1) -> None:
    start, end = batch.export_window.start_time, batch.export_window.end_time
    cli = run(
        [
            "health-bridge",
            "query",
            "timeseries",
            "--db",
            str(db),
            "--types",
            "steps",
            "--start-time",
            start,
            "--end-time",
            end,
        ],
        capture_output=True,
        check=True,
        timeout=10,
    )
    request = {
        "jsonrpc": "2.0",
        "id": 1,
        "method": "tools/call",
        "params": {
            "name": "get_timeseries",
            "arguments": {
                "type_codes": ["steps"],
                "start_time": start,
                "end_time": end,
            },
        },
    }
    mcp = run(
        ["health-bridge", "mcp", "start", "--db", str(db)],
        input=json.dumps(request) + "\n",
        text=True,
        capture_output=True,
        check=True,
        timeout=10,
    )
    reply = ToolCallResponse.model_validate_json(mcp.stdout)
    result = TimeseriesResult.model_validate_json(cli.stdout)
    assert TimeseriesResult.model_validate_json(reply.result.content[0].text) == result
    [point] = result.points
    assert point.type_code == "steps"
    assert point.value == next(s.value for s in batch.samples if s.type_code == "steps")


@pytest.mark.parametrize("prefix", ["", "/team%2Fone/health%20bridge"])
@pytest.mark.parametrize("manual", [False, True], ids=["link", "code"])
def test_direct_setup_to_readback(tmp_path: Path, prefix: str, manual: bool) -> None:
    db, page = tmp_path / "bridge.sqlite", tmp_path / "pair.html"
    base = "https://receiver.healthbridge.internal:8443" + prefix
    url = base + "/v1/batches"
    setup = run(
        [
            "health-bridge",
            "setup",
            "--receiver-url",
            url,
            "--db",
            str(db),
            "--setup-page",
            str(page),
            "--json",
        ],
        capture_output=True,
        check=False,
        timeout=15,
    )
    assert setup.returncode == 0, setup.stderr
    manifest = SetupCliOutput.model_validate_json(setup.stdout)
    assert manifest.receiver_url == url
    assert manifest.receiver_health_url == base + "/health"
    assert "http://127.0.0.1:8765/health" in manifest.next_steps[1]
    html = page.read_text()
    link = re.search(PAIRING_URL_PATTERN, html)
    code = re.search(r"<code>([A-Z2-9-]+)</code>", html)
    assert link
    assert code
    assert f'href="{link[0]}"' in html
    qr = BytesIO()
    segno.make(link[0], error="m").save(
        qr, kind="svg", scale=8, xmldecl=False, omitsize=True
    )
    assert qr.getvalue().decode() in html
    assert f"<dd>{url}</dd>" in html
    invitation = pairing_invitation_from_deep_link(link[0])
    assert invitation.receiver_url == url
    assert invitation.redeem_url
    assert invitation.redeem_url == base + "/v1/pairing/redeem"
    redeem = (
        redeem_body(invitation_code=code[1])
        if manual
        else redeem_body(invitation_secret=invitation.invitation_secret)
    )
    batch = with_source_key(
        HealthBridgeBatchV1.model_validate_json(FIXTURE_PATH.read_bytes()),
        "apple_health.phone",
    )
    payload = batch.model_dump_json().encode()
    with running_receiver(db) as backend, _private_route(backend, prefix) as port:
        health = _request(port, manifest.receiver_health_url)
        assert JSON_OBJECT.validate_json(health)["status"] == "ok"
        completion = _request(port, invitation.redeem_url, body=redeem)
        paired = PairingCompletionResponse.model_validate_json(completion)
        assert paired.receiver_url == url
        capabilities = _request(port, base + "/v1/capabilities", authenticated=True)
        assert (
            JSON_OBJECT.validate_json(capabilities)
            == RECEIVER_CAPABILITIES.model_dump()
        )
        with pytest.raises(RemoteDisconnected):
            _ = _request(port, paired.receiver_url, body=payload, authenticated=True)
        retry = _request(port, paired.receiver_url, body=payload, authenticated=True)
        assert JSON_OBJECT.validate_json(retry)["status"] == "succeeded"
    with closing(sqlite3.connect(db)) as connection:
        assert connection.execute(
            "select count(*) from sync_runs where status='succeeded'"
        ).fetchone() == (2,)
        assert connection.execute("select count(*) from samples").fetchone() == (
            len(batch.samples),
        )
    _assert_readback(db, batch)


def test_direct_http_preserves_exact_five_megabyte_framing_boundary(
    tmp_path: Path,
) -> None:
    # Given
    db_path = tmp_path / "framing.sqlite"
    _ = create_receiver_token(db_path, label="framing", token=LEGACY_TOKEN)
    exact_limit_body = b" " * (MAX_BATCH_BYTES - 2) + b"{}"

    # When
    with running_receiver(db_path) as port:
        at_limit = post_raw_batch(port, LEGACY_TOKEN, exact_limit_body)
        with closing(HTTPConnection("127.0.0.1", port, timeout=5)) as connection:
            connection.request(
                "POST",
                "/v1/batches",
                body=b"",
                headers={
                    "Authorization": f"Bearer {LEGACY_TOKEN}",
                    "Content-Length": str(MAX_BATCH_BYTES + 1),
                    "Content-Type": "application/json",
                },
            )
            response = connection.getresponse()
            above_limit = HttpObservation(
                status=response.status,
                content_type=response.getheader("Content-Type"),
                content_length=response.getheader("Content-Length"),
                www_authenticate=response.getheader("WWW-Authenticate"),
                body=response.read(),
            )

    # Then
    assert at_limit == HttpObservation(
        status=422,
        content_type="application/json",
        content_length="64",
        www_authenticate=None,
        body=b'{"error":"payload does not match health_bridge.batch.v1 schema"}',
    )
    assert above_limit == HttpObservation(
        status=413,
        content_type="application/json",
        content_length="27",
        www_authenticate=None,
        body=b'{"error":"batch_too_large"}',
    )


def test_direct_http_preserves_exact_storage_failure_mapping(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    # Given
    db_path = tmp_path / "storage.sqlite"
    _ = create_receiver_token(db_path, label="storage", token=LEGACY_TOKEN)

    def fail_commit(
        _db_path: Path,
        _prepared: PreparedBatch,
        _source_name: str,
    ) -> IngestResult:
        message = "synthetic direct storage failure"
        raise sqlite3.OperationalError(message)

    monkeypatch.setattr(BatchAcceptanceCore, "commit", fail_commit)

    # When
    with running_receiver(db_path) as port:
        observed = post_raw_batch(port, LEGACY_TOKEN, FIXTURE_PATH.read_bytes())

    # Then
    assert observed == HttpObservation(
        status=500,
        content_type="application/json",
        content_length="39",
        www_authenticate=None,
        body=b'{"error":"records could not be stored"}',
    )
