import os
import sqlite3
from dataclasses import replace
from datetime import UTC, datetime, timedelta
from pathlib import Path
from unittest.mock import Mock

import pytest

from health_bridge import cli_setup_pairing as setup
from health_bridge.cli_installation import (
    RECORD,
    config_directory,
    inspect_installation,
)
from health_bridge.cli_ui_protocol import PairingRequest, Renewal
from health_bridge.receiver.invitations import (
    IssuedPairingInvitation,
    prepare_direct_invitation,
)
from health_bridge.storage.database import connect_database
from health_bridge.storage.sqlite_rows import fetch_one_int
from tests.cli.pairing_support import credentials, issue, observe, page, prepare, redeem


@pytest.fixture
def db(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    return prepare(tmp_path, monkeypatch)


def count(db: Path) -> int:
    with connect_database(db) as cx:
        return fetch_one_int(cx, "select count(*) from pairing_invitations")


def test_only_after_route_and_consent(
    db: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    request = PairingRequest(snapshot=observe().snapshot, confirmed=False)
    assert setup.pairing(request).state == "conflict"
    monkeypatch.setattr(setup, "route_verified", Mock(return_value=False))
    assert issue().state == "unavailable"
    assert count(db) == 0


def test_identical_pending_page(db: Path) -> None:
    first = issue()
    assert first.state == "pending"
    path = page()
    before = path.stat()
    data = path.read_bytes()
    link, code = credentials()
    manifest = (config_directory() / RECORD).read_text()
    assert link not in manifest
    assert code not in manifest
    assert before.st_mode & 0o777 == 0o600
    assert issue() == observe() == first
    assert setup.pairing(Renewal(snapshot=first.snapshot, confirmed=True)) == first
    assert page().read_bytes() == data
    assert path.stat().st_ino == before.st_ino
    assert path.stat().st_mtime_ns == before.st_mtime_ns
    assert count(db) == 1


@pytest.mark.parametrize(
    "change", ["missing", "edit", "replace", "symlink", "mode", "hardlink", "transport"]
)
def test_foreign_material_cannot_renew_or_rotate(db: Path, change: str) -> None:
    first = issue()
    path = page()
    match change:
        case "missing":
            path.unlink()
        case "edit":
            _ = path.write_text("unknown")
        case "replace":
            old = path.rename(path.with_suffix(".old"))
            _ = path.write_bytes(old.read_bytes())
            path.chmod(0o600)
        case "symlink":
            path.symlink_to(path.rename(path.with_suffix(".old")))
        case "mode":
            path.chmod(0o644)
        case "hardlink":
            path.with_suffix(".link").hardlink_to(path)
        case _:
            with connect_database(db) as cx:
                _ = cx.execute("update pairing_invitations set transport='mailbox'")
    assert observe().state == "conflict"
    assert (
        setup.pairing(Renewal(snapshot=first.snapshot, confirmed=True)).state
        == "conflict"
    )
    assert count(db) == 1


def expired(url: str) -> IssuedPairingInvitation:
    now = datetime.now(UTC).replace(microsecond=0) - timedelta(minutes=21)
    return replace(
        prepare_direct_invitation(url),
        created_at=now.strftime("%Y-%m-%dT%H:%M:%SZ"),
        expires_at=(now + timedelta(minutes=20)).strftime("%Y-%m-%dT%H:%M:%SZ"),
    )


@pytest.mark.parametrize("state", ["expired", "locked", "revoked"])
def test_only_confirmed_scoped_renewal(
    db: Path, state: str, monkeypatch: pytest.MonkeyPatch
) -> None:
    with monkeypatch.context() as patch:
        if state == "expired":
            patch.setattr(setup, "prepare_direct_invitation", expired)
        first = issue()
    if state != "expired":
        with connect_database(db) as cx:
            if state == "locked":
                _ = cx.execute(
                    """update pairing_invitations
                    set failed_attempt_count=max_failed_attempts"""
                )
            else:
                _ = cx.execute("update pairing_invitations set revoked_at=created_at")
    assert issue().state == "renewable"
    assert (
        setup.pairing(Renewal(snapshot=first.snapshot, confirmed=False)).state
        == "conflict"
    )
    assert count(db) == 1
    request = Renewal(snapshot=first.snapshot, confirmed=True)
    current = setup.pairing(request)
    assert current.state == "pending"
    assert current.snapshot != first.snapshot
    assert setup.pairing(request).state == "conflict"
    assert count(db) == 2


def test_redeemed_never_rotates(db: Path) -> None:
    first = issue()
    redeem(db)
    assert (
        setup.pairing(Renewal(snapshot=first.snapshot, confirmed=True)).state
        == "paired"
    )
    assert count(db) == 1


@pytest.mark.parametrize("committed", [True, False])
def test_issue_interruption_reuses_page_and_id(
    db: Path, monkeypatch: pytest.MonkeyPatch, *, committed: bool
) -> None:
    with monkeypatch.context() as patch:
        if committed:
            patch.setattr(
                setup, "_verify_credentials", Mock(side_effect=sqlite3.OperationalError)
            )
        else:
            patch.setattr(
                setup,
                "create_pairing_invitation",
                Mock(side_effect=sqlite3.OperationalError),
            )
        assert issue().state == "unavailable"
    saved = inspect_installation().installation
    assert saved
    assert saved.pairing_page
    before = page().stat()
    assert count(db) == int(committed)
    assert observe().state == "issuing"
    assert issue().state == "pending"
    assert os.path.samestat(before, page().stat())
    assert count(db) == 1
