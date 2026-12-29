import html
import json
import re
import shlex
from dataclasses import asdict
from pathlib import Path
from threading import Event

import pytest
from typer.testing import CliRunner

from health_bridge import cli_setup_network, cli_setup_runtime
from health_bridge.cli import app
from health_bridge.cli_devices import manage_devices
from health_bridge.cli_doctor import diagnose
from health_bridge.cli_installation import inspect_installation
from health_bridge.cli_setup_lock import setup_transaction
from health_bridge.cli_setup_pairing import pairing
from health_bridge.cli_ui_protocol import (
    DeviceList,
    PairingObservation,
    PairingRequest,
    RemoveDevice,
)
from health_bridge.receiver import diagnostics
from health_bridge.receiver.doctor import read_listener
from health_bridge.receiver.invitations import redeem_pairing_invitation
from health_bridge.receiver.mailbox_pairing import cancel_native_pairing
from health_bridge.receiver.pairing import pairing_invitation_from_deep_link
from health_bridge.receiver.service_generation import ListenerKey
from health_bridge.storage import initialize_database
from health_bridge.storage._database_descriptors import (
    background_diagnostic_headroom_available,
)
from health_bridge.storage.database import connect_database
from health_bridge.storage.sqlite_rows import fetch_one_int
from tests.cli.pairing_support import issue, manual, observe, page, prepare, redeem
from tests.cli.service_support import local
from tests.cli.test_mailbox_receiving_progress import enroll
from tests.cli.test_native_pairing_cli import native
from tests.cli.test_setup_preflight import rpc
from tests.receiver.test_legacy_http_contract import post_raw_batch, running_receiver
from tests.receiver.test_mailbox_cancellation import cancellation
from tests.receiver.test_receiver_source_binding import (
    INSTALLATION_B,
    TOKEN_A,
    TOKEN_B,
    pair,
)
from tests.storage.test_direct_run_pairing import phone_batch
from tests.storage.test_inspection_locks import tree


def test_no_creation(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    local(tmp_path, monkeypatch)
    runner = CliRunner()
    for args in (
        ["devices"],
        ["devices", "list"],
        ["devices", "--json"],
        ["devices", "list", "--json"],
    ):
        result = runner.invoke(app, args)
        assert result.exit_code == 0, result.output
        if "--json" in args:
            assert json.loads(result.stdout) == {
                "schema_version": 1,
                "state": "fresh",
                "devices": [],
            }
    assert not list(tmp_path.iterdir())


def test_explicit_devices_read_only(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    local(tmp_path, monkeypatch)
    db = tmp_path / "other receiver.sqlite"
    runner = CliRunner()
    args = ["devices", "--db", str(db)]
    missing = runner.invoke(app, [*args, "--json"])
    assert missing.exit_code == 1
    assert json.loads(missing.stdout)["state"] == "unavailable"
    assert not list(tmp_path.iterdir())
    initialize_database(db)
    pair(db, installation_id=INSTALLATION_B, token=TOKEN_B, suffix="b")
    before = tree(tmp_path)
    original = db.read_bytes()
    listed = runner.invoke(app, [*args, "--json"])
    assert listed.exit_code == 0
    (phone,) = manage_devices(DeviceList(db=db)).devices
    assert phone.active
    assert json.loads(listed.stdout) == {
        "schema_version": 1,
        "state": "external",
        "devices": [asdict(phone)],
    }
    assert runner.invoke(app, args).stdout == f"{phone.label}  ({phone.id})\n"
    assert (
        runner.invoke(app, ["devices", "list", *args[1:], "--json"]).stdout
        == listed.stdout
    )
    assert json.loads(rpc("devices", db=str(db))[1])["result"]["devices"] == [
        asdict(phone)
    ]
    assert runner.invoke(app, [*args, "add"]).exit_code == 2
    assert runner.invoke(app, [*args, "remove", phone.id, "--yes"]).exit_code == 2
    assert (
        rpc(
            "remove_device",
            db=str(db),
            device_id=phone.id,
            confirmed=True,
            snapshot="d" * 64,
        )[0]
        == 2
    )
    assert tree(tmp_path) == before
    assert db.read_bytes() == original


def test_interrupted_route_preserves_pairing_and_requires_verification(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    db = manual(tmp_path, monkeypatch)
    assert issue().state == "pending"
    redeem(db)
    view = manage_devices(DeviceList())
    record = inspect_installation().installation
    assert record
    with setup_transaction(db) as tx:
        tx.checkpoint(record.model_copy(update={"phase": "interrupted"}))
    assert diagnose().paired_devices == 1
    runner = CliRunner()
    result = runner.invoke(app, ["devices"])
    assert result.exit_code == 1
    assert "health-bridge setup" in result.output
    assert "route verification" in result.output
    assert view.devices[0].id not in result.output
    result = runner.invoke(app, ["devices", "list", "--json"])
    assert result.exit_code == 1
    assert json.loads(result.stdout) == {
        "schema_version": 1,
        "state": "verification_pending",
        "devices": [],
    }
    explicit = ["devices", "--db", str(db), "--json"]
    paused = runner.invoke(app, explicit)
    assert paused.exit_code == 1
    assert paused.stdout == result.stdout
    # POSIX may preserve two leading slashes on the same underlying file.
    alias = runner.invoke(app, ["devices", "--db", f"/{db}", "--json"])
    assert alias.exit_code == 1
    assert json.loads(alias.stdout)["devices"] == []
    removal = RemoveDevice(
        device_id=view.devices[0].id, confirmed=True, snapshot=view.snapshot
    )
    assert manage_devices(removal).state == "unavailable"
    assert diagnose().paired_devices == 1
    with setup_transaction(db) as tx:
        tx.checkpoint(
            record.model_copy(update={"phase": "interrupted", "removal_pending": True})
        )
    assert manage_devices(DeviceList()).state == "unavailable"
    interrupted = runner.invoke(app, explicit)
    assert interrupted.exit_code == 1
    assert json.loads(interrupted.stdout)["state"] == "unavailable"


def test_distinct_phone_and_retention(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    db = prepare(tmp_path, monkeypatch)
    assert issue().state == "pending"
    primary = page()
    original = primary.read_bytes()
    redeem(db)
    assert observe().state == "paired"
    view = pairing(PairingObservation(added=True))
    assert view.state == "empty"
    assert (
        pairing(PairingRequest(snapshot=view.snapshot, confirmed=True)).state
        == "conflict"
    )
    new = pairing(PairingRequest(snapshot=view.snapshot, added=True, confirmed=True))
    assert new.state == "pending"
    assert pairing(PairingObservation(added=True)) == new
    saved = inspect_installation().installation
    assert saved
    assert saved.added_page
    assert saved.primary_phone not in saved.added_phones
    added = Path(saved.added_page.file.path)
    assert added != primary
    assert primary.read_bytes() == original
    link = re.search(
        r'<textarea id="pairing-url" readonly>([^<]+)</textarea>', added.read_text()
    )
    assert link
    payload = pairing_invitation_from_deep_link(html.unescape(link[1]))
    _ = redeem_pairing_invitation(
        db,
        installation_id=INSTALLATION_B,
        device_credential=TOKEN_B,
        platform="ios",
        invitation_secret=payload.invitation_secret,
    )
    with running_receiver(db) as port:
        assert post_raw_batch(port, TOKEN_B, phone_batch()).status == 202
    assert pairing(PairingObservation(added=True)).state == "received"
    assert observe().state == "paired"
    before = manage_devices(DeviceList())
    first, second = before.devices
    assert first.id != second.id
    assert first.label == second.label == "iPhone"
    runner = CliRunner()
    for ref in (second.id[:6], second.id):
        assert runner.invoke(app, ["devices", "remove", ref]).exit_code != 0
    assert manage_devices(DeviceList()) == before
    assert (
        manage_devices(
            RemoveDevice(snapshot="d" * 64, device_id=second.id, confirmed=True)
        ).state
        == "changed"
    )
    for _ in range(2):
        result = runner.invoke(app, ["devices", "remove", second.id, "--yes"])
        assert result.exit_code == 0, result.output
        assert "Apple Health data are preserved" in result.output
    assert observe().state == "paired"
    assert pairing(PairingObservation(added=True)).state == "inactive"
    assert inspect_installation().installation == saved
    assert json.loads(runner.invoke(app, ["devices", "list", "--json"]).stdout)[
        "devices"
    ] == [{"id": first.id, "label": "iPhone", "active": True}]
    with connect_database(db) as cx:
        assert fetch_one_int(cx, "select count(*) from sync_runs") == 1
        assert (
            fetch_one_int(
                cx, "select count(*) from receiver_tokens where revoked_at is null"
            )
            == 1
        )


def test_cancelled_phone_and_retry_leave_only_live_devices(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    peer = native(tmp_path, monkeypatch)
    db = tmp_path / "receiver.sqlite"
    request, descriptor = enroll(peer)
    pair(db, installation_id=INSTALLATION_B, token=TOKEN_B, suffix="b")
    before = manage_devices(DeviceList())
    cancelled, other = before.devices
    assert cancelled.active
    assert other.active
    assert diagnose(None).paired_devices == 2
    signed = cancellation(request, descriptor.invitation_id, peer.device)
    runner = CliRunner()
    for _ in range(2):
        _ = cancel_native_pairing(db, request, signed, descriptor, peer.receiver)
        current = manage_devices(DeviceList())
        assert current.snapshot != before.snapshot
        assert current.devices[0].id == cancelled.id
        assert not current.devices[0].active
        assert current.devices[1] == other
        assert diagnose(None).paired_devices == 1
        listed = runner.invoke(app, ["devices", "list", "--json"])
        assert listed.exit_code == 0
        assert json.loads(listed.stdout)["devices"] == [
            {"id": other.id, "label": other.label, "active": True}
        ]
        assert (
            runner.invoke(app, ["devices", "list"]).stdout
            == f"{other.label}  ({other.id})\n"
        )
        assert json.loads(rpc("devices")[1])["result"]["devices"] == [
            {"id": cancelled.id, "label": cancelled.label, "active": False},
            {"id": other.id, "label": other.label, "active": True},
        ]
        stale = RemoveDevice(
            snapshot=before.snapshot, device_id=cancelled.id, confirmed=True
        )
        assert manage_devices(stale).state == "changed"
        assert (
            manage_devices(
                stale.model_copy(update={"snapshot": current.snapshot})
            ).state
            == "removed"
        )
        assert manage_devices(DeviceList()) == current


def test_accepted_transfer_before_first_heartbeat(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    db = manual(tmp_path, monkeypatch)
    assert issue().state == "pending"
    redeem(db)
    release = Event()

    def deferred(*, min_free_slots: int) -> bool:
        return release.is_set() and background_diagnostic_headroom_available(
            min_free_slots=min_free_slots
        )

    def observe(path: Path) -> ListenerKey:
        try:
            return read_listener(path)
        finally:
            # Model diagnostics admission returning only after the CLI sees
            # the store without the first heartbeat. The real worker publishes it.
            release.set()

    monkeypatch.setattr(
        diagnostics, "background_diagnostic_headroom_available", deferred
    )
    monkeypatch.setattr(cli_setup_network, "read_listener", observe)
    with running_receiver(db) as port:
        monkeypatch.setattr(cli_setup_runtime, "PORT", port)
        assert post_raw_batch(port, TOKEN_A, phone_batch()).status == 202
        assert not release.is_set()
        assert cli_setup_runtime.receiving_status().state == "running"
    assert cli_setup_runtime.receiving_status().state == "manual"


def test_manual_recovery_and_replacement_after_last_removal(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    db = manual(tmp_path, monkeypatch)
    assert issue().state == "pending"
    saved = inspect_installation().installation
    assert saved
    original = page().stat()
    status = cli_setup_runtime.receiving_status()
    assert status.state == "manual"
    assert shlex.split(status.command)[1:] == [
        "receiver",
        "start",
        "--db",
        str(db),
        "--host",
        "127.0.0.1",
        "--port",
        "8765",
    ]
    assert "Ctrl+C" in status.message
    assert page().stat().st_ino == original.st_ino
    redeem(db)
    (primary,) = manage_devices(DeviceList()).devices
    runner = CliRunner()
    result = runner.invoke(app, ["devices", "remove", primary.id, "--yes"])
    assert result.exit_code == 0
    assert observe().state == "inactive"
    with running_receiver(db) as port:
        monkeypatch.setattr(cli_setup_runtime, "PORT", port)
        assert cli_setup_runtime.receiving_status().phones == 0
        added = pairing(PairingObservation(added=True))
        assert added.state == "empty"
        request = PairingRequest(added=True, snapshot=added.snapshot, confirmed=True)
        assert (
            pairing(request.model_copy(update={"confirmed": False})).state == "conflict"
        )
        pending = pairing(request)
        assert pending.state == "pending"
        assert pairing(PairingObservation(added=True)) == pending
        updated = inspect_installation().installation
        assert updated
        assert updated.primary_phone == saved.primary_phone
        assert updated.added_page
        link = re.search(
            r'<textarea id="pairing-url" readonly>([^<]+)</textarea>',
            Path(updated.added_page.file.path).read_text(),
        )
        assert link
        invitation = pairing_invitation_from_deep_link(html.unescape(link[1]))
        _ = redeem_pairing_invitation(
            db,
            installation_id=INSTALLATION_B,
            device_credential=TOKEN_B,
            platform="ios",
            invitation_secret=invitation.invitation_secret,
        )
        assert post_raw_batch(port, TOKEN_B, phone_batch()).status == 202
        status = cli_setup_runtime.receiving_status()
        assert status.state == "running"
        assert status.phones == 1
        assert "Paired phones · 1" in status.details
        assert observe().state == "inactive"
        assert pairing(PairingObservation(added=True)).state == "received"
    assert cli_setup_runtime.receiving_status().state == "manual"
