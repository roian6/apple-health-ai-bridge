"""Read-only Tailscale Serve discovery and bounded CLI diagnostics."""

import hashlib
import json
import os
import re
import shutil
import stat
import sys
from dataclasses import dataclass, field, replace
from enum import StrEnum
from pathlib import Path
from typing import Final, cast
from urllib.parse import urlsplit

from health_bridge.cli_installation import config_directory, present
from health_bridge.cli_setup import MAX_RECEIVER_PORT
from health_bridge.cli_setup_network import as_object, local_command, valid_dns_name
from health_bridge.cli_ui_protocol import strict_json
from health_bridge.private_files import PRIVATE_FILE_MODE
from health_bridge.storage._database_lock_files import require_path_identity

RECEIPT: Final = "serve-listener.receipt"
REMOVING: Final = "serve-off.pending"
_RECEIPT_LIMIT: Final = 320
HTTPS_PORT: Final = 8443
PORT: Final = str(HTTPS_PORT)
_MAC_CLI: Final = Path("/Applications/Tailscale.app/Contents/MacOS/Tailscale")
_ADMIN = (
    "Ask an administrator to open Tailscale Admin → DNS → MagicDNS → HTTPS "
    "Certificates → Enable HTTPS. Certificate transparency makes the hostname "
    "public. Retry after approval."
)
_GRANT = "Restrict TCP 8443 to the intended user or device before continuing."


class ServeState(StrEnum):
    MISSING = "missing"
    SIGNED_OUT = "signed_out"
    STOPPED = "stopped"
    MAGICDNS_DISABLED = "magicdns_disabled"
    HTTPS_DISABLED = "https_disabled"
    UNVERIFIED = "receiver_unverified"
    CLI_TIMEOUT = "cli_timeout"
    RECEIPT_UNAVAILABLE = "receipt_unavailable"
    PENDING = "activation_pending"
    APPROVAL_TIMEOUT = "approval_timeout"
    ACL_WARNING = "acl_warning"
    PORT_OCCUPIED = "port_occupied"
    FUNNEL_CONFLICT = "funnel_conflict"
    SNAPSHOT_RACED = "snapshot_raced"
    UNSUPPORTED = "unsupported_cli"
    REQUIRED = "route_required"
    BORROWED = "borrowed"
    DECLINED = "declined"
    OWNED = "owned"
    REMOVED = "removed"


_GUIDANCE = {
    ServeState.MISSING: "Install Tailscale on this computer and your iPhone.",
    ServeState.SIGNED_OUT: (
        "Sign in to the same Tailscale account (or shared tailnet) on both devices."
    ),
    ServeState.STOPPED: "Connect Tailscale on this computer, then retry.",
    ServeState.MAGICDNS_DISABLED: "Ask your tailnet administrator to enable MagicDNS.",
    ServeState.HTTPS_DISABLED: _ADMIN,
    ServeState.UNVERIFIED: "Verify the local receiver before configuring Serve.",
    ServeState.CLI_TIMEOUT: "Tailscale did not respond. Check the app and retry.",
    ServeState.RECEIPT_UNAVAILABLE: (
        "Cannot access the private setup receipt. "
        "Check configuration directory permissions and disk space, then retry."
    ),
    ServeState.PENDING: (
        "Setup is incomplete. The HTTPS listener on port 8443 may "
        "already be active. Check 'tailscale serve status'. Confirm rollback with the "
        "setup receipt if available. Otherwise ask an administrator to review it."
    ),
    ServeState.APPROVAL_TIMEOUT: "Approval timed out. Check Tailscale before retrying. "
    + _ADMIN,
    ServeState.ACL_WARNING: _GRANT,
    ServeState.PORT_OCCUPIED: "Port 8443 is busy. Keep the existing listener.",
    ServeState.FUNNEL_CONFLICT: "Public access is enabled. Use a private route.",
    ServeState.SNAPSHOT_RACED: "Settings changed. Inspect the listener again.",
    ServeState.UNSUPPORTED: "Check the installed Tailscale CLI version.",
    ServeState.REQUIRED: _GRANT
    + " Certificate transparency logs publish the HTTPS hostname.",
    ServeState.BORROWED: "Use the existing route without changing it. " + _GRANT,
    ServeState.DECLINED: "No route change requested.",
    ServeState.OWNED: "Private listener verified. Check the route from your iPhone.",
    ServeState.REMOVED: "The private listener was removed.",
}


@dataclass(frozen=True, slots=True)
class ServeResult:
    state: ServeState
    hostname: str = ""
    target: str = ""
    snapshot: str = ""
    receipt_id: str = ""
    executable: str = field(default="", repr=False)
    other_settings: str = field(default="", repr=False)

    def public_fields(self) -> dict[str, object]:
        return {
            "state": self.state,
            "guidance": _GUIDANCE[self.state],
            "hostname": self.hostname,
            "https_port": HTTPS_PORT,
            "target": self.target,
            "snapshot": self.snapshot,
            "receipt_id": self.receipt_id,
            "phone_verified": False,
        }


class ServeError(Exception):
    def __init__(self, state: ServeState) -> None:
        self.state: ServeState = state
        super().__init__(state)


def valid_approval_url(url: str) -> bool:
    if not url.isascii() or re.search(r"[\s\x00-\x1f\x7f#\\]", url):
        return False
    try:
        parsed = urlsplit(url)
    except ValueError:
        return False
    return (
        parsed.scheme == "https"
        and parsed.netloc == "login.tailscale.com"
        and parsed.path.startswith("/")
        and not parsed.path.startswith("//")
    )


def _failure(text: str, *, timeout: bool) -> ServeState:
    links = [m[0] for m in re.finditer(r"\S+://\S+", text)]
    if links and not all(valid_approval_url(link) for link in links):
        return ServeState.UNSUPPORTED
    if timeout:
        return ServeState.APPROVAL_TIMEOUT
    if links or re.search(
        r"https certificates? (?:are )?(?:not enabled|disabled)", text, re.IGNORECASE
    ):
        return ServeState.HTTPS_DISABLED
    return _cli_failure(text)


def _cli_failure(text: str) -> ServeState:
    if re.search(r"not logged in|logged out|needs login", text, re.IGNORECASE):
        return ServeState.SIGNED_OUT
    if re.search(r"tailscale is stopped|not running", text, re.IGNORECASE):
        return ServeState.STOPPED
    if re.search(r"\b(?:acls?|grants?)\b|access control", text, re.IGNORECASE):
        return ServeState.ACL_WARNING
    if re.search(
        r"already in use|already configured|port occupied", text, re.IGNORECASE
    ):
        return ServeState.PORT_OCCUPIED
    return ServeState.UNSUPPORTED


def run_tailscale(executable: str, *args: str) -> bytes:
    try:
        result = local_command([executable, *args])
    except FileNotFoundError:
        raise ServeError(ServeState.MISSING) from None
    except (OSError, ValueError):
        raise ServeError(ServeState.UNSUPPORTED) from None
    if result.timed_out and args[:2] != ("serve", "--bg"):
        raise ServeError(ServeState.CLI_TIMEOUT)
    if result.code or result.timed_out:
        message = (result.stderr + b"\n" + result.stdout).decode(errors="replace")
        raise ServeError(_failure(message, timeout=result.timed_out))
    return result.stdout


def _object(data: bytes) -> dict[str, object]:
    return as_object(strict_json(data))


def _hostname(status: dict[str, object]) -> str:
    match status.get("BackendState"):
        case "NeedsLogin" | "NeedsMachineAuth":
            raise ServeError(ServeState.SIGNED_OUT)
        case "Stopped" | "Starting" | "NoState":
            raise ServeError(ServeState.STOPPED)
        case "Running":
            pass
        case _:
            raise ValueError
    tailnet = as_object(status.get("CurrentTailnet", {}))
    node = as_object(status.get("Self"))
    dns = node.get("DNSName")
    if tailnet.get("MagicDNSEnabled", True) is not True or not dns:
        raise ServeError(ServeState.MAGICDNS_DISABLED)
    if not isinstance(dns, str):
        raise ServeError(ServeState.UNSUPPORTED)
    host = dns.removesuffix(".").lower()
    if not dns.isascii() or not valid_dns_name(host) or not host.endswith(".ts.net"):
        raise ValueError
    certs = status.get("CertDomains", [host])
    if not certs:
        raise ServeError(ServeState.HTTPS_DISABLED)
    if not isinstance(certs, list) or host not in cast("list[object]", certs):
        raise ValueError
    return host


def _check_catalog(catalog: dict[str, object]) -> None:
    if catalog.get("version") != "0.0.1" or catalog.keys() - {"services", "version"}:
        raise ValueError
    for name, service in as_object(catalog.get("services", {})).items():
        details = as_object(service)
        endpoints = as_object(details.get("endpoints"))
        if (
            not name.startswith("svc:")
            or not endpoints
            or type(details.get("advertised", True)) is not bool
            or details.keys() - {"endpoints", "advertised"}
        ):
            raise ValueError
        for key, value in endpoints.items():
            if key == "*":
                raise ServeError(ServeState.PORT_OCCUPIED)
            match = re.fullmatch(r"tcp:([0-9]+)(?:-([0-9]+))?", key)
            if not match or not isinstance(value, str) or not value:
                raise ValueError
            start, end = int(match[1]), int(match[2] or match[1])
            if not 1 <= start <= end <= MAX_RECEIVER_PORT:
                raise ValueError
            if start <= HTTPS_PORT <= end:
                raise ServeError(ServeState.PORT_OCCUPIED)


def _inspect_config(config: dict[str, object], *, nested: bool = False) -> None:
    if config.keys() - {"TCP", "Web", "AllowFunnel", "Services", "Foreground", "Tun"}:
        raise ValueError
    if config.get("Tun", False) is not False:
        raise ServeError(ServeState.PORT_OCCUPIED)
    for flag in as_object(config.get("AllowFunnel", {})).values():
        if flag is not False:
            raise ServeError(ServeState.FUNNEL_CONFLICT)
    for key in ("Services", "Foreground"):
        children = as_object(config.get(key, {}))
        if nested and children:
            raise ValueError
        for child in children.values():
            _inspect_config(as_object(child), nested=True)
    _check_ports(config, nested=nested)


def _check_tcp(value: object) -> None:
    handler = as_object(value)
    if handler.keys() - {
        "HTTPS",
        "HTTP",
        "TCPForward",
        "TerminateTLS",
        "ProxyProtocol",
    }:
        raise ValueError
    if not (
        handler.get("HTTPS") is True
        or handler.get("HTTP") is True
        or isinstance(handler.get("TCPForward"), str)
    ):
        raise ValueError


def _check_ports(config: dict[str, object], *, nested: bool) -> None:
    for port, handler in as_object(config.get("TCP", {})).items():
        if not _port(port) or not as_object(handler):
            raise ValueError
        if nested and port == PORT:
            raise ServeError(ServeState.PORT_OCCUPIED)
        if port != PORT:
            _check_tcp(handler)
    for address, server in as_object(config.get("Web", {})).items():
        host, _, port = address.rpartition(":")
        if (
            not valid_dns_name(host)
            or not _port(port)
            or not as_object(as_object(server).get("Handlers"))
        ):
            raise ValueError
        if nested and port == PORT:
            raise ServeError(ServeState.PORT_OCCUPIED)


def _port(value: str) -> bool:
    return (
        bool(re.fullmatch(r"[1-9][0-9]{0,4}", value))
        and int(value) <= MAX_RECEIVER_PORT
    )


def _listener(config: dict[str, object], host: str, target: str) -> ServeState:
    tcp = as_object(config.get("TCP", {}))
    web = as_object(config.get("Web", {}))
    addresses = {key for key in web if key.endswith(f":{PORT}")}
    if PORT not in tcp and not addresses:
        return ServeState.REQUIRED
    key = f"{host}:{PORT}"
    if (
        addresses != {key}
        or tcp.get(PORT) != {"HTTPS": True}
        or as_object(tcp[PORT])["HTTPS"] is not True
        or web[key] != {"Handlers": {"/": {"Proxy": target}}}
    ):
        raise ServeError(ServeState.PORT_OCCUPIED)
    return ServeState.BORROWED


def fingerprint(*parts: object) -> str:
    encoded = json.dumps(parts, allow_nan=False, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(encoded.encode()).hexdigest()


def _snapshot(executable: str, receiver_port: int) -> ServeResult:
    stat = Path(executable).stat()
    status = _object(run_tailscale(executable, "status", "--json"))
    host = _hostname(status)
    target = f"http://127.0.0.1:{receiver_port}"
    catalog = _object(run_tailscale(executable, "serve", "get-config", "--all"))
    _check_catalog(catalog)
    config = _object(run_tailscale(executable, "serve", "status", "--json"))
    _inspect_config(config)
    if Path(executable).stat().st_ctime_ns != stat.st_ctime_ns:
        raise ServeError(ServeState.SNAPSHOT_RACED)
    state = _listener(config, host, target)
    node = as_object(status["Self"])
    scope = (
        executable,
        stat.st_dev,
        stat.st_ino,
        stat.st_mtime_ns,
        stat.st_ctime_ns,
        os.getuid(),
        str(Path.home()),
        os.getenv("XDG_CONFIG_HOME"),
        node.get("ID"),
        node.get("UserID"),
        status.get("CurrentTailnet"),
        status.get("CertDomains"),
        host,
        HTTPS_PORT,
        target,
    )
    snapshot = fingerprint(scope, config, catalog)
    # A successful mutation may only add or remove the requested listener.
    for section, key in (("TCP", PORT), ("Web", f"{host}:{PORT}")):
        values = as_object(config.get(section, {}))
        _ = values.pop(key, None)
        if not values:
            _ = config.pop(section, None)
    return ServeResult(
        state,
        host,
        target,
        snapshot,
        executable=executable,
        other_settings=fingerprint(scope, config, catalog),
    )


def read_snapshot(receiver_port: int) -> ServeResult:
    if type(receiver_port) is not int or not 1 <= receiver_port <= MAX_RECEIVER_PORT:
        raise ValueError
    executable = shutil.which("tailscale")
    if (
        not executable
        and sys.platform == "darwin"
        and _MAC_CLI.is_file()
        and os.access(_MAC_CLI, os.X_OK)
    ):
        executable = str(_MAC_CLI)
    if not executable or not Path(executable).is_absolute():
        return ServeResult(ServeState.MISSING)
    try:
        return _snapshot(executable, receiver_port)
    except ServeError as exc:
        return ServeResult(exc.state)
    except (ValueError, OSError, RecursionError):
        return ServeResult(ServeState.UNSUPPORTED)


def pending_proof(identifier: str, result: ServeResult) -> bytes:
    # The identifier is released only after a verified start. A crash before
    # --bg cannot grant authority over a later, independently created listener.
    return f"pending {fingerprint(identifier)} {result.other_settings}\n".encode()


def active_proof(identifier: str, result: ServeResult) -> bytes:
    return f"v1 {identifier} {result.snapshot} {result.other_settings}\n".encode()


def read_receipt() -> tuple[bytes, os.stat_result]:
    path = config_directory() / RECEIPT
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        info = os.fstat(fd)
        if (
            not stat.S_ISREG(info.st_mode)
            or info.st_uid != os.getuid()
            or info.st_nlink != 1
            or stat.S_IMODE(info.st_mode) != PRIVATE_FILE_MODE
            or info.st_size > _RECEIPT_LIMIT
        ):
            raise ValueError
        require_path_identity(path, info)
        return os.read(fd, _RECEIPT_LIMIT + 1), info
    finally:
        os.close(fd)


def receipt_matches(data: bytes, identifier: str, current: ServeResult) -> bool:
    if current.state != ServeState.BORROWED:
        return False
    active = active_proof(identifier, current)
    pending = pending_proof(identifier, current)
    # Also accept an interrupted append with the verified activation's ID.
    return data == active or (
        data.startswith(pending) and active.startswith(data[len(pending) :])
    )


def _reconcile(data: bytes, current: ServeResult) -> ServeResult:
    active = data
    if data.startswith(b"pending "):
        header, separator, active = data.partition(b"\n")
        match = re.fullmatch(rb"pending [0-9a-f]{64} ([0-9a-f]{64})", header)
        if not separator or not match or match[1] != current.other_settings.encode():
            return ServeResult(ServeState.SNAPSHOT_RACED)
        if not active.endswith(b"\n"):
            return replace(current, state=ServeState.PENDING)
    match = re.fullmatch(rb"v1 ([0-9a-f]{32}) [0-9a-f]{64} [0-9a-f]{64}\n", active)
    if match and receipt_matches(data, identifier := match[1].decode(), current):
        return replace(current, state=ServeState.OWNED, receipt_id=identifier)
    return ServeResult(ServeState.SNAPSHOT_RACED)


def discover(receiver_port: int) -> ServeResult:
    """Reconcile the live snapshot with local ownership without changing either."""
    current = read_snapshot(receiver_port)
    if current.state not in {ServeState.REQUIRED, ServeState.BORROWED}:
        return current
    try:
        folder = config_directory()
        if present(folder / REMOVING):
            return ServeResult(ServeState.SNAPSHOT_RACED)
        if not present(folder / RECEIPT):
            return current
        data, _ = read_receipt()
        return _reconcile(data, current)
    except (OSError, ValueError, RuntimeError):
        return ServeResult(ServeState.RECEIPT_UNAVAILABLE)
