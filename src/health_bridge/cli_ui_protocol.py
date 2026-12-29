"""Private single-frame protocol for the bundled terminal renderer."""

import json
import os
from enum import StrEnum
from pathlib import Path
from typing import ClassVar, Final, Literal, Never, cast

from pydantic import BaseModel, ConfigDict, Field

REVISION: Final = 1
MAX_INPUT: Final = 65_536
MAX_OUTPUT: Final = 2_097_152
ERRORS: Final = {
    1: "unavailable",
    2: "invalid_request",
    130: "cancelled",
    143: "terminated",
}


class Operation(StrEnum):
    CAPABILITIES = "capabilities"
    COMPUTER_READINESS = "computer_readiness"
    DOCTOR = "doctor"
    LAN_INTERFACES = "lan_interfaces"
    ROUTE_VALIDATE = "route_validate"
    ROUTE_PROBE = "route_probe"
    TAILSCALE_PREFLIGHT = "tailscale_preflight"
    TAILSCALE_ACTIVATE = "tailscale_activate"
    TAILSCALE_ROLLBACK = "tailscale_rollback"
    SERVICE_CONTROL = "service_control"
    SERVICE_LOGS = "service_logs"
    RECEIVING_STATUS = "receiving_status"
    RECEIVING_PLAN = "receiving_plan"
    RECEIVING_PREPARE = "receiving_prepare"
    PAIRING_OBSERVE = "pairing_observe"
    PAIRING_PREPARE = "pairing_prepare"
    PAIRING_RENEW = "pairing_renew"
    PAIRING_PRESENT = "pairing_present"
    PAIRING_FINISH = "pairing_finish"
    HELPER_CHECK = "helper_check"
    HELPER_INSTALL = "helper_install"
    CLOUD_PLAN = "cloud_plan"
    CLOUD_PREPARE = "cloud_prepare"
    DEVICES = "devices"
    REMOVE_DEVICE = "remove_device"
    CLIENT_PLAN = "client_plan"
    CLIENT_APPLY = "client_apply"
    MAINTENANCE_PLAN = "maintenance_plan"
    MAINTENANCE_APPLY = "maintenance_apply"


class NetworkInput(BaseModel):
    model_config: ClassVar[ConfigDict] = ConfigDict(
        strict=True, extra="forbid", frozen=True
    )


class ClientInput(NetworkInput):
    client: str = Field(max_length=64)
    disconnect: bool = False
    scope: Literal["", "user", "project"] = ""
    workspace: str = Field(default="", max_length=4096)
    config: str = Field(default="", max_length=4096)
    db: str = Field(default="", max_length=4096)
    host: str = Field(default="", max_length=255)


class ClientApply(ClientInput):
    snapshot: str = Field(pattern=r"^[0-9a-f]{64}$")
    confirmed: bool


class MaintenanceInput(NetworkInput):
    action: Literal["update", "uninstall", "restore"]


class MaintenanceApply(MaintenanceInput):
    snapshot: str = Field(pattern=r"^[0-9a-f]{64}$")
    confirmed: bool


class PortInput(NetworkInput):
    receiver_port: int = Field(ge=1, le=65535)


class RouteInput(PortInput):
    receiver_url: str = Field(min_length=1, max_length=2048)
    receiver_host: str = Field(min_length=1, max_length=64)


class ProbeInput(RouteInput):
    confirmed: bool


class ActivateInput(PortInput):
    hostname: str
    https_port: int
    target: str
    snapshot: str = Field(pattern=r"^[0-9a-f]{64}$")
    confirmed: bool
    grant_confirmed: bool


class RollbackInput(PortInput):
    receipt_id: str = Field(pattern=r"^[0-9a-f]{32}$")
    confirmed: bool


class ControlInput(NetworkInput):
    action: Literal["start", "stop", "restart"]
    confirmed: bool


class LogsInput(NetworkInput):
    limit: int = Field(ge=1, le=200)


class PlanInput(NetworkInput):
    route: Literal["lan", "https", "tailscale", "resume"]
    value: str = Field(default="", max_length=2048)


class PrepareInput(PlanInput):
    snapshot: str = Field(pattern=r"^[0-9a-f]{64}$")
    background: bool
    confirmed: bool
    serve_confirmed: bool
    grant_confirmed: bool


class HelperCheck(NetworkInput):
    folder: str = Field(default="", max_length=4096)


class HelperInstall(HelperCheck):
    snapshot: str = Field(pattern=r"^[0-9a-f]{64}$")
    confirmed: bool


class CloudPlan(NetworkInput):
    pass


class CloudPrepare(CloudPlan):
    snapshot: str = Field(pattern=r"^[0-9a-f]{64}$")
    confirmed: bool


class DeviceList(NetworkInput):
    db: Path | None = None


class RemoveDevice(NetworkInput):
    device_id: str = Field(pattern=r"^[0-9a-f]{12}$")
    confirmed: bool
    snapshot: str = Field(pattern=r"^[0-9a-f]{64}$")


class PairingObservation(NetworkInput):
    added: bool = False


class PairingRequest(PairingObservation):
    another: bool = False
    snapshot: str = Field(pattern=r"^[0-9a-f]{64}$")
    confirmed: bool


class Renewal(PairingRequest):
    pass


class Finish(PairingRequest):
    pass


class Presentation(PairingRequest):
    method: Literal["qr", "manual", "open"]


_NETWORK: Final[dict[Operation, type[NetworkInput]]] = {
    Operation.LAN_INTERFACES: NetworkInput,
    Operation.ROUTE_VALIDATE: RouteInput,
    Operation.ROUTE_PROBE: ProbeInput,
    Operation.TAILSCALE_PREFLIGHT: PortInput,
    Operation.TAILSCALE_ACTIVATE: ActivateInput,
    Operation.TAILSCALE_ROLLBACK: RollbackInput,
    Operation.SERVICE_CONTROL: ControlInput,
    Operation.SERVICE_LOGS: LogsInput,
    Operation.RECEIVING_PLAN: PlanInput,
    Operation.RECEIVING_PREPARE: PrepareInput,
    Operation.PAIRING_OBSERVE: PairingObservation,
    Operation.PAIRING_PREPARE: PairingRequest,
    Operation.PAIRING_RENEW: Renewal,
    Operation.PAIRING_PRESENT: Presentation,
    Operation.PAIRING_FINISH: Finish,
    Operation.HELPER_CHECK: HelperCheck,
    Operation.HELPER_INSTALL: HelperInstall,
    Operation.CLOUD_PLAN: CloudPlan,
    Operation.CLOUD_PREPARE: CloudPrepare,
    Operation.REMOVE_DEVICE: RemoveDevice,
    Operation.CLIENT_PLAN: ClientInput,
    Operation.CLIENT_APPLY: ClientApply,
    Operation.MAINTENANCE_PLAN: MaintenanceInput,
    Operation.MAINTENANCE_APPLY: MaintenanceApply,
}


def _unique(pairs: list[tuple[str, object]]) -> dict[str, object]:
    fields: dict[str, object] = {}
    for key, value in pairs:
        if key in fields:
            raise ValueError
        fields[key] = value
    return fields


def strict_json(data: bytes) -> object:
    return cast(
        "object",
        json.loads(
            data.decode("utf-8"),
            object_pairs_hook=_unique,
            parse_constant=_reject_number,
            parse_float=_reject_number,
        ),
    )


def _reject_number(_: str) -> Never:
    raise ValueError


def renderable_path(path: str) -> bool:
    """Node decodes argv as UTF-8. Only forward byte-identical, printable paths."""
    try:
        return (
            path.isprintable()
            and Path(path).is_absolute()
            and os.fsencode(path) == path.encode("utf-8")
        )
    except UnicodeError:
        return False


ROOT_HINT: Final = "Use printable UTF-8 paths for HOME and XDG_CONFIG_HOME."


def renderable_roots() -> bool:
    """Reject ambiguous inherited paths before a launcher or profile transaction."""
    try:
        home = Path.home()
        config = Path(os.getenv("XDG_CONFIG_HOME") or home / ".config")
        roots = (home, config / "health-bridge", home / ".local/share/health-bridge")
        return all(
            renderable_path(str(root)) and renderable_path(str(root.resolve()))
            for root in roots
        )
    except (OSError, RuntimeError, ValueError):
        return False


def request(data: bytes) -> tuple[Operation, Path | NetworkInput | None]:
    if len(data) > MAX_INPUT:
        raise ValueError
    value = strict_json(data)
    if not isinstance(value, dict):
        raise ValueError  # noqa: TRY004
    fields = cast("dict[str, object]", value)
    name = fields.pop("operation", None)
    revision = fields.pop("schema_version", None)
    if type(revision) is not int or revision != REVISION or not isinstance(name, str):
        raise ValueError
    operation = Operation(name)
    if model := _NETWORK.get(operation):
        return operation, model.model_validate(fields)
    db = None
    if operation in (Operation.DOCTOR, Operation.DEVICES) and "db" in fields:
        path = fields.pop("db")
        if not isinstance(path, str) or not renderable_path(path):
            raise ValueError
        db = Path(path)
    if fields:
        raise ValueError
    return operation, DeviceList(db=db) if operation == Operation.DEVICES else db


def response(
    operation: Operation | None, code: int, result: dict[str, object] | None = None
) -> bytes:
    if code == 0 and operation is not None and result is not None:
        payload: dict[str, object] = {"result": result}
    elif code in ERRORS and result is None:
        payload = {"error": ERRORS[code]}
    else:
        raise ValueError
    # Compact UTF-8 in declaration order lets the renderer check the entire
    # frame byte for byte, including duplicates, trailing bytes and number forms.
    data = json.dumps(
        {"schema_version": REVISION, "operation": operation, **payload},
        separators=(",", ":"),
        allow_nan=False,
        ensure_ascii=False,
    ).encode()
    if len(data) > MAX_OUTPUT:
        raise ValueError
    return data
