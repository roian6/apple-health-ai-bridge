import html
import re
from pathlib import Path
from unittest.mock import Mock

import pytest

from health_bridge import cli_setup_pairing as setup
from health_bridge.cli_installation import inspect_installation
from health_bridge.cli_setup_lock import setup_transaction
from health_bridge.cli_ui_protocol import PairingObservation, PairingRequest
from health_bridge.receiver.invitations import redeem_pairing_invitation
from health_bridge.receiver.pairing import pairing_invitation_from_deep_link
from tests.cli.service_support import fixture
from tests.receiver.test_receiver_source_binding import INSTALLATION_A, TOKEN_A


def prepare(home: Path, patch: pytest.MonkeyPatch) -> Path:
    record = fixture(home, patch)
    with setup_transaction(Path(record.db_identity.path)) as tx:
        tx.checkpoint(
            record.model_copy(
                update={
                    "primary_phone": None,
                    "added_phones": (),
                    "service_receipt": None,
                    "route_receipt": None,
                }
            )
        )
    patch.setattr(setup, "route_verified", Mock(return_value=True))
    patch.setattr(setup, "trusted_terminal", lambda: True)
    return Path(record.db_identity.path)


def observe() -> setup.PairingView:
    return setup.pairing(PairingObservation())


def issue() -> setup.PairingView:
    return setup.pairing(PairingRequest(snapshot=observe().snapshot, confirmed=True))


def page() -> Path:
    saved = inspect_installation().installation
    assert saved
    assert saved.pairing_page
    return Path(saved.pairing_page.file.path)


def credentials() -> tuple[str, str]:
    data = page().read_text()
    link = re.search(r'<textarea id="pairing-url" readonly>([^<]+)</textarea>', data)
    code = re.search(r"<code>([A-Z2-9-]+)</code>", data)
    assert link
    assert code
    return html.unescape(link[1]), code[1]


def redeem(db: Path) -> None:
    payload = pairing_invitation_from_deep_link(credentials()[0])
    _ = redeem_pairing_invitation(
        db,
        installation_id=INSTALLATION_A,
        device_credential=TOKEN_A,
        platform="ios",
        invitation_secret=payload.invitation_secret,
    )


def manual(home: Path, patch: pytest.MonkeyPatch) -> Path:
    db = prepare(home, patch)
    record = inspect_installation().installation
    assert record
    assert record.receiving
    with setup_transaction(db) as tx:
        tx.checkpoint(
            record.model_copy(
                update={
                    "receiving": record.receiving.model_copy(
                        update={"background": False}
                    )
                }
            )
        )
    return db
