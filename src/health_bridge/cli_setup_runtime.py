"""Private receiving setup. Each external change follows a durable checkpoint."""

import os
import secrets
import sqlite3
import sys
from dataclasses import dataclass
from ipaddress import IPv4Address

from health_bridge import (
    cli_lifecycle,
    cli_service,
    cli_setup_launchd,
    cli_setup_systemd,
)
from health_bridge.cli_doctor import details, diagnose
from health_bridge.cli_installation import (
    Installation,
    Receiving,
    Snapshot,
    State,
    database_identity,
    executable_identity,
    home_directory,
    inspect_installation,
)
from health_bridge.cli_invocation import installed_command
from health_bridge.cli_routes import ServeConsent, activate
from health_bridge.cli_service import PORT
from health_bridge.cli_setup_lock import (
    SetupTransaction,
    checkpoint_phase,
    setup_transaction,
)
from health_bridge.cli_setup_network import (
    PairingCapacityError,
    PrivateRoute,
    check_installation_listener,
    lan_interfaces,
    private_route,
    probe_route,
)
from health_bridge.cli_tailscale import (
    HTTPS_PORT,
    ServeResult,
    ServeState,
    discover,
    fingerprint,
)
from health_bridge.cli_ui_protocol import PlanInput, PrepareInput
from health_bridge.receiver.doctor import read_report
from health_bridge.storage import initialize_database


@dataclass(frozen=True, slots=True)
class View:
    state: str
    message: str
    command: str = ""
    snapshot: str = ""
    background: bool = False
    linger: str = ""
    serve: str = ""
    health: str = ""


@dataclass(frozen=True, slots=True)
class Plan:
    source: Snapshot
    settings: Receiving
    route: PrivateRoute
    serve: ServeResult | None
    view: View


def _manual(record: Installation) -> View:
    if not record.receiving:
        raise ValueError
    return View(
        "manual",
        (
            "Run this command in another terminal and keep it open. "
            "Choose Check again here. Press Ctrl+C there to stop receiving."
        ),
        installed_command(
            *cli_service.receiver_args(record.receiving.host, record.db_identity.path)
        ),
    )


def _stopped() -> View:
    return View(
        "stopped", "Receiving is currently stopped.", installed_command("start")
    )


@dataclass(frozen=True, slots=True)
class ReceiverStatus:
    state: str
    message: str
    command: str = ""
    details: tuple[str, ...] = ()
    doctor: str = ""
    add: str = ""
    connect: str = ""
    phones: int = 0
    waiting: bool = False


def receiving_status() -> ReceiverStatus:
    """Check the saved local listener without reconfiguring a route or service."""
    snapshot = inspect_installation()
    record = snapshot.installation
    unavailable = ReceiverStatus(
        "unavailable", "Check the saved receiver.", installed_command("doctor")
    )
    if not record or snapshot.state != State.SAVED or record.removal_pending:
        return unavailable
    settings = record.receiving
    if settings and settings.stopped:
        view = _stopped()
        return ReceiverStatus(view.state, view.message, view.command)
    if not check_installation_listener(record, PORT):
        return _offline(record, unavailable)
    report = diagnose(records_only=True)
    if report.database != "ready" or inspect_installation() != snapshot:
        return unavailable
    return ReceiverStatus(
        "running",
        "Receiving is running",
        details=tuple(details(report)[1:]),
        doctor=installed_command("doctor"),
        add=installed_command("devices", "add"),
        connect=installed_command("connect"),
        phones=report.paired_devices or 0,
        waiting=bool(report.paired_devices)
        and report.last_accepted_age_seconds is None,
    )


def _offline(record: Installation, unavailable: ReceiverStatus) -> ReceiverStatus:
    settings = record.receiving
    if record.transport == "direct" and settings:
        if not settings.background:
            view = _manual(record)
            return ReceiverStatus(view.state, view.message, view.command)
        if record.service_receipt:
            return ReceiverStatus(
                "stopped", "Receiving is not responding.", installed_command("start")
            )
    return unavailable


def _support() -> tuple[bool, str, str]:
    try:
        _ = cli_service.account()
        if sys.platform == "linux":
            available, linger = cli_setup_systemd.advice()
            return available, linger, ""
        if sys.platform == "darwin" and cli_setup_launchd.gui_available():
            return True, "", cli_setup_launchd.GUIDANCE
    except cli_lifecycle.ERRORS:
        pass
    if sys.platform == "darwin":
        return (
            False,
            "",
            "Sign in to the Mac desktop for automatic start, or use a terminal.",
        )
    return False, "", "No verified user service session. Use a terminal instead."


def _selection(
    source: Snapshot, inputs: PlanInput, serve: ServeResult | None
) -> Receiving:
    if inputs.route == "resume":
        record = source.installation
        if not record or not record.receiving or inputs.value:
            raise ValueError
        return record.receiving
    if source.state != State.FRESH:
        raise ValueError
    host = "127.0.0.1"
    upload = inputs.value
    if inputs.route == "lan":
        host = str(IPv4Address(inputs.value))
        upload = f"http://{host}:{PORT}/v1/batches"
    if inputs.route == "tailscale":
        if not serve or inputs.value != serve.snapshot:
            raise ValueError
        upload = f"https://{serve.hostname}:{HTTPS_PORT}/v1/batches"
    return Receiving(
        route=inputs.route,
        host=host,
        upload=upload,
        background=False,
        route_snapshot=serve.snapshot if serve else "",
        route_scope=serve.other_settings if serve else "",
        create_serve=bool(serve and serve.state == ServeState.REQUIRED),
    )


def _serve(source: Snapshot, inputs: PlanInput) -> ServeResult | None:
    saved = source.installation
    if inputs.route != "tailscale" and not (
        saved and saved.receiving and saved.receiving.route == "tailscale"
    ):
        return None
    return discover(PORT)


def _plan(inputs: PlanInput) -> Plan | View:
    source = inspect_installation()
    saved = source.installation
    if saved and saved.removal_pending:
        return View(
            "conflict", "Finish the previous removal with health-bridge uninstall."
        )
    if (
        saved
        and saved.receiving
        and saved.receiving.stopped
        and inputs.route == "resume"
    ):
        return _stopped()
    if (
        saved
        and saved.transport == "icloud-mailbox"
        and inputs.route == "resume"
        and not isinstance(inputs, PrepareInput)
    ):
        if sys.platform != "darwin":
            return View("conflict", "Resume setup on the original computer.")
        return View("cloud", "Resume Cloud sync on this Mac.")
    if source.state != State.FRESH and (
        not saved
        or not saved.receiving
        or saved.transport != "direct"
        or source.state not in {State.INTERRUPTED, State.SAVED}
        or inputs.route != "resume"
    ):
        return View(
            "conflict",
            "This setup is managed separately or cannot be verified. No changes made.",
        )
    return _route_plan(inputs, source)


def _route_plan(inputs: PlanInput, source: Snapshot) -> Plan | View:
    if inputs.route == "lan" and ":" in inputs.value:
        return View("invalid", "Choose an IPv4 Wi-Fi address or use private HTTPS.")
    saved = source.installation
    serve = _serve(source, inputs)
    if serve and serve.state not in {
        ServeState.REQUIRED,
        ServeState.BORROWED,
        ServeState.OWNED,
    }:
        return View("conflict", str(serve.public_fields()["guidance"]))
    settings = _selection(source, inputs, serve)
    if serve and (
        settings.upload != f"https://{serve.hostname}:{HTTPS_PORT}/v1/batches"
        or (settings.route_scope != serve.other_settings)
        or (settings.create_serve and serve.state == ServeState.BORROWED)
        or (not settings.create_serve and serve.state != ServeState.BORROWED)
        or (saved and saved.route_receipt and saved.route_receipt != serve.receipt_id)
        or (
            settings.route_snapshot != serve.snapshot
            and serve.state != ServeState.OWNED
        )
        or (not saved and serve.state == ServeState.OWNED)
    ):
        return View(
            "conflict",
            "The private listener changed. Review Tailscale before continuing.",
        )
    route = private_route(
        settings.upload,
        settings.host,
        PORT,
        interfaces=lan_interfaces() if settings.route == "lan" else (),
    )
    if not saved and not cli_service.free_port(settings.host):
        return View(
            "conflict", "Port 8765 is busy. Check your existing receiver first."
        )
    available, linger, hint = _support()
    if saved and settings.background and not available:
        return View(
            "conflict",
            "The saved background service is unavailable. Check your login session.",
        )
    snapshot = fingerprint(
        str(home_directory()),
        os.getuid(),
        os.getenv("XDG_CONFIG_HOME"),
        executable_identity().model_dump(),
        str(source.db),
        saved.model_dump() if saved else None,
        settings.model_dump(),
        available,
        linger,
        serve.snapshot if serve else "",
    )
    configure = serve and serve.state == ServeState.REQUIRED
    view = View(
        "resume" if saved else "plan",
        hint,
        snapshot=snapshot,
        background=settings.background if saved else available,
        linger=linger,
        serve=serve.hostname if serve and configure else "",
        health=route.health if saved else "",
    )
    return Plan(source, settings, route, serve, view)


@checkpoint_phase()
def _begin(tx: SetupTransaction, plan: Plan, inputs: PrepareInput) -> Installation:
    if tx.saved:
        return tx.saved
    settings = plan.settings.model_copy(update={"background": inputs.background})
    initialize_database(tx.target)
    record = Installation(
        canonical_home=str(home_directory()),
        uid=os.getuid(),
        installation_id=secrets.token_hex(16),
        executable=executable_identity(),
        db_identity=database_identity(tx.target),
        transport="direct",
        phase="interrupted",
        receiving=settings,
        service_receipt=secrets.token_hex(16) if inputs.background else None,
    )
    tx.checkpoint(record)
    return record


@checkpoint_phase()
def _configure(
    tx: SetupTransaction, record: Installation, plan: Plan
) -> Installation | View:
    serve = plan.serve
    if not serve:
        return record
    if discover(PORT) != serve:
        return View("paused", "Tailscale changed. Check the route again.")
    if serve.state == ServeState.REQUIRED:
        serve = activate(
            PORT,
            ServeConsent(
                serve.hostname,
                HTTPS_PORT,
                serve.target,
                serve.snapshot,
                confirmed=True,
                grant_confirmed=True,
            ),
        )
    if serve.state not in {ServeState.BORROWED, ServeState.OWNED}:
        if serve.state == ServeState.PENDING and serve.receipt_id:
            tx.checkpoint(record.model_copy(update={"route_receipt": serve.receipt_id}))
        return View("paused", str(serve.public_fields()["guidance"]))
    if serve.state == ServeState.OWNED and not record.route_receipt:
        if not record.receiving:
            raise ValueError
        settings = record.receiving.model_copy(
            update={"route_snapshot": serve.snapshot}
        )
        record = record.model_copy(
            update={"receiving": settings, "route_receipt": serve.receipt_id}
        )
        tx.checkpoint(record)
    return record


def _background(tx: SetupTransaction, record: Installation) -> Installation | View:
    settings = record.receiving
    if not settings:
        raise ValueError
    published = not settings.service_file or bool(settings.pending_service)
    if published:
        with checkpoint_phase():
            record = cli_service.install(tx, record, cli_lifecycle.manager(record))
    if record.phase == "saved":
        service = cli_lifecycle.manager(record)
        job = cli_lifecycle.observed(record, service)
        if not job.scheduled or not cli_lifecycle.healthy(service, job, settings.host):
            return View(
                "paused",
                "The saved service is not running normally.",
                installed_command("start"),
            )
    else:
        result = cli_lifecycle.change(tx, record, "start", first_install=published)
        if not result.ok:
            return View("paused", result.message)
    return record


def _finish(tx: SetupTransaction, record: Installation, plan: Plan) -> View:
    report = read_report(tx.target, existing_only=True)
    if report.service != "recent_heartbeat" or (
        not record.service_receipt and not plan.source.installation
    ):
        if record.service_receipt or not cli_service.free_port(plan.settings.host):
            return View(
                "paused",
                "Waiting for this receiver to check in. Retry guided setup shortly.",
            )
        return _manual(record)
    # Never direct a new Serve listener to an idle port while the user is
    # deciding when to run their foreground receiver.
    if not check_installation_listener(record, PORT):
        return View(
            "paused",
            "Cannot verify this port for the saved receiver. Check its command.",
        )
    configured = _configure(tx, record, plan)
    if isinstance(configured, View):
        return configured
    return _pairing_step(tx, configured, plan)


def _pairing_step(tx: SetupTransaction, configured: Installation, plan: Plan) -> View:
    checks = probe_route(plan.route, verify_capabilities=configured.phase != "saved")
    if not (
        checks.local_health
        and checks.route_health
        and (checks.capabilities or configured.phase == "saved")
    ):
        return View(
            "paused",
            "Check private forwarding, then retry. Setup is saved.",
        )
    if not check_installation_listener(configured, PORT):
        return View("paused", "The local receiver changed. Check again before pairing.")
    if configured.phase != "saved":
        tx.checkpoint(configured.model_copy(update={"phase": "saved"}))
    command = installed_command("doctor")
    return View(
        "ready",
        "Receiving is ready on this computer",
        command,
        health=plan.route.health,
    )


def route_verified(record: Installation) -> bool:
    """Recheck live receiving at the invitation or disclosure boundary."""
    current = _plan(PlanInput(route="resume"))
    if (
        not isinstance(current, Plan)
        or current.source.installation != record
        or record.phase != "saved"
    ):
        return False
    if record.service_receipt:
        service = cli_lifecycle.manager(record)
        job = cli_lifecycle.observed(record, service)
        if not job.scheduled or not cli_lifecycle.healthy(
            service, job, current.settings.host
        ):
            return False
    if not check_installation_listener(record, PORT):
        return False
    checks = probe_route(current.route, verify_capabilities=False)
    return (
        checks.local_health
        and checks.route_health
        and check_installation_listener(record, PORT)
    )


def _prepare(inputs: PrepareInput, plan: Plan) -> View:
    defer_serve = not inputs.background and not plan.source.installation
    if (
        not inputs.confirmed
        or inputs.snapshot != plan.view.snapshot
        or (inputs.background and not plan.view.background)
        or (plan.source.installation and inputs.background != plan.settings.background)
        or (
            plan.serve
            and not (plan.view.serve and defer_serve)
            and not inputs.grant_confirmed
        )
        or ((bool(plan.view.serve) and not defer_serve) != inputs.serve_confirmed)
    ):
        return View(
            "declined", "Setup was not confirmed or settings changed. Check again."
        )
    with setup_transaction(plan.source.db) as tx:
        latest = _plan(inputs)
        if (
            not isinstance(latest, Plan)
            or latest != plan
            or tx.saved != plan.source.installation
        ):
            return View("conflict", "Settings changed. Check this computer again.")
        record = _begin(tx, plan, inputs)
        if inputs.background:
            record = _background(tx, record)
            if isinstance(record, View):
                return record
        return _finish(tx, record, plan)


def receiving(inputs: PlanInput) -> View:
    try:
        plan = _plan(inputs)
        if isinstance(plan, View):
            return plan
        if isinstance(inputs, PrepareInput):
            return _prepare(inputs, plan)
    except PairingCapacityError:
        return _capacity_hint(inputs)
    except (*cli_lifecycle.ERRORS, sqlite3.Error):
        if isinstance(inputs, PrepareInput) or inputs.route == "resume":
            return View(
                "paused",
                "Could not verify setup. Run health-bridge doctor.",
            )
        return View("invalid", "Check the private address and try again.")
    else:
        return plan.view


def _capacity_hint(inputs: PlanInput) -> View:
    if inputs.route == "resume":
        return View(
            "conflict",
            (
                "The saved URL is too long for a QR code. Use a shorter private "
                "proxy address with flag-based setup."
            ),
            installed_command("setup", "--help"),
        )
    return View("invalid", "URL too long for a QR code. Use a shorter private path.")
