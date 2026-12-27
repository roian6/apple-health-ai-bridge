import json
import os
import stat
from dataclasses import asdict, replace
from pathlib import Path
from typing import cast
from unittest.mock import Mock

import pytest
from pydantic import TypeAdapter

from health_bridge.cli_routes import ServeConsent, activate, rollback
from health_bridge.cli_tailscale import ServeState, discover
from tests.cli.test_setup_preflight import (
    APPROVAL,
    HOST,
    LISTENER,
    STATUS,
    TARGET,
    Fake,
    rpc,
)

START = "serve --bg --https=8443 http://127.0.0.1:8765"
STOP = "serve --https=8443 off"
OTHER = {
    "TCP": {"443": {"HTTPS": True}},
    "Web": {HOST + ":443": {"Handlers": {"/": {"Text": "unrelated"}}}},
}


@pytest.fixture
def fake(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Fake:
    # Isolate Serve receipt mechanics from the installed receiver proof.
    monkeypatch.setattr(
        "health_bridge.cli_routes.receiver_ready", Mock(return_value=True)
    )
    return Fake(tmp_path, monkeypatch)


def consent() -> ServeConsent:
    observed = discover(8765)
    assert observed.state is ServeState.REQUIRED
    return ServeConsent(
        HOST, 8443, TARGET, observed.snapshot, confirmed=True, grant_confirmed=True
    )


def test_borrowed_handler_never_grants_removal(fake: Fake) -> None:
    fake.set("serve", LISTENER)
    observed = discover(8765)
    assert observed.state is ServeState.BORROWED
    assert observed.receipt_id == ""
    assert rollback(8765, "1" * 32, confirmed=True).state is ServeState.SNAPSHOT_RACED
    assert not fake.writes()
    assert not list(fake.home.iterdir())


def test_only_exact_owned_listener_is_reversible(fake: Fake) -> None:
    fake.set("serve", OTHER)
    result = activate(8765, consent())
    assert result.state is ServeState.OWNED
    assert len(result.receipt_id) == 32
    receipt = fake.home / ".config/health-bridge/serve-listener.receipt"
    assert stat.S_IMODE(receipt.stat().st_mode) == 0o600
    assert HOST not in receipt.read_text()
    assert discover(8765) == result
    assert (
        rollback(8765, result.receipt_id, confirmed=False).state is ServeState.DECLINED
    )
    assert rollback(8765, "2" * 32, confirmed=True).state is ServeState.SNAPSHOT_RACED
    assert (
        rollback(9000, result.receipt_id, confirmed=True).state
        is ServeState.SNAPSHOT_RACED
    )
    assert fake.writes() == [START]
    assert rollback(8765, result.receipt_id, confirmed=True).state is ServeState.REMOVED
    assert json.loads((fake.bin / "serve").read_text()) == OTHER
    assert fake.writes() == [START, STOP]
    assert not receipt.exists()
    fake.set("serve", LISTENER)
    assert (
        rollback(8765, result.receipt_id, confirmed=True).state
        is ServeState.SNAPSHOT_RACED
    )
    assert fake.writes() == [START, STOP]


def test_declining_either_confirmation_has_zero_effects(fake: Fake) -> None:
    plan = consent()
    calls = fake.calls()
    assert activate(8765, replace(plan, confirmed=False)).state is ServeState.DECLINED
    assert (
        activate(8765, replace(plan, grant_confirmed=False)).state
        is ServeState.ACL_WARNING
    )
    assert fake.calls() == calls
    assert not list(fake.home.iterdir())


def test_consent_is_bound_to_host_port_target_and_snapshot(fake: Fake) -> None:
    plan = consent()
    for changed in (
        replace(plan, hostname="other.demo.ts.net"),
        replace(plan, https_port=443),
        replace(plan, target="http://127.0.0.1:7000"),
        replace(plan, snapshot="0" * 64),
    ):
        assert activate(8765, changed).state is ServeState.SNAPSHOT_RACED
    assert activate(9999, plan).state is ServeState.SNAPSHOT_RACED
    assert not fake.writes()


@pytest.mark.parametrize(
    "change", ["occupied", "unrelated", "catalog", "account", "funnel"]
)
def test_activation_rereads_entire_snapshot(fake: Fake, change: str) -> None:
    plan = consent()
    match change:
        case "occupied":
            fake.set("serve", LISTENER)
        case "unrelated":
            fake.set("serve", OTHER)
        case "catalog":
            fake.set("catalog", {"version": "0.0.1", "services": {}})
        case "account":
            fake.set(
                "status", {**STATUS, "Self": {"ID": "other", "DNSName": HOST + "."}}
            )
        case _:
            fake.set("serve", {"AllowFunnel": {HOST + ":8443": True}})
    assert activate(8765, plan).state is ServeState.SNAPSHOT_RACED
    assert not fake.writes()
    assert not list(fake.home.iterdir())


@pytest.mark.parametrize(
    ("configuration", "expected"),
    [
        ({"TCP": {"8443": {"HTTP": True}}}, ServeState.PORT_OCCUPIED),
        (
            {"TCP": {"8443": {"HTTPS": 1}}, "Web": LISTENER["Web"]},
            ServeState.PORT_OCCUPIED,
        ),
        ({"TCP": {"8443": {"HTTPS": True}}}, ServeState.PORT_OCCUPIED),
        (
            {"Web": {HOST + ":8443": {"Handlers": {"/other": {"Text": "existing"}}}}},
            ServeState.PORT_OCCUPIED,
        ),
        (
            {
                "Web": {
                    HOST + ":8443": {
                        "Handlers": {
                            "/": {"Proxy": TARGET},
                            "/path": {"Text": "existing"},
                        }
                    }
                },
                "TCP": LISTENER["TCP"],
            },
            ServeState.PORT_OCCUPIED,
        ),
        ({"Foreground": {"another": LISTENER}}, ServeState.PORT_OCCUPIED),
        ({"Services": {"svc:other": LISTENER}}, ServeState.PORT_OCCUPIED),
        ({"AllowFunnel": {HOST + ":8443": True}}, ServeState.FUNNEL_CONFLICT),
        (
            {"Foreground": {"another": {"AllowFunnel": {HOST + ":443": True}}}},
            ServeState.FUNNEL_CONFLICT,
        ),
        ({"Web": None}, ServeState.UNSUPPORTED),
        ({"unexpected": {}}, ServeState.UNSUPPORTED),
    ],
)
def test_no_conflicts_are_overwritten(
    fake: Fake, configuration: object, expected: ServeState
) -> None:
    fake.set("serve", configuration)
    assert discover(8765).state is expected
    assert not fake.writes()


def test_missing_cli_after_preflight(fake: Fake) -> None:
    plan = consent()
    fake.exe.unlink()
    assert activate(8765, plan).state is ServeState.MISSING
    assert not fake.writes()


@pytest.mark.parametrize("change", ["ignored", "wrong_target", "extra_listener"])
def test_no_receipt_without_exact_postcondition(fake: Fake, change: str) -> None:
    plan = consent()
    if change == "ignored":
        (fake.bin / "ignore").touch()
    elif change == "wrong_target":
        fake.set(
            "listener",
            cast("object", json.loads(json.dumps(LISTENER).replace("8765", "8766"))),
        )
    else:
        fake.set(
            "listener",
            {
                "TCP": {"8443": {"HTTPS": True}, "80": {"HTTP": True}},
                "Web": LISTENER["Web"],
            },
        )
    result = activate(8765, plan)
    receipt = fake.home / ".config/health-bridge/serve-listener.receipt"
    assert not result.receipt_id
    if change == "ignored":
        assert result.state is ServeState.SNAPSHOT_RACED
        assert not receipt.exists()
    else:
        assert result.state is ServeState.PENDING
        assert receipt.read_bytes().startswith(b"pending ")
        assert (
            rollback(8765, "0" * 32, confirmed=True).state is ServeState.SNAPSHOT_RACED
        )
    assert fake.writes() == [START]


def test_rollback_preserves_changed_handler_and_receipt(fake: Fake) -> None:
    result = activate(8765, consent())
    fake.set(
        "serve",
        cast("object", json.loads(json.dumps(LISTENER).replace("8765", "8766"))),
    )
    assert (
        rollback(8765, result.receipt_id, confirmed=True).state
        is ServeState.SNAPSHOT_RACED
    )
    assert fake.writes() == [START]
    assert (fake.home / ".config/health-bridge/serve-listener.receipt").exists()


@pytest.mark.parametrize(
    ("message", "expected"),
    [
        ("HTTPS Certificates not enabled", "https_disabled"),
        ("hTTps Certificates NOT ENABLED", "https_disabled"),
        ("Visit " + APPROVAL, "https_disabled"),
        ("Visit " + APPROVAL + "#unsafe", "unsupported_cli"),
        ("https://login.tailscale.com.evil.invalid/secret", "unsupported_cli"),
        ("access denied by ACLs", "acl_warning"),
        ("port already in use", "port_occupied"),
        ("unrecognized flag", "unsupported_cli"),
    ],
)
def test_approval_diagnostics_are_redacted_on_both_pipes(
    fake: Fake, message: str, expected: str, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv("SSH_CONNECTION", "synthetic")
    plan = consent()
    _ = (fake.bin / "fail").write_text(message)
    for name in ("stderr", "stdout"):
        (fake.bin / name).touch()
        code, data = rpc(
            "tailscale_activate",
            receiver_port=8765,
            **cast("dict[str,object]", asdict(plan)),
        )
        assert code == 0
        assert json.loads(data)["result"]["state"] == expected
        assert b"login.tailscale.com" not in data
        assert b"synthetic-approval" not in data
        if expected == "https_disabled":
            for text in (
                "MagicDNS",
                "HTTPS Certificates",
                "Enable HTTPS",
                "transparency",
            ):
                assert text.encode() in data
    assert not list((fake.home / ".config/health-bridge").iterdir())


def test_approval_wait_is_bounded_and_redacted(fake: Fake) -> None:
    plan = consent()
    _ = (fake.bin / "fail").write_text(APPROVAL)
    (fake.bin / "wait").touch()
    code, data = rpc(
        "tailscale_activate",
        receiver_port=8765,
        **cast("dict[str,object]", asdict(plan)),
    )
    assert code == 0
    assert b"approval_timeout" in data
    assert APPROVAL.encode() not in data
    assert fake.writes() == [START]


def test_protocol_requires_complete_inputs_for_changes(fake: Fake) -> None:
    plan = cast("dict[str,object]", asdict(consent()))
    del plan["confirmed"]
    assert rpc("tailscale_activate", receiver_port=8765, **plan)[0] == 2
    assert rpc("tailscale_activate", receiver_port=8765, confirmed=1, **plan)[0] == 2
    assert not fake.writes()
    code, payload = rpc(
        "tailscale_activate", receiver_port=8765, confirmed=True, **plan
    )
    assert code == 0
    result = TypeAdapter(dict[str, dict[str, object] | str | int]).validate_json(
        payload
    )["result"]
    assert isinstance(result, dict)
    receipt = result["receipt_id"]
    assert rpc("tailscale_rollback", receiver_port=8765, receipt_id=receipt)[0] == 2
    assert (
        b'"removed"'
        in rpc(
            "tailscale_rollback", receiver_port=8765, receipt_id=receipt, confirmed=True
        )[1]
    )
    assert fake.writes() == [START, STOP]


def test_ambiguous_off_cannot_authorize_a_second_removal(fake: Fake) -> None:
    result = activate(8765, consent())
    (fake.bin / "ignore").touch()
    assert (
        rollback(8765, result.receipt_id, confirmed=True).state
        is ServeState.SNAPSHOT_RACED
    )
    (fake.bin / "ignore").unlink()
    assert (
        rollback(8765, result.receipt_id, confirmed=True).state
        is ServeState.SNAPSHOT_RACED
    )
    assert fake.writes() == [START, STOP]
    assert (fake.home / ".config/health-bridge/serve-listener.receipt").exists()


def test_unsafe_receipt_is_never_removal_authority(fake: Fake) -> None:
    result = activate(8765, consent())
    receipt = fake.home / ".config/health-bridge/serve-listener.receipt"
    receipt.chmod(0o644)
    assert (
        rollback(8765, result.receipt_id, confirmed=True).state
        is ServeState.SNAPSHOT_RACED
    )
    assert fake.writes() == [START]


def test_unwritable_config_blocks_start(fake: Fake) -> None:
    parent = fake.home / ".config"
    parent.mkdir(mode=0o500)
    try:
        plan = consent()
        result = activate(8765, plan)
        assert result.state is ServeState.RECEIPT_UNAVAILABLE
        assert not result.receipt_id
        assert not fake.writes()
        assert not list(parent.iterdir())
    finally:
        parent.chmod(0o700)


@pytest.mark.parametrize("directory", [True, False])
def test_pending_must_be_durable_before_start(
    fake: Fake, monkeypatch: pytest.MonkeyPatch, directory: bool
) -> None:
    sync = os.fsync

    def fail_sync(fd: int) -> None:
        if stat.S_ISDIR(os.fstat(fd).st_mode) == directory:
            raise OSError
        sync(fd)

    monkeypatch.setattr(os, "fsync", fail_sync)
    assert activate(8765, consent()).state is ServeState.RECEIPT_UNAVAILABLE
    assert not fake.writes()
    assert discover(8765).state is ServeState.REQUIRED


def test_listener_appearing_during_reservation_is_never_claimed(
    fake: Fake, monkeypatch: pytest.MonkeyPatch
) -> None:
    sync = os.fsync
    receipt = fake.home / ".config/health-bridge/serve-listener.receipt"

    def race(fd: int) -> None:
        sync(fd)
        if stat.S_ISDIR(os.fstat(fd).st_mode) and receipt.exists():
            assert stat.S_IMODE(receipt.stat().st_mode) == 0o600
            assert receipt.read_bytes().startswith(b"pending ")
            fake.set("serve", LISTENER)

    monkeypatch.setattr(os, "fsync", race)
    assert activate(8765, consent()).state is ServeState.SNAPSHOT_RACED
    assert not fake.writes()
    assert not receipt.exists()
    assert discover(8765).state is ServeState.BORROWED


@pytest.mark.parametrize("failure", ["permission", "short_write", "fsync"])
def test_failed_finalization_is_recoverable(
    fake: Fake, monkeypatch: pytest.MonkeyPatch, failure: str
) -> None:
    receipt = fake.home / ".config/health-bridge/serve-listener.receipt"
    sync, write = os.fsync, os.write
    before: list[bytes] = []

    def watch_sync(fd: int) -> None:
        if not fake.writes():
            before.append(receipt.read_bytes())
        elif failure == "fsync":
            raise OSError
        sync(fd)

    def fail_append(fd: int, data: bytes) -> int:
        if data.startswith(b"v1 "):
            if failure == "permission":
                raise PermissionError
            if failure == "short_write":
                return write(fd, data[:12])
        return write(fd, data)

    with monkeypatch.context() as patch:
        patch.setattr(os, "write", fail_append)
        patch.setattr(os, "fsync", watch_sync)
        result = activate(8765, consent())
    assert result.state is ServeState.PENDING
    assert len(result.receipt_id) == 32
    assert "may already be active" in str(result.public_fields()["guidance"])
    assert "rollback" in str(result.public_fields()["guidance"])
    assert fake.writes() == [START]
    assert before == [receipt.read_bytes()] * 2
    assert before[0].startswith(b"pending ")
    assert result.receipt_id.encode() not in before[0]
    code, response = rpc("tailscale_preflight", receiver_port=8765)
    assert code == 0
    assert json.loads(response)["result"]["state"] == "activation_pending"
    assert not json.loads(response)["result"]["receipt_id"]
    assert rollback(8765, "0" * 32, confirmed=True).state is ServeState.SNAPSHOT_RACED
    assert (
        rollback(8765, result.receipt_id, confirmed=False).state is ServeState.DECLINED
    )
    assert rollback(8765, result.receipt_id, confirmed=True).state is ServeState.REMOVED
    assert fake.writes() == [START, STOP]
    assert not receipt.exists()
