import os
import stat
import subprocess
import sysconfig
from pathlib import Path
from typing import Literal

import pytest

from health_bridge.cli_installation import (
    PENDING,
    RECORD,
    Installation,
    State,
    config_directory,
    database_identity,
    executable_identity,
    inspect_installation,
)
from health_bridge.cli_setup_lock import setup_transaction
from health_bridge.storage import initialize_database
from health_bridge.storage._query_database import connect_query_database


@pytest.fixture
def home(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.delenv("XDG_CONFIG_HOME", raising=False)
    return tmp_path


def save(
    home: Path, phase: Literal["saved", "interrupted", "retained"] = "saved"
) -> Installation:
    db = home / "receiver.sqlite"
    with setup_transaction(db) as transaction:
        initialize_database(db)
        record = Installation(
            canonical_home=str(home),
            uid=os.getuid(),
            installation_id="1" * 32,
            executable=executable_identity(),
            db_identity=database_identity(db),
            transport="direct",
            phase=phase,
            service_receipt="2" * 32,
            route_receipt="3" * 32,
            primary_phone="4" * 32,
            added_phones=("5" * 32,),
        )
        transaction.checkpoint(record)
        return record


@pytest.mark.parametrize("phase", ["saved", "interrupted", "retained"])
def test_checkpoint_classification_and_permissions(
    home: Path, phase: Literal["saved", "interrupted", "retained"]
) -> None:
    assert inspect_installation().state is State.FRESH
    assert list(home.iterdir()) == []
    record = save(home, phase)
    folder = config_directory()
    path = folder / RECORD
    assert stat.S_IMODE(folder.stat().st_mode) == 0o700
    assert stat.S_IMODE(path.stat().st_mode) == 0o600
    before = path.stat().st_mtime_ns
    current = inspect_installation()
    assert current.installation == record
    assert current.state == phase
    assert path.stat().st_mtime_ns == before
    assert not (folder / PENDING).exists()
    with setup_transaction(current.db) as tx:
        tx.checkpoint(record.model_copy(update={"phase": "retained"}))
    assert inspect_installation().state == State.RETAINED
    with pytest.raises(ValueError, match=r"^$"):
        tx.checkpoint(record)


@pytest.mark.parametrize("name", ["config.json", "guided.json"])
def test_foreign_preview_is_untouched(
    home: Path, name: str, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv("XDG_CONFIG_HOME", str(home / "settings"))
    folder = config_directory()
    folder.parent.mkdir(mode=0o700)
    folder.mkdir(mode=0o700)
    legacy = folder / name
    _ = legacy.write_text("unrecognized")
    before = legacy.stat().st_ctime_ns
    assert inspect_installation().state is State.HISTORICAL
    with pytest.raises(ValueError, match=r"^$"), setup_transaction(home / "db"):
        pytest.fail("adopted foreign setup")
    assert list(folder.iterdir()) == [legacy]
    assert legacy.stat().st_ctime_ns == before


@pytest.mark.parametrize(
    "change",
    [
        "permissions",
        "link",
        "hardlink",
        "duplicate",
        "schema",
        "home",
        "uid",
        "secret",
        "scopes",
        "partial",
        "missing",
        "replacement",
        "parent",
    ],
)
def test_untrusted_manifest_is_never_fresh(home: Path, change: str) -> None:
    record = save(home)
    path = config_directory() / RECORD
    content = path.read_text()
    db = Path(record.db_identity.path)
    match change:
        case "permissions":
            path.chmod(0o640)
        case "link":
            other = path.rename(home / "other")
            path.symlink_to(other)
        case "hardlink":
            (home / "other").hardlink_to(path)
        case "missing":
            db.unlink()
        case "replacement":
            _ = db.rename(home / "displaced")
            db.touch(mode=0o600)
        case "parent":
            path.parent.chmod(0o777)
        case _:
            _corrupt_record(change, path, content, record)
    before = path.lstat()
    assert inspect_installation().state == (
        State.INCOMPATIBLE if change == "schema" else State.AMBIGUOUS
    )
    assert path.lstat().st_ctime_ns == before.st_ctime_ns


def _corrupt_record(
    change: str, path: Path, content: str, record: Installation
) -> None:
    match change:
        case "duplicate":
            _ = path.write_text('{"uid":1,' + content[1:])
        case "schema":
            _ = path.write_text(
                content.replace('"schema_version":1', '"schema_version":2')
            )
        case "home":
            _ = path.write_text(
                content.replace(record.canonical_home, "/wrong-home", 1)
            )
        case "uid":
            _ = path.write_text(
                record.model_copy(update={"uid": os.getuid() + 1}).model_dump_json()
            )
        case "secret":
            _ = path.write_text('{"credentials":"forbidden",' + content[1:])
        case "scopes":
            _ = path.write_text(content.replace("5" * 32, "4" * 32))
        case "partial":
            _ = path.write_text("{")
        case _:
            pytest.fail(change)


def test_existing_database_is_never_adopted(home: Path) -> None:
    db = home / "manual.sqlite"
    initialize_database(db)
    assert inspect_installation(db).state is State.UNOWNED
    with pytest.raises(ValueError, match=r"^$"), setup_transaction(db):
        pytest.fail("adopted manual database")
    assert not config_directory().exists()


def test_checkpoint_failure_leaves_old_record_and_interrupted_marker(
    home: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    record = save(home)
    path = config_directory() / RECORD
    previous = path.read_bytes()

    def interrupt(*_args: object, **_kwargs: object) -> None:
        raise InterruptedError

    monkeypatch.setattr(os, "replace", interrupt)
    with (
        setup_transaction(Path(record.db_identity.path)) as tx,
        pytest.raises(InterruptedError),
    ):
        tx.checkpoint(record)
    assert path.read_bytes() == previous
    assert inspect_installation().state is State.INTERRUPTED


def test_installation_lock_serializes_targets_and_precedes_storage(home: Path) -> None:
    record = save(home)
    db = Path(record.db_identity.path)
    with setup_transaction(db), pytest.raises(BlockingIOError), setup_transaction(db):
        pytest.fail("acquired setup lock twice")
    with (
        connect_query_database(db, existing_only=True),
        pytest.raises(RuntimeError, match="precede"),
        setup_transaction(db),
    ):
        pytest.fail("inverted lock order")


def test_fresh_setup_cannot_claim_competing_legacy_init(home: Path) -> None:
    db = home / "receiver.sqlite"
    cli = Path(sysconfig.get_path("scripts")) / "health-bridge"
    with setup_transaction(db) as transaction:
        _ = subprocess.run(
            [str(cli), "init", "--db", str(db)],
            cwd=home,
            check=True,
            capture_output=True,
            timeout=10,
        )
        before = db.stat()
        record = Installation(
            canonical_home=str(home),
            uid=os.getuid(),
            installation_id="1" * 32,
            executable=executable_identity(),
            db_identity=database_identity(db),
            transport="direct",
            phase="saved",
        )
        with pytest.raises(ValueError, match=r"^$"):
            transaction.checkpoint(record)
        with pytest.raises(FileExistsError):
            initialize_database(db)
        assert db.stat().st_ctime_ns == before.st_ctime_ns
        assert os.path.samestat(before, db.stat())
    assert not (config_directory() / RECORD).exists()
    assert inspect_installation(db).state is State.UNOWNED


def test_fresh_reservation_rejects_replaced_database_before_checkpoint(
    home: Path,
) -> None:
    db = home / "receiver.sqlite"
    with setup_transaction(db) as tx:
        initialize_database(db)
        _ = db.rename(home / "first")
        _ = subprocess.run(
            [
                str(Path(sysconfig.get_path("scripts")) / "health-bridge"),
                "init",
                "--db",
                str(db),
            ],
            cwd=home,
            check=True,
            capture_output=True,
            timeout=10,
        )
        before = db.stat().st_ctime_ns
        replacement = Installation(
            canonical_home=str(home),
            uid=os.getuid(),
            installation_id="1" * 32,
            executable=executable_identity(),
            db_identity=database_identity(db),
            transport="direct",
            phase="saved",
        )
        with pytest.raises(OSError, match="locked path changed"):
            tx.checkpoint(replacement)
        with pytest.raises(OSError, match="locked path changed"):
            initialize_database(db)
        assert db.stat().st_ctime_ns == before
    assert not (config_directory() / RECORD).exists()


def test_removal_pending_only_persisted_during_removal(home: Path) -> None:
    record = save(home)
    path = config_directory() / RECORD
    assert b'"removal_pending"' not in path.read_bytes()
    assert Installation.model_validate_json(path.read_bytes()) == record
    with setup_transaction(Path(record.db_identity.path), maintenance=True) as tx:
        pending = record.model_copy(
            update={"phase": "interrupted", "removal_pending": True}
        )
        tx.checkpoint(pending)
        assert Installation.model_validate_json(path.read_bytes()).removing
        assert b'"removal_pending":true' in path.read_bytes()
        tx.checkpoint(record)
    assert b'"removal_pending"' not in path.read_bytes()
    assert b'"mailbox_removal"' not in path.read_bytes()
    assert inspect_installation().installation == record
