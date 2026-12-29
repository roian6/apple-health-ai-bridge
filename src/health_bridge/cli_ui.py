"""Dispatch one isolated guided CLI request."""

import os
import signal
import sys
from dataclasses import asdict
from typing import TYPE_CHECKING
from urllib.parse import urlsplit

from health_bridge import __version__
from health_bridge.cli_ui_protocol import (
    MAX_INPUT,
    REVISION,
    ActivateInput,
    ClientInput,
    CloudPlan,
    ControlInput,
    DeviceList,
    HelperCheck,
    LogsInput,
    MaintenanceApply,
    MaintenanceInput,
    NetworkInput,
    Operation,
    PairingObservation,
    PlanInput,
    PortInput,
    ProbeInput,
    RemoveDevice,
    RollbackInput,
    RouteInput,
    request,
    response,
)

if TYPE_CHECKING:
    from types import FrameType
    from typing import BinaryIO


def observe(operation: Operation) -> dict[str, object]:
    if operation is Operation.CAPABILITIES:
        return {
            "version": __version__,
            "revision": REVISION,
            "operations": list(Operation),
        }
    if operation == Operation.RECEIVING_STATUS:
        from health_bridge.cli_setup_runtime import receiving_status  # noqa: PLC0415

        return asdict(receiving_status())
    if operation != Operation.COMPUTER_READINESS:
        raise ValueError
    from health_bridge.cli_installation import inspect_installation  # noqa: PLC0415

    # Descriptor 3 mirrors the launcher terminal while stderr stays private.
    return {
        "host": {"darwin": "macOS", "linux": "Linux"}.get(sys.platform, "Other"),
        "tty": os.isatty(3),
        "ssh": any(
            os.getenv(key) for key in ("SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY")
        ),
        "python": f"{sys.version_info.major}.{sys.version_info.minor}",
        "installation": inspect_installation().state,
    }


def _route(inputs: RouteInput) -> dict[str, object]:
    from health_bridge import cli_setup_network  # noqa: PLC0415

    if isinstance(inputs, ProbeInput) and not inputs.confirmed:
        return {"state": "declined"}
    try:
        choices = (
            cli_setup_network.lan_interfaces()
            if urlsplit(inputs.receiver_url).scheme == "http"
            else ()
        )
        route = cli_setup_network.private_route(
            inputs.receiver_url,
            inputs.receiver_host,
            inputs.receiver_port,
            interfaces=choices,
        )
    except ValueError:
        return {"state": "invalid_route", "phone_verified": False}
    if isinstance(inputs, ProbeInput):
        return asdict(cli_setup_network.probe_route(route))
    return {"state": "validated", "phone_verified": False}


def _management(
    inputs: ControlInput | LogsInput | PlanInput | PairingObservation,
) -> dict[str, object]:
    from health_bridge.cli_events import events  # noqa: PLC0415
    from health_bridge.cli_lifecycle import control  # noqa: PLC0415
    from health_bridge.cli_setup_runtime import receiving  # noqa: PLC0415

    if isinstance(inputs, PairingObservation):
        from health_bridge.cli_setup_pairing import pairing  # noqa: PLC0415

        return asdict(pairing(inputs))
    if isinstance(inputs, ControlInput):
        if not inputs.confirmed:
            return {"state": "declined"}
        return asdict(control(inputs.action))
    if isinstance(inputs, LogsInput):
        return {"events": list(events(inputs.limit, follow=False))}
    return asdict(receiving(inputs))


def _guided(
    inputs: ClientInput
    | DeviceList
    | RemoveDevice
    | CloudPlan
    | HelperCheck
    | MaintenanceInput,
) -> dict[str, object]:
    from health_bridge.cli_devices import manage_devices  # noqa: PLC0415
    from health_bridge.cli_helper_setup import helper  # noqa: PLC0415
    from health_bridge.cli_native_setup import cloud  # noqa: PLC0415
    from health_bridge.cli_setup_pairing import trusted_terminal  # noqa: PLC0415

    if not isinstance(inputs, DeviceList) and not trusted_terminal():
        raise ValueError
    if isinstance(inputs, (DeviceList, RemoveDevice)):
        return asdict(manage_devices(inputs))
    if isinstance(inputs, MaintenanceInput):
        from health_bridge.cli_maintenance import maintain  # noqa: PLC0415

        if isinstance(inputs, MaintenanceApply):
            if not inputs.confirmed:
                raise ValueError
            return asdict(maintain(inputs.action, apply=True, snapshot=inputs.snapshot))
        return asdict(maintain(inputs.action))
    if isinstance(inputs, ClientInput):
        from health_bridge.cli_connections import connection  # noqa: PLC0415

        return asdict(connection(inputs))
    if isinstance(inputs, CloudPlan):
        return asdict(cloud(inputs))
    return asdict(helper(inputs))


def _network(inputs: NetworkInput) -> dict[str, object]:
    from health_bridge import (  # noqa: PLC0415
        cli_routes,
        cli_setup_network,
        cli_tailscale,
    )

    if isinstance(inputs, (ControlInput, LogsInput, PlanInput, PairingObservation)):
        return _management(inputs)
    if isinstance(inputs, RouteInput):
        return _route(inputs)
    if isinstance(inputs, ActivateInput):
        consent = cli_routes.ServeConsent(
            inputs.hostname,
            inputs.https_port,
            inputs.target,
            inputs.snapshot,
            inputs.confirmed,
            inputs.grant_confirmed,
        )
        return cli_routes.activate(inputs.receiver_port, consent).public_fields()
    if isinstance(inputs, RollbackInput):
        return cli_routes.rollback(
            inputs.receiver_port, inputs.receipt_id, confirmed=inputs.confirmed
        ).public_fields()
    if isinstance(inputs, PortInput):
        return cli_tailscale.discover(inputs.receiver_port).public_fields()
    return {"interfaces": [asdict(i) for i in cli_setup_network.wifi_interfaces()]}


class TerminatedError(Exception):
    pass


def _terminate(_signum: int, _frame: "FrameType | None") -> None:
    raise TerminatedError


def exchange(source: "BinaryIO") -> tuple[int, bytes]:
    operation = None
    try:
        data = source.read(MAX_INPUT + 1)
        try:
            operation, inputs = request(data)
        except (ValueError, RecursionError):
            return 2, response(None, 2)
        if isinstance(
            inputs,
            (
                ClientInput,
                DeviceList,
                RemoveDevice,
                CloudPlan,
                HelperCheck,
                MaintenanceInput,
            ),
        ):
            return 0, response(operation, 0, _guided(inputs))
        if isinstance(inputs, NetworkInput):
            return 0, response(operation, 0, _network(inputs))
        if operation is Operation.DOCTOR:
            from health_bridge.cli_doctor import presentation  # noqa: PLC0415

            return 0, response(operation, 0, dict(presentation(inputs)))
        return 0, response(operation, 0, observe(operation))
    except KeyboardInterrupt:
        code = 130
    except TerminatedError:
        code = 143
    except (OSError, ValueError):
        code = 1
    return code, response(operation, code)


def main() -> int:
    _ = signal.signal(signal.SIGTERM, _terminate)
    try:
        if sys.stdout is None or sys.stdout.closed:
            return 1
        if sys.stdin is None or sys.stdin.closed:
            code, data = 1, response(None, 1)
        else:
            code, data = exchange(sys.stdin.buffer)
        # A buffered write can fail again during interpreter shutdown (exit 120).
        return code if os.write(sys.stdout.fileno(), data) == len(data) else 1
    except (OSError, ValueError):
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
