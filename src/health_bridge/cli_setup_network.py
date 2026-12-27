"""Private route facts for explicit setup. No discovery runs at import time."""

from __future__ import annotations

import hmac
import ipaddress
import os
import re
import selectors
import shutil
import sqlite3
import ssl
import subprocess  # nosec B404
import time
from contextlib import closing
from dataclasses import dataclass, field
from http import HTTPStatus
from http.client import HTTPConnection, HTTPException, HTTPSConnection
from pathlib import Path
from threading import Thread
from typing import Final, cast
from urllib.parse import unquote_to_bytes, urlsplit

from health_bridge.cli_installation import Installation, inspect_installation
from health_bridge.cli_setup import (
    IPV4_DIRECT_NETWORKS,
    IPV4_TAILSCALE_NETWORK,
    IPV6_DIRECT_NETWORKS,
    local_receiver_health_url,
    validate_receiver_route,
)
from health_bridge.cli_ui_protocol import strict_json
from health_bridge.receiver.doctor import read_listener
from health_bridge.receiver.invitations import receiver_endpoint_url
from health_bridge.receiver.pairing_setup_page import direct_qr_fits
from health_bridge.receiver.service_generation import (
    PROBE_HEADER,
    ListenerKey,
    ListenerPendingError,
)
from health_bridge.storage._query_database import DatabaseReadError

_MAX_OUTPUT: Final = 2_097_152
_MAX_BODY: Final = 4096
_MAX_NAME: Final = 253
_TIMEOUT: Final = 3.0
_SKIP = re.compile(
    (
        r"^(?:lo[0-9]*$|docker|veth|virbr|br-|br[0-9]|bridge|vmnet|vbox|podman|cni|"
        r"tailscale|awdl|llw|wg|tun|utun|tap|ppp|zt|vpn|ipsec|ham|vxlan|flannel)"
    ),
    re.IGNORECASE,
)


@dataclass(frozen=True, slots=True)
class CommandOutput:
    code: int
    stdout: bytes = field(repr=False)
    stderr: bytes = field(repr=False)
    timed_out: bool = False


def local_command(
    argv: list[str], *, timeout: float = 5.0, user_bus: bool = False
) -> CommandOutput:
    """Run fixed local tool arguments with bounded pipes and no terminal input."""
    env = {key: os.environ[key] for key in ("PATH", "HOME") if key in os.environ}
    if user_bus:
        env["XDG_RUNTIME_DIR"] = f"/run/user/{os.getuid()}"
    env["LC_ALL"] = "C"
    deadline = time.monotonic() + timeout
    out, err = bytearray(), bytearray()
    with (
        subprocess.Popen(  # noqa: S603  # nosec B603
            argv,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        ) as process,
        selectors.DefaultSelector() as selector,
    ):
        try:
            if process.stdout is None or process.stderr is None:
                raise OSError
            _ = selector.register(process.stdout, selectors.EVENT_READ)
            _ = selector.register(process.stderr, selectors.EVENT_READ)
            while selector.get_map():
                left = deadline - time.monotonic()
                if left <= 0:
                    return CommandOutput(-1, bytes(out), bytes(err), timed_out=True)
                for key, _events in selector.select(left):
                    chunk = os.read(key.fd, 16384)
                    if not chunk:
                        _ = selector.unregister(key.fd)
                    else:
                        (out if key.fd == process.stdout.fileno() else err).extend(
                            chunk
                        )
                        if len(out) + len(err) > _MAX_OUTPUT:
                            raise ValueError
            code = process.wait(timeout=max(0, deadline - time.monotonic()))
        except (TimeoutError, subprocess.TimeoutExpired):
            return CommandOutput(-1, bytes(out), bytes(err), timed_out=True)
        finally:
            if process.poll() is None:
                process.kill()
    return CommandOutput(code, bytes(out), bytes(err))


def as_object(value: object) -> dict[str, object]:
    if not isinstance(value, dict):
        raise ValueError  # noqa: TRY004
    return cast("dict[str, object]", value)


def _items(value: object) -> list[object]:
    return cast("list[object]", value) if isinstance(value, list) else []


@dataclass(frozen=True, order=True, slots=True)
class Interface:
    name: str
    address: str


def _candidate(name: str, raw: object) -> Interface | None:
    if (
        not re.fullmatch(r"[A-Za-z0-9_.-]+", name)
        or _SKIP.match(name)
        or not isinstance(raw, str)
    ):
        return None
    try:
        address = ipaddress.ip_address(raw)
    except ValueError:
        return None
    networks = (
        IPV4_DIRECT_NETWORKS
        if isinstance(address, ipaddress.IPv4Address)
        else IPV6_DIRECT_NETWORKS
    )
    if (
        address.is_link_local
        or address in IPV4_TAILSCALE_NETWORK
        or "%" in raw
        or not any(address in network for network in networks)
    ):
        return None
    return Interface(name, str(address))


def _ip_interfaces(data: bytes) -> set[Interface]:
    result: set[Interface] = set()
    for item in _items(strict_json(data)):
        interface = as_object(item)
        name = interface.get("ifname")
        flags = _items(interface.get("flags"))
        if (
            not isinstance(name, str)
            or "UP" not in flags
            or "POINTOPOINT" in flags
            or "LOOPBACK" in flags
            or interface.get("operstate") == "DOWN"
        ):
            continue
        for raw in _items(interface.get("addr_info")):
            info = as_object(raw)
            candidate = _candidate(name, info.get("local"))
            if candidate and not any(
                info.get(k) for k in ("tentative", "deprecated", "dadfailed")
            ):
                result.add(candidate)
    return result


def _ifconfig_interfaces(data: bytes) -> set[Interface]:
    result: set[Interface] = set()
    name = ""
    for line in data.decode().splitlines():
        if line and not line[0].isspace():
            name = (
                line.split(":", 1)[0]
                if re.search(r"\bUP\b", line) and "POINTOPOINT" not in line
                else ""
            )
        if match := re.match(r"\s+inet6?\s+(\S+)", line):
            candidate = _candidate(name, match[1])
            if candidate:
                result.add(candidate)
    return result


def lan_interfaces() -> tuple[Interface, ...]:
    """Return choices, never a selected interface or an implicit wildcard."""
    for tool, args, parse in (
        ("ip", ["-j", "address", "show"], _ip_interfaces),
        ("ifconfig", [], _ifconfig_interfaces),
    ):
        path = shutil.which(tool)
        if path is None or not Path(path).is_absolute():
            continue
        try:
            result = local_command([path, *args])
            if result.code == 0:
                return tuple(sorted(parse(result.stdout)))
        except (OSError, ValueError, RecursionError):
            continue
    return ()


def wifi_interfaces() -> tuple[Interface, ...]:
    """The guided receiver binds IPv4. Keep broader route validation separate."""
    return tuple(
        item
        for item in lan_interfaces()
        if isinstance(ipaddress.ip_address(item.address), ipaddress.IPv4Address)
    )


@dataclass(frozen=True, slots=True)
class PrivateRoute:
    upload: str
    health: str
    capabilities: str
    redeem: str
    local_health: str


def _validate_lan(host: str, bind: str, interfaces: tuple[Interface, ...]) -> None:
    local = ipaddress.ip_address(bind)
    choices = {i.address for i in interfaces if _candidate(i.name, i.address) == i}
    if host.endswith(".local"):
        if str(local) not in choices:
            raise ValueError
        return
    address = ipaddress.ip_address(host)
    if (
        str(address) not in choices
        or address.version != local.version
        or (address != local and not local.is_unspecified)
    ):
        raise ValueError


class PairingCapacityError(ValueError):
    """The mounted endpoints exceed the capacity of a Direct invitation QR."""


def private_route(
    receiver_url: str,
    receiver_host: str,
    receiver_port: int,
    *,
    interfaces: tuple[Interface, ...] = (),
) -> PrivateRoute:
    """Derive all endpoints once, preserving the complete validated mount."""
    parsed = validate_receiver_route(receiver_url, receiver_host, receiver_port)
    host = parsed.hostname or ""
    bind = ipaddress.ip_address(receiver_host)
    decoded = unquote_to_bytes(parsed.path)
    if (
        type(receiver_port) is not int
        or "%" in receiver_host
        or not receiver_url.isascii()
        or any(ch.isspace() or not ch.isprintable() for ch in receiver_url)
        or any(ch in receiver_url for ch in ("?", "#", "\\"))
        or "%" in parsed.netloc
        or re.search(r"%(?![a-fA-F0-9]{2})", parsed.path)
        or re.search(rb"[\x00-\x1f\x7f\\]", decoded)
        or parsed.netloc.endswith(":")
        or any(part in {b"", b".", b".."} for part in decoded.split(b"/")[1:])
    ):
        raise ValueError
    if ":" in host:
        address = ipaddress.IPv6Address(host)
        if address.ipv4_mapped or not re.fullmatch(
            r"\[[\da-fA-F:]+\](?::\d+)?", parsed.netloc
        ):
            raise ValueError
    elif not valid_dns_name(host):
        raise ValueError
    if parsed.scheme == "http":
        _validate_lan(host, receiver_host, interfaces)
    elif not bind.is_loopback:
        raise ValueError
    redeem = receiver_endpoint_url(receiver_url, "/v1/pairing/redeem")
    if parsed.scheme == "https" and not direct_qr_fits(receiver_url, redeem):
        raise PairingCapacityError
    return PrivateRoute(
        receiver_url,
        receiver_endpoint_url(receiver_url, "/health"),
        receiver_endpoint_url(receiver_url, "/v1/capabilities"),
        redeem,
        local_receiver_health_url(receiver_host, receiver_port),
    )


def valid_dns_name(name: str) -> bool:
    return len(name) <= _MAX_NAME and all(
        re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label)
        for label in name.split(".")
    )


def _get(
    url: str, proof: tuple[str, str] | None = None
) -> tuple[int, dict[str, object]]:
    parsed = urlsplit(url)
    host = parsed.hostname or ""
    conn = (
        HTTPSConnection(
            host, parsed.port, timeout=_TIMEOUT, context=ssl.create_default_context()
        )
        if parsed.scheme == "https"
        else HTTPConnection(host, parsed.port, timeout=_TIMEOUT)
    )
    with closing(conn):
        headers = {"Accept": "application/json"}
        if proof:
            headers[PROBE_HEADER] = proof[0]
        conn.request("GET", parsed.path, headers=headers)
        with closing(conn.getresponse()) as response:
            if proof and not hmac.compare_digest(
                proof[1].encode(), (response.getheader(PROBE_HEADER) or "").encode()
            ):
                raise ValueError
            media = response.getheader("Content-Type", "") or ""
            size = response.getheader("Content-Length")
            if (
                not re.fullmatch(
                    r"application/json(?:;\s*charset=utf-8)?", media, re.IGNORECASE
                )
                or response.getheader("Content-Encoding") not in {None, "identity"}
                or (
                    size is not None and (not size.isdecimal() or int(size) > _MAX_BODY)
                )
            ):
                raise ValueError
            body = response.read(_MAX_BODY + 1)
            if len(body) > _MAX_BODY or (size is not None and len(body) != int(size)):
                raise ValueError
            return response.status, as_object(strict_json(body))


def _check(
    url: str, *, capabilities: bool = False, proof: tuple[str, str] | None = None
) -> bool:
    # Bound total time including DNS, TLS and slow response streams.
    matches = False

    def check() -> None:
        nonlocal matches
        try:
            status, payload = _get(url, proof) if proof else _get(url)
            if capabilities:
                matches = status == HTTPStatus.UNAUTHORIZED and payload == {
                    "error": "unauthorized"
                }
            else:
                matches = (
                    status == HTTPStatus.OK
                    and payload.get("status") == "ok"
                    and payload.get("service") == "health-bridge-receiver"
                )
        except (HTTPException, OSError, ValueError, RecursionError):
            return

    worker = Thread(target=check, daemon=True)
    worker.start()
    worker.join(_TIMEOUT)
    return not worker.is_alive() and matches


@dataclass(frozen=True, slots=True)
class RouteChecks:
    local_health: bool
    route_health: bool
    capabilities: bool
    phone_verified: bool = False


def check_local_receiver(host: str, port: int) -> bool:
    return _check(local_receiver_health_url(host, port))


def _await_listener(db: Path) -> ListenerKey:
    # Diagnostics can defer the first commit under contention even after an
    # upload succeeds. Release every read transaction between attempts and
    # bound the wait to a few diagnostic flush intervals.
    deadline = time.monotonic() + 1.0
    delay = 0.025
    while True:
        try:
            return read_listener(db)
        except (ListenerPendingError, DatabaseReadError) as exc:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or (
                isinstance(exc, DatabaseReadError) and exc.reason != "busy"
            ):
                raise
            time.sleep(min(delay, remaining))
            delay = min(0.2, delay * 2)


def check_installation_listener(record: Installation | None, port: int) -> bool:
    """Bind one fresh local challenge to the saved database across the HTTP wait."""
    if not record or (
        record.transport == "direct"
        and (not record.receiving or record.receiving.stopped)
    ):
        return False
    try:
        db = Path(record.db_identity.path)
        host = record.receiving.host if record.receiving else "127.0.0.1"
        if inspect_installation().installation != record:
            return False
        key = _await_listener(db)
        if (key.device, key.inode) != (
            record.db_identity.device,
            record.db_identity.inode,
        ):
            return False
        proof = key.challenge(host, port)
        return (
            _check(local_receiver_health_url(host, port), proof=proof)
            and read_listener(db) == key
            and inspect_installation().installation == record
        )
    except (ValueError, OSError, RuntimeError, sqlite3.Error):
        return False


def probe_route(
    route: PrivateRoute, *, verify_capabilities: bool = True
) -> RouteChecks:
    """Explicit setup only. The unauthenticated capabilities check records a 401."""
    local = _check(route.local_health)
    advertised = local and _check(route.health)
    return RouteChecks(
        local,
        advertised,
        verify_capabilities
        and advertised
        and _check(route.capabilities, capabilities=True),
    )
