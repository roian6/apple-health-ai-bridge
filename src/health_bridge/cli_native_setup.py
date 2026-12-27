"""Explicit opt-in to the existing per-user Mailbox LaunchAgent."""

import os
import secrets
import sqlite3
import time
from functools import partial
from pathlib import Path
from typing import Final

from health_bridge import cli_helper_setup as helper
from health_bridge.cli_helper_setup import Check
from health_bridge.cli_installation import (
    Installation,
    Snapshot,
    State,
    config_directory,
    database_identity,
    executable_identity,
    home_directory,
    inspect_installation,
)
from health_bridge.cli_native_progress import identity_scope
from health_bridge.cli_service import free_port
from health_bridge.cli_setup_launchd import gui_available
from health_bridge.cli_setup_lock import (
    SetupTransaction,
    checkpoint_phase,
    setup_transaction,
)
from health_bridge.cli_setup_network import check_installation_listener
from health_bridge.cli_tailscale import fingerprint
from health_bridge.cli_ui_protocol import CloudPlan, CloudPrepare
from health_bridge.launchd import (
    LaunchctlAdapter,
    LaunchdServiceCode,
    LaunchdServiceError,
    LaunchdServiceRequest,
    active_launch_agent_artifacts_exist,
    classify_launch_agent_status,
    install_launch_agent,
    load_owned_launch_agent_request,
)
from health_bridge.launchd.artifacts import artifact_generation
from health_bridge.mailbox.helper_lifecycle import HelperError
from health_bridge.receiver.mailbox_keys import MailboxKeyStore, MailboxKeyStoreError
from health_bridge.receiver.transports import select_receiver_transport
from health_bridge.storage import initialize_database

_NO_JOB: Final = 113


def _agent(db: Path) -> tuple[LaunchdServiceRequest, str]:
    manifest = helper.verified_helper()
    home = home_directory()
    container = manifest.bundle.icloud_container_identifier
    root = (
        home
        / "Library/Mobile Documents"
        / container.replace(".", "~")
        / "Documents/HealthBridgeMailbox/v1"
    )
    return LaunchdServiceRequest(
        executable=Path(executable_identity().path),
        db_path=db,
        mailbox_root=root,
        icloud_container_identifier=container,
        home=home,
        uid=os.getuid(),
    ), manifest.artifact.sha256


def _manager(request: LaunchdServiceRequest) -> LaunchctlAdapter:
    return LaunchctlAdapter(
        launchctl=Path("/bin/launchctl"), uid=request.uid, timeout_seconds=20
    )


def _running(request: LaunchdServiceRequest, record: Installation) -> bool:
    if load_owned_launch_agent_request(
        request.paths.config
    ) != request or record.mailbox_binding != artifact_generation(request):
        return False
    status = _manager(request).inspect()
    return (
        status.returncode == 0
        and check_installation_listener(record, request.port)
        and classify_launch_agent_status(
            request, launchctl_output=status.stdout, health="ok"
        ).code
        == LaunchdServiceCode.RUNNING_HEALTHY
    )


def native_ready(record: Installation) -> bool:
    request, _ = _agent(Path(record.db_identity.path))
    return (
        record.transport == "icloud-mailbox"
        and record.service_receipt is not None
        and identity_scope(MailboxKeyStore.production().observe_identity())
        == record.native_identity
        and _running(request, record)
    )


def _plan(source: Snapshot) -> tuple[LaunchdServiceRequest, str]:
    if not helper.supported() or not gui_available():
        raise ValueError
    saved = source.installation
    if source.state != State.FRESH and (
        not saved
        or saved.removal_pending
        or saved.transport != "icloud-mailbox"
        or source.state not in (State.INTERRUPTED, State.SAVED)
        or not saved.service_receipt
    ):
        raise ValueError
    request, packet = _agent(source.db)
    if (
        saved
        and identity_scope(MailboxKeyStore.production().observe_identity())
        != saved.native_identity
    ):
        raise ValueError
    if active_launch_agent_artifacts_exist(request.paths):
        if (
            not saved
            or load_owned_launch_agent_request(request.paths.config) != request
            or saved.mailbox_binding != artifact_generation(request)
        ):
            raise ValueError
    else:
        result = _manager(request).inspect()
        if (
            not free_port(request.host)
            or result.returncode != _NO_JOB
            or "Could not find service" not in result.stderr
        ):
            raise ValueError
    scope = fingerprint(
        packet,
        str(request.home),
        str(config_directory()),
        request.uid,
        str(source.db),
        executable_identity().model_dump(),
        saved.model_dump() if saved else None,
    )
    return request, scope


def _bind(
    tx: SetupTransaction,
    request: LaunchdServiceRequest,
    code: LaunchdServiceCode,
    generation: str,
) -> None:
    # An existing generation must already belong to this setup. Only
    # a fresh exclusive publication can issue a new guided receipt.
    saved = tx.saved
    if not saved:
        raise ValueError
    if code == LaunchdServiceCode.INSTALLED:
        tx.checkpoint(saved.model_copy(update={"mailbox_binding": generation}))
    elif saved.mailbox_binding != generation:
        raise ValueError
    if generation != artifact_generation(request):
        raise ValueError


@checkpoint_phase()
def _prepare(source: Snapshot, request: LaunchdServiceRequest, scope: str) -> Check:
    with setup_transaction(source.db) as tx:
        if tx.saved != source.installation or _plan(source) != (request, scope):
            raise ValueError
        record = tx.saved
        if record is None:
            _ = select_receiver_transport(
                "icloud-mailbox",
                mailbox_root=request.mailbox_root,
                icloud_container_identifier=request.icloud_container_identifier,
            )
            identity = MailboxKeyStore.production().load_or_create()
            initialize_database(tx.target)
            record = Installation(
                canonical_home=str(request.home),
                uid=request.uid,
                installation_id=secrets.token_hex(16),
                executable=executable_identity(),
                db_identity=database_identity(tx.target),
                transport="icloud-mailbox",
                phase="interrupted",
                service_receipt=secrets.token_hex(16),
                native_identity=identity_scope(identity),
            )
            tx.checkpoint(record)

        _ = install_launch_agent(
            request, _manager(request), bind=partial(_bind, tx, request)
        )
        record = tx.saved
        if not record or not record.mailbox_binding:
            raise ValueError
        for _attempt in range(20):
            if _running(request, record):
                if record.phase != "saved":
                    tx.checkpoint(record.model_copy(update={"phase": "saved"}))
                return Check("ready", "Cloud receiving is ready on this Mac.")
            time.sleep(0.4)
        return Check(
            "paused",
            "Check Mailbox service status before pairing. Run setup again to resume.",
        )


def cloud(inputs: CloudPlan) -> Check:
    if isinstance(inputs, CloudPrepare) and not inputs.confirmed:
        return Check("declined", "Cloud sync setup declined.")
    try:
        source = inspect_installation()
        request, scope = _plan(source)
        if not isinstance(inputs, CloudPrepare):
            return Check(
                "consent",
                "Start the Mailbox receiver automatically at sign-in?",
                scope,
            )
        if inputs.snapshot != scope:
            return Check("declined", "Settings changed. Check the Mac again.")
        return _prepare(source, request, scope)
    except MailboxKeyStoreError:
        return Check(
            "unavailable",
            "Cannot verify Mailbox keys. Restore your receiver backup before retrying.",
        )
    except (
        LaunchdServiceError,
        HelperError,
        ValueError,
        RuntimeError,
        OSError,
        sqlite3.Error,
    ):
        return Check(
            "unavailable",
            "Check the Mac login session, iCloud Drive, helper and service.",
        )
