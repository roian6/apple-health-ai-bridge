import grp
import json
import os
import pwd
import stat
import subprocess
import sys
import sysconfig
from pathlib import Path
from typing import Literal
from unittest.mock import Mock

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
from health_bridge.storage._database_descriptors import retire_database_descriptor
from health_bridge.storage._database_lock_files import open_database_lock_fd
from health_bridge.storage._query_database import connect_query_database
from tests.cli.test_cli_commands import invoke
from tests.storage.test_inspection_locks import tree


@pytest.fixture
def home(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.delenv("XDG_CONFIG_HOME", raising=False)
    return tmp_path


@pytest.fixture
def private_group(home: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    if sys.platform != "linux":
        pytest.skip("Linux user private groups")
    root = home / ".config"
    root.mkdir()
    root.chmod(0o775)
    gid = root.stat().st_gid
    user = pwd.struct_passwd(("owner", "x", os.getuid(), gid, "", str(home), ""))
    group = grp.struct_group(("owner", "x", gid, []))
    monkeypatch.setattr(pwd, "getpwuid", Mock(return_value=user))
    monkeypatch.setattr(pwd, "getpwall", Mock(return_value=[user]))
    monkeypatch.setattr(grp, "getgrgid", Mock(return_value=group))
    monkeypatch.setattr(grp, "getgrall", Mock(return_value=[group]))
    return root


def test_private_group_ancestors_allow_doctor_and_setup(
    home: Path, private_group: Path
) -> None:
    db = inspect_installation().db
    db.parent.parent.mkdir(parents=True)
    for path in (home / ".local", home / ".local/share"):
        path.chmod(0o775)
    initialize_database(db)
    before = tree(home)
    for spelling in (str(db), f"/{db}"):
        result = invoke("doctor", "--db", spelling, "--json", check=True)
        assert json.loads(result.stdout)["database"] == "ready"
    assert tree(home) == before
    record = save(home)
    assert inspect_installation().installation == record
    assert stat.S_IMODE(private_group.stat().st_mode) == 0o775
    assert stat.S_IMODE(config_directory().stat().st_mode) == 0o700
    assert stat.S_IMODE((config_directory() / RECORD).stat().st_mode) == 0o600


def _mock_owner(folder: Path, uid: int, monkeypatch: pytest.MonkeyPatch) -> None:
    original = Path.stat

    def owner(path: Path, *, follow_symlinks: bool = True) -> os.stat_result:
        entry = original(path, follow_symlinks=follow_symlinks)
        if path != folder:
            return entry
        return os.stat_result((*entry[:4], uid, *entry[5:]))

    monkeypatch.setattr(Path, "stat", owner)


@pytest.mark.parametrize("access", ["doctor", "lock"])
def test_root_owned_read_only_ancestor(
    home: Path, monkeypatch: pytest.MonkeyPatch, access: str
) -> None:
    db = inspect_installation().db
    initialize_database(db)
    assert stat.S_IMODE(db.parent.stat().st_mode) == 0o700
    ancestor = db.parent.parent
    ancestor.chmod(0o755)
    _mock_owner(ancestor, 0, monkeypatch)
    before = tree(home)
    if access == "doctor":
        result = invoke("doctor", "--db", str(db), "--json", check=True)
        assert json.loads(result.stdout)["database"] == "ready"
    else:
        fd = open_database_lock_fd(db, create=False)
        try:
            assert os.path.samestat(db.stat(), os.fstat(fd))
        finally:
            retire_database_descriptor(fd)
    assert tree(home) == before


@pytest.mark.skipif(sys.platform != "linux", reason="Linux double-slash aliases")
def test_double_slash_cannot_bypass_private_receiver_directory(home: Path) -> None:
    db = inspect_installation().db
    initialize_database(db)
    db.parent.chmod(0o755)
    before = tree(home)
    for spelling in (str(db), f"/{db}"):
        result = invoke("doctor", "--db", spelling, "--json")
        assert result.exit_code == 1
        assert json.loads(result.stdout)["installation"] == "ambiguous"
    assert tree(home) == before


@pytest.mark.parametrize("change", ["member", "primary", "name", "lookup", "acl"])
def test_unverified_group_blocks_doctor(
    home: Path, private_group: Path, monkeypatch: pytest.MonkeyPatch, change: str
) -> None:
    db = inspect_installation().db
    initialize_database(db)
    gid = private_group.stat().st_gid
    match change:
        case "member" | "name":
            name = "shared" if change == "name" else "owner"
            group = grp.struct_group(
                (name, "x", gid, ["other"] if change == "member" else [])
            )
            monkeypatch.setattr(grp, "getgrgid", Mock(return_value=group))
            monkeypatch.setattr(grp, "getgrall", Mock(return_value=[group]))
        case "primary":
            other = pwd.struct_passwd(("other", "x", os.getuid() + 1, gid, "", "", ""))
            monkeypatch.setattr(
                pwd, "getpwall", Mock(return_value=[*pwd.getpwall(), other])
            )
        case "lookup":
            monkeypatch.setattr(grp, "getgrgid", Mock(side_effect=KeyError))
        case "acl":
            monkeypatch.setattr(
                os, "listxattr", Mock(return_value=["system.posix_acl_access"])
            )
        case _:
            pytest.fail(change)
    before = tree(home)
    result = invoke("doctor", "--db", str(db), "--json")
    assert result.exit_code == 1
    assert json.loads(result.stdout)["installation"] == "ambiguous"
    assert tree(home) == before


@pytest.mark.parametrize(
    "change",
    ["world", "sticky", "symlink", "config", "data", "file", "custom", "owner"],
)
def test_private_group_exception_is_narrow(
    home: Path, private_group: Path, monkeypatch: pytest.MonkeyPatch, change: str
) -> None:
    db = inspect_installation().db
    initialize_database(db)
    match change:
        case "world" | "sticky":
            private_group.chmod(0o777 if change == "world" else 0o1777)
        case "symlink":
            target = private_group.rename(home / "target")
            target.chmod(0o700)
            (target / "health-bridge").mkdir(mode=0o700)
            private_group.symlink_to(target)
        case "config":
            folder = private_group / "health-bridge"
            folder.mkdir()
            folder.chmod(0o775)
        case "data":
            db.parent.chmod(0o755)
        case "file":
            db.chmod(0o660)
        case "custom":
            root = private_group.rename(home / "custom")
            monkeypatch.setenv("XDG_CONFIG_HOME", str(root))
        case "owner":
            _mock_owner(private_group, os.getuid() + 1, monkeypatch)
        case _:
            pytest.fail(change)
    before = tree(home)
    assert inspect_installation(db).state == State.AMBIGUOUS
    assert tree(home) == before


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
