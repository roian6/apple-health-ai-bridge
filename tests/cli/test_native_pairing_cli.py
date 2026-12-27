import html
import json
import re
import struct
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock

import pytest
from pydantic import TypeAdapter
from typer.testing import CliRunner

import health_bridge.cli_receiver as receiver_cli
import health_bridge.receiver.transports as receiver_transports
from health_bridge import cli_setup_pairing as setup
from health_bridge.cli import app
from health_bridge.cli_installation import inspect_installation
from health_bridge.cli_native_progress import identity_scope
from health_bridge.cli_setup_lock import setup_transaction
from health_bridge.cli_ui_protocol import (
    PairingObservation,
    PairingRequest,
    Presentation,
)
from health_bridge.mailbox.connections import MailboxConnectionStore
from health_bridge.mailbox.native_ack_publication import (
    NativeAckPublicationError,
    NativeAckPublisher,
    NativeAckPublisherConfig,
)
from health_bridge.receiver.mailbox_keys import MailboxKeyStore
from health_bridge.receiver.pairing import (
    ReceiverPairingInvitationPayload,
    pairing_invitation_from_deep_link,
)
from health_bridge.receiver.transports import PublicReceiverTransport, ReceiverTransport
from tests.cli.pairing_support import issue, observe, page, prepare
from tests.receiver.native_pairing_support import LegacyPeer


def ipc_publisher(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    *,
    failure: str | None = None,
) -> tuple[NativeAckPublisher, list[str]]:
    monkeypatch.setattr(receiver_cli, "sys", SimpleNamespace(platform="darwin"))
    helper = tmp_path / "synthetic-helper"
    helper.touch(mode=0o700)
    publisher = NativeAckPublisher(NativeAckPublisherConfig(helper))
    operations: list[str] = []

    def exchange(
        _publisher: NativeAckPublisher, flag: str, frame: bytes, _deadline: float
    ) -> tuple[int, bytes]:
        if flag == "--publication-ipc-v1-capabilities":
            operations.append("discovery")
            if failure == "upgrade":
                return 3, b""
            return (
                0,
                b"publication-ipc-v1:ack,pairing,receiver_capabilities,storage_probe\n",
            )
        assert flag == "--publication-ipc-v1"
        size = int.from_bytes(frame[:4], "big")
        body = TypeAdapter(dict[str, str | int]).validate_json(frame[4 : 4 + size])
        assert body["operation"] == "storage_probe"
        assert frame[4 + size :] == b""
        operations.append("storage_probe")
        response = {**body, "status": "ok", "storageReady": True}
        if failure:
            response = {**body, "status": "error", "code": failure}
        encoded = json.dumps(response, sort_keys=True, separators=(",", ":")).encode()
        return (3 if failure else 0), struct.pack(">I", len(encoded)) + encoded

    monkeypatch.setattr(NativeAckPublisher, "_exchange", exchange)
    return publisher, operations


@pytest.mark.parametrize("with_url", [False, True])
def test_mailbox_create_rejects_unsupported_host_before_helper_io(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, with_url: bool
) -> None:
    host = SimpleNamespace(platform="linux")
    monkeypatch.setattr(receiver_cli, "sys", host)
    monkeypatch.setattr(receiver_transports, "sys", host)

    def unexpected_helper() -> NativeAckPublisher:
        raise AssertionError

    monkeypatch.setattr(receiver_cli, "default_native_ack_publisher", unexpected_helper)
    db = tmp_path / "health.sqlite"
    mailbox = tmp_path / "mailbox"
    page = tmp_path / "pair.html"
    result = CliRunner().invoke(
        app,
        [
            "receiver",
            "create-pairing",
            "--db",
            str(db),
            "--label",
            "synthetic",
            *(
                ["--receiver-url", "https://receiver.invalid/v1/batches"]
                if with_url
                else []
            ),
            "--transport",
            "icloud-mailbox",
            "--mailbox-root",
            str(mailbox),
            "--icloud-container-identifier",
            "iCloud.com.example.synthetic",
            "--setup-page",
            str(page),
        ],
    )
    assert result.exit_code == 1
    assert receiver_transports.MAILBOX_HOST_UNAVAILABLE_ERROR in result.output
    assert not db.exists()
    assert not mailbox.exists()
    assert not page.exists()


@pytest.mark.parametrize("with_url", [False, True])
def test_explicit_native_pairing_cli_uses_existing_private_page(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, with_url: bool
) -> None:
    monkeypatch.setenv("HOME", str(tmp_path))
    expected_root = (
        tmp_path
        / "Library/Mobile Documents/iCloud~com~example~synthetic"
        / "Documents/HealthBridgeMailbox/v1"
    )
    expected_container = "iCloud.com.example.synthetic"

    def selected(
        requested: PublicReceiverTransport,
        *,
        mailbox_root: Path | None,
        icloud_container_identifier: str | None,
        mailbox_allowed: bool = True,
    ) -> ReceiverTransport:
        assert requested == "icloud-mailbox"
        assert mailbox_root == expected_root
        assert icloud_container_identifier == expected_container
        assert mailbox_allowed
        return ReceiverTransport.MAILBOX

    publisher, operations = ipc_publisher(tmp_path, monkeypatch)
    monkeypatch.setattr(receiver_cli, "_select_transport_or_exit", selected)
    monkeypatch.setattr(receiver_cli, "default_native_ack_publisher", lambda: publisher)
    result = CliRunner().invoke(
        app,
        [
            "receiver",
            "create-pairing",
            "--db",
            str(tmp_path / "health.sqlite"),
            "--label",
            "synthetic",
            *(
                ["--receiver-url", "https://receiver.invalid/v1/batches"]
                if with_url
                else []
            ),
            "--transport",
            "icloud-mailbox",
            "--mailbox-root",
            str(expected_root),
            "--icloud-container-identifier",
            expected_container,
            "--setup-page",
            str(tmp_path / "pair.html"),
        ],
    )
    assert result.exit_code == 0, result.output
    page = (tmp_path / "pair.html").read_text()
    if not with_url:
        assert "Encrypted iCloud Mailbox" in page
        assert "Use a code instead" not in page
    assert "mailbox_bootstrap" not in result.output
    assert operations == ["discovery", "storage_probe"]


@pytest.mark.parametrize("with_url", [False, True])
@pytest.mark.parametrize(
    ("failure", "expected"),
    [
        ("storage_access_denied", "helper_container_access_denied"),
        ("upgrade", "native_helper_upgrade_required"),
    ],
)
def test_issue154_native_pairing_denied_before_invitation_creation(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    with_url: bool,
    failure: str,
    expected: str,
) -> None:
    monkeypatch.setenv("HOME", str(tmp_path))
    publisher, _ = ipc_publisher(tmp_path, monkeypatch, failure=failure)
    monkeypatch.setattr(receiver_cli, "default_native_ack_publisher", lambda: publisher)

    def forbidden_transport(*_args: object, **_kwargs: object) -> None:
        pytest.fail("Denied protocol storage must stop before invitation setup.")

    monkeypatch.setattr(receiver_cli, "_select_transport_or_exit", forbidden_transport)
    database = tmp_path / "health.sqlite"
    result = CliRunner().invoke(
        app,
        [
            "receiver",
            "create-pairing",
            "--db",
            str(database),
            "--label",
            "synthetic",
            *(
                ["--receiver-url", "https://receiver.invalid/v1/batches"]
                if with_url
                else []
            ),
            "--transport",
            "icloud-mailbox",
            "--setup-page",
            str(tmp_path / "pair.html"),
        ],
    )
    assert result.exit_code == 1
    assert result.stderr.strip() == expected
    assert not database.exists()
    assert not (tmp_path / "pair.html").exists()


def test_direct_pairing_bypasses_native_helper(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv("HOME", str(tmp_path))

    def forbidden() -> None:
        pytest.fail("Direct pairing must not inspect the Mailbox helper.")

    monkeypatch.setattr(receiver_cli, "default_native_ack_publisher", forbidden)
    page = tmp_path / "pair.html"
    result = CliRunner().invoke(
        app,
        [
            "receiver",
            "create-pairing",
            "--db",
            str(tmp_path / "health.sqlite"),
            "--label",
            "synthetic",
            "--transport",
            "direct",
            "--receiver-url",
            "https://receiver.invalid/v1/batches",
            "--setup-page",
            str(page),
        ],
    )
    assert result.exit_code == 0, result.output
    assert page.is_file()


@pytest.mark.parametrize(
    ("stage", "diagnostic"),
    [
        ("readiness", "native ACK helper is not ready"),
        ("capability", "native pairing helper capability unavailable"),
    ],
)
def test_native_pairing_preserves_safe_helper_diagnostics(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    stage: str,
    diagnostic: str,
) -> None:
    monkeypatch.setattr(receiver_cli, "sys", SimpleNamespace(platform="darwin"))
    publisher = NativeAckPublisher(NativeAckPublisherConfig(tmp_path / "helper"))

    def configured() -> NativeAckPublisher:
        if stage == "readiness":
            raise NativeAckPublicationError(diagnostic)
        return publisher

    def capability(_publisher: NativeAckPublisher) -> None:
        raise NativeAckPublicationError(diagnostic)

    monkeypatch.setattr(receiver_cli, "default_native_ack_publisher", configured)
    monkeypatch.setattr(NativeAckPublisher, "probe_protocol_storage", capability)
    database = tmp_path / "health.sqlite"
    result = CliRunner().invoke(
        app,
        [
            "receiver",
            "create-pairing",
            "--db",
            str(database),
            "--label",
            "synthetic",
            "--transport",
            "icloud-mailbox",
            "--setup-page",
            str(tmp_path / "pair.html"),
        ],
    )
    assert result.exit_code == 1
    assert result.stderr.strip() == diagnostic
    assert not database.exists()
    assert not (tmp_path / "protocol").exists()


def native(home: Path, patch: pytest.MonkeyPatch) -> LegacyPeer:
    db = prepare(home, patch)
    peer = LegacyPeer(home)
    patch.setattr(setup, "supported", lambda: True)
    patch.setattr(setup, "native_ready", Mock(return_value=True))
    patch.setattr(MailboxKeyStore, "production", Mock(return_value=peer.receiver))
    patch.setattr(
        MailboxConnectionStore, "production", Mock(return_value=peer.connections)
    )
    with setup_transaction(db) as tx:
        assert tx.saved
        tx.checkpoint(
            tx.saved.model_copy(
                update={
                    "transport": "icloud-mailbox",
                    "receiving": None,
                    "native_identity": identity_scope(peer.receiver.load_or_create()),
                    "service_receipt": "c" * 32,
                }
            )
        )
    return peer


def payload(path: Path) -> ReceiverPairingInvitationPayload:
    data = path.read_text()
    assert "<code>" not in data
    found = re.search(r'<textarea id="pairing-url" readonly>([^<]+)</textarea>', data)
    assert found
    return pairing_invitation_from_deep_link(html.unescape(found[1]))


def test_bootstrap_no_manual_code(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _ = native(tmp_path, monkeypatch)
    manual = Mock(side_effect=AssertionError)
    monkeypatch.setattr(
        "health_bridge.receiver.invitations._generate_invitation_code", manual
    )
    pending = issue()
    manual.assert_not_called()
    assert pending.state == "pending"
    assert pending.native
    first = page()
    link = payload(first)
    assert link.mailbox_bootstrap
    assert not link.receiver_url
    assert not link.redeem_url
    assert (
        setup.pairing(
            Presentation(snapshot=pending.snapshot, method="manual", confirmed=True)
        ).state
        == "conflict"
    )
    assert issue() == pending
    add = setup.pairing(PairingObservation(added=True))
    second = setup.pairing(
        PairingRequest(added=True, snapshot=add.snapshot, confirmed=True)
    )
    assert second.native
    assert second.state == "pending"
    record = inspect_installation().installation
    assert record
    assert record.added_page
    assert (
        payload(Path(record.added_page.file.path)).mailbox_bootstrap
        != link.mailbox_bootstrap
    )
    assert observe() == pending
    assert page() == first


def test_helper_failure_before_invitation(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _ = native(tmp_path, monkeypatch)
    monkeypatch.setattr(setup, "native_ready", Mock(return_value=False))
    assert issue().state == "unavailable"
    assert observe().state == "empty"
    assert not list(tmp_path.rglob("pairing-*.html"))
