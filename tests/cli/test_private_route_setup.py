import io
import json
import ssl
from pathlib import Path
from typing import final

import pytest

from health_bridge import cli_setup_network as network
from health_bridge.cli_setup_network import (
    Interface,
    RouteChecks,
    lan_interfaces,
    private_route,
    probe_route,
)
from health_bridge.cli_ui import exchange

BASE = "https://receiver.internal:9443/team/bridge"
UPLOAD = BASE + "/v1/batches"
LOOPBACK = "127.0.0.1"
LAN = ".".join(("192", "168", "50", "9"))  # noqa: FLY002
OK = b'{"status":"ok","service":"health-bridge-receiver"}'
UNAUTHORIZED = b'{"error":"unauthorized"}'


def test_proxy_keeps_every_endpoint_and_strips_only_at_backend() -> None:
    route = private_route(UPLOAD, LOOPBACK, 8765)
    assert route.upload == UPLOAD
    assert route.health == BASE + "/health"
    assert route.capabilities == BASE + "/v1/capabilities"
    assert route.redeem == BASE + "/v1/pairing/redeem"
    assert route.local_health == "http://127.0.0.1:8765/health"
    encoded = "https://receiver.internal:9443/team%2Fone/health%20bridge"
    assert (
        private_route(encoded + "/v1/batches", LOOPBACK, 8765).health
        == encoded + "/health"
    )
    ipv6 = private_route("https://[fd00::8]:8080/prefix/v1/batches", "::1", 9876)
    assert ipv6.local_health == "http://[::1]:9876/health"
    assert ipv6.health == "https://[fd00::8]:8080/prefix/health"


@pytest.mark.parametrize(
    "url",
    [
        UPLOAD.replace("://", "://synthetic@"),
        UPLOAD + "?",
        UPLOAD + "#bad",
        UPLOAD + "?x=y",
        "https://receiver.invalid/v1/batches",
        "https://example.com/v1/batches",
        "https://127.1/v1/batches",
        "https://[::1]/v1/batches",
        "https://[::ffff:127.0.0.1]/v1/batches",
        "https://[fd00::8]suffix/v1/batches",
        "https://fd00::8:443/v1/batches",
        "https://receiver.internal:0/v1/batches",
        "https://receiver.internal:65536/v1/batches",
        "https://receiver.internal:/v1/batches",
        "https://receiver.internal/../v1/batches",
        BASE + "/upload",
        "http://receiver.local:8765/prefix/v1/batches",
    ],
)
def test_invalid_endpoint_is_never_normalized_to_root(url: str) -> None:
    with pytest.raises(ValueError, match=r".*"):
        _ = private_route(url, LOOPBACK, 8765)


def test_lan_requires_explicit_matching_bind_and_inventory() -> None:
    url = f"http://{LAN}:8765/v1/batches"
    choices = (Interface("en0", LAN), Interface("en1", "fd00::9"))
    for bind, port, inventory in [
        (LOOPBACK, 8765, choices),
        ("fd00::9", 8765, choices),
        (LAN, 8766, choices),
        (LAN, 8765, ()),
        ("::", 8765, choices),
    ]:
        with pytest.raises(ValueError, match=r".*"):
            _ = private_route(url, bind, port, interfaces=inventory)
    assert (
        private_route(url, LAN, 8765, interfaces=choices).health
        == f"http://{LAN}:8765/health"
    )
    wildcard = "0.0.0.0"  # noqa: S104 - explicit synthetic wildcard
    assert (
        private_route(url, wildcard, 8765, interfaces=choices).local_health
        == "http://127.0.0.1:8765/health"
    )
    ipv6 = private_route(
        "http://[fd00::9]:8765/v1/batches", "fd00::9", 8765, interfaces=choices
    )
    assert ipv6.local_health == "http://[fd00::9]:8765/health"


def test_interfaces_offer_only_explicit_lan_choices(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv("PATH", str(tmp_path))
    assert lan_interfaces() == ()
    ip = tmp_path / "ip"

    def inventory(names: list[str]) -> None:
        payload = json.dumps(
            [
                {
                    "ifname": n,
                    "flags": ["UP"],
                    "addr_info": [{"local": LAN}, {"local": "::1"}],
                }
                for n in names
            ]
        )
        _ = ip.write_text(f"#!/bin/sh\necho '{payload}'\n")
        ip.chmod(0o700)

    inventory(
        ["docker0", "tailscale0", "br-test", "veth42", "wg0", "utun9", "lo", "en0"]
    )
    assert lan_interfaces() == (Interface("en0", LAN),)
    inventory(["en1", "en0"])
    assert lan_interfaces() == (Interface("en0", LAN), Interface("en1", LAN))
    ip.unlink()
    tool = tmp_path / "ifconfig"
    _ = tool.write_text(
        """#!/bin/sh
echo 'en0: flags=<UP>
 inet6 fd00::a prefixlen 64
utun0: flags=<UP>
 inet6 fd00::b'
"""
    )
    tool.chmod(0o700)
    assert lan_interfaces() == (Interface("en0", "fd00::a"),)


@pytest.mark.parametrize("dual_stack", [True, False])
def test_wifi_picker_excludes_ipv6_without_disabling_private_routes(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, *, dual_stack: bool
) -> None:
    tmp_path.chmod(0o700)
    monkeypatch.setenv("PATH", str(tmp_path))
    tool = tmp_path / "ifconfig"
    addresses = " inet6 fd00::a prefixlen 64"
    if dual_stack:
        addresses += f"\n inet {LAN}"
    _ = tool.write_text(f"#!/bin/sh\necho 'en0: flags=<UP>\n{addresses}'\n")
    tool.chmod(0o700)
    assert Interface("en0", "fd00::a") in lan_interfaces()

    code, output = exchange(
        io.BytesIO(b'{"schema_version":1,"operation":"lan_interfaces"}')
    )
    assert code == 0
    expected = [{"name": "en0", "address": LAN}] if dual_stack else []
    assert json.loads(output)["result"] == {"interfaces": expected}

    explicit = {
        "operation": "route_validate",
        "schema_version": 1,
        "receiver_host": "fd00::a",
        "receiver_url": "http://[fd00::a]:8765/v1/batches",
        "receiver_port": 8765,
    }
    code, output = exchange(io.BytesIO(json.dumps(explicit).encode()))
    assert code == 0
    assert json.loads(output)["result"]["state"] == "validated"


@final
class Reply:
    def __init__(
        self, status: int, body: bytes, media: str = "application/json"
    ) -> None:
        self.status = status
        self.body = body
        self.media = media

    def getheader(self, name: str, default: str | None = None) -> str | None:
        return self.media if name == "Content-Type" else default

    def read(self, amount: int) -> bytes:
        assert amount == 4097
        return self.body[:amount]

    def close(self) -> None:
        pass


def fake_http(
    monkeypatch: pytest.MonkeyPatch, replies: list[Reply | OSError]
) -> list[tuple[str, int, str]]:
    calls: list[tuple[str, int, str]] = []

    @final
    class Connection:
        def __init__(
            self,
            host: str,
            port: int,
            *,
            timeout: float,
            context: ssl.SSLContext | None = None,
        ) -> None:
            self.host = host
            self.port = port
            assert 0 < timeout <= 5
            if host != LOOPBACK:
                assert context is not None
                assert context.check_hostname
                assert context.verify_mode == ssl.CERT_REQUIRED

        def request(self, method: str, path: str, *, headers: dict[str, str]) -> None:
            assert method == "GET"
            assert headers == {"Accept": "application/json"}
            calls.append((self.host, self.port, path))

        def getresponse(self) -> Reply:
            reply = replies.pop(0)
            if isinstance(reply, OSError):
                raise reply
            return reply

        def close(self) -> None:
            pass

    monkeypatch.setattr(network, "HTTPConnection", Connection)
    monkeypatch.setattr(network, "HTTPSConnection", Connection)
    return calls


def test_probe_never_retries_at_root_or_claims_phone_reachability(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    route = private_route(UPLOAD, LOOPBACK, 8765)
    expected = [
        (LOOPBACK, 8765, "/health"),
        ("receiver.internal", 9443, "/team/bridge/health"),
        ("receiver.internal", 9443, "/team/bridge/v1/capabilities"),
    ]
    calls = fake_http(
        monkeypatch, [Reply(200, OK), Reply(200, OK), Reply(401, UNAUTHORIZED)] * 2
    )
    for number in (1, 2):
        assert probe_route(route) == RouteChecks(
            local_health=True,
            route_health=True,
            capabilities=True,
            phone_verified=False,
        )
        assert calls == expected * number


@pytest.mark.parametrize(
    "failure",
    [
        Reply(302, OK),
        Reply(200, OK, "text/html"),
        Reply(200, b"<html>"),
        Reply(200, b"{}"),
        Reply(200, OK + b" " * 4097),
        Reply(200, OK.replace(b"receiver", b"other")),
        Reply(200, b'{"status":"no",' + OK[1:]),
        Reply(200, OK.replace(b"ok", b"error")),
        TimeoutError(),
        ssl.SSLCertVerificationError(),
    ],
)
def test_probe_fails_closed_before_capabilities(
    monkeypatch: pytest.MonkeyPatch, failure: Reply | OSError
) -> None:
    calls = fake_http(monkeypatch, [Reply(200, OK), failure])
    assert probe_route(private_route(UPLOAD, LOOPBACK, 8765)) == RouteChecks(
        local_health=True, route_health=False, capabilities=False
    )
    assert len(calls) == 2


def test_probe_requires_explicit_confirmation_and_exact_unauthorized(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    calls = fake_http(monkeypatch, [Reply(200, OK), Reply(200, OK), Reply(401, b"{}")])
    data = {
        "operation": "route_probe",
        "schema_version": 1,
        "receiver_host": LOOPBACK,
        "receiver_url": UPLOAD,
        "receiver_port": 8765,
    }
    assert exchange(io.BytesIO(json.dumps(data).encode()))[0] == 2
    data["confirmed"] = False
    assert b"declined" in exchange(io.BytesIO(json.dumps(data).encode()))[1]
    assert not calls
    data["confirmed"] = True
    code, output = exchange(io.BytesIO(json.dumps(data).encode()))
    assert code == 0
    assert json.loads(output)["result"] == {
        "local_health": True,
        "route_health": True,
        "capabilities": False,
        "phone_verified": False,
    }
