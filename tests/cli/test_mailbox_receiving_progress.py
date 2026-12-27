from pathlib import Path

import pytest

from health_bridge.contract._delivery_common import b64encode
from health_bridge.receiver.delivery_acceptance import DeliveryAcceptanceService
from health_bridge.receiver.mailbox_bootstrap import (
    BootstrapDescriptor,
    NativePairingRequest,
    seal_pairing_request,
)
from health_bridge.receiver.mailbox_pairing import (
    cancel_native_pairing,
    redeem_native_pairing,
)
from health_bridge.storage.database import connect_database
from tests.cli.pairing_support import issue, observe, page
from tests.cli.test_native_pairing_cli import native, payload
from tests.receiver.delivery_acceptance_support import NOW_MS
from tests.receiver.native_pairing_support import INSTALLATION, LegacyPeer
from tests.receiver.test_mailbox_cancellation import cancellation


def enroll(peer: LegacyPeer) -> tuple[bytes, BootstrapDescriptor]:
    assert issue().state == "pending"
    invitation = payload(page())
    descriptor = invitation.mailbox_bootstrap
    assert descriptor
    identity = peer.device.load_or_create()
    request = seal_pairing_request(
        NativePairingRequest(
            invitation_secret=invitation.invitation_secret,
            installation_id=INSTALLATION,
            device_credential="hb_" + descriptor.invitation_id * 2,
            platform="ios",
            device_signing_public_key=b64encode(identity.signing_public_key),
            device_agreement_public_key=b64encode(identity.agreement_public_key),
        ),
        descriptor,
        peer.device,
    )
    _ = redeem_native_pairing(
        peer.root / "receiver.sqlite",
        request,
        descriptor,
        (peer.receiver, peer.connections),
    )
    assert observe().state == "paired"
    return request, descriptor


@pytest.mark.parametrize(
    "change",
    [
        "binding",
        "generation",
        "signing",
        "device",
        "empty",
        "retryable",
        "receiver",
        "agreement",
        "origin",
        "mapping",
        "lost",
        "cancel",
    ],
)
def test_only_live_selected_receipts(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, change: str
) -> None:
    peer = native(tmp_path, monkeypatch)
    request, descriptor = enroll(peer)
    db = tmp_path / "receiver.sqlite"
    trusted = peer.trusted()
    result = DeliveryAcceptanceService(db, trusted, lambda: NOW_MS).accept(
        peer.upload(trusted)
    )
    assert result.receipt.result == "committed"
    assert observe().state == "received"
    if change == "cancel":
        signed = cancellation(request, descriptor.invitation_id, peer.device)
        for _ in range(2):
            _ = cancel_native_pairing(db, request, signed, descriptor, peer.receiver)
            assert observe().state == "inactive"
        return
    if change == "lost":
        key = tmp_path / "receiver/mailbox-identity.json"
        key.unlink()
        assert observe().state == "unavailable"
        assert not key.exists()
        return
    updates = {
        "binding": "update delivery_receipts set opaque_binding=zeroblob(32)",
        "generation": "update delivery_receipts set connection_generation=2",
        "signing": "update delivery_receipts set sender_signing_key_id=zeroblob(16)",
        "device": "update delivery_receipts set device_id=zeroblob(16)",
        "receiver": "update delivery_receipts set receiver_id=zeroblob(16)",
        "agreement": """update delivery_receipts
            set device_agreement_key_id=zeroblob(16)""",
        "retryable": """update delivery_receipts set result='retryable',
            receipt_id=null,dataset_generation=null,committed_at_ms=null,
            committed_sync_run_id=null,error_code='receiver_busy'""",
        "mapping": "delete from receiver_token_devices",
        "origin": "update sync_runs set origin='direct'",
        "empty": """update sync_runs set sample_count=0,
            workout_count=0,sleep_session_count=0""",
    }
    with connect_database(db) as cx:
        _ = cx.execute(updates[change])
    assert observe().state in {"paired", "inactive"}


def test_transition_is_never_reconciled_by_observation(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    peer = native(tmp_path, monkeypatch)
    _ = enroll(peer)
    anchor = tmp_path / "receiver-anchor/mailbox-expected-identity.json"
    old = anchor.read_bytes()
    identity = peer.receiver.observe_identity()
    _ = peer.receiver.rotate(expected_signing_key_id=identity.signing_key_id)
    _ = anchor.write_bytes(old)
    previous = anchor.stat()
    assert observe().state == "unavailable"
    assert anchor.read_bytes() == old
    assert previous == anchor.stat()
