import sqlite3
import subprocess
import sys
from contextlib import closing
from pathlib import Path

import pytest

from health_bridge.storage import _query_database, initialize_database
from health_bridge.storage._database_locks import (
    database_access_lock,
    database_lifecycle_lock,
)
from health_bridge.storage._query_database import (
    DatabaseReadError,
    connect_query_database,
)
from health_bridge.storage.sqlite_rows import fetch_one_int


def tree(root: Path) -> dict[Path, tuple[int, int, int]]:
    return {
        p: (p.lstat().st_mode, p.lstat().st_mtime_ns, p.lstat().st_ino)
        for p in [root, *root.rglob("*")]
    }


def unavailable(db: Path) -> str:
    with (
        pytest.raises(DatabaseReadError) as error,
        connect_query_database(db, existing_only=True),
    ):
        pytest.fail("Unsafe store admitted")
    return error.value.reason


def test_missing_database_and_lifecycle_lock_never_created(tmp_path: Path) -> None:
    db = tmp_path / "private/store.sqlite"
    assert unavailable(db) == "unavailable"
    assert not db.parent.exists()
    initialize_database(db)
    Path(f"{db}.lifecycle.lock").unlink()
    before = tree(tmp_path)
    assert unavailable(db) == "missing_lifecycle_lock"
    assert tree(tmp_path) == before


@pytest.mark.parametrize("suffix", ["", ".access.lock", ".lifecycle.lock"])
@pytest.mark.parametrize("change", ["symlink", "hardlink", "permissions"])
def test_inspection_refuses_unsafe_files(
    tmp_path: Path, suffix: str, change: str
) -> None:
    db = tmp_path / "store.sqlite"
    initialize_database(db)
    path = Path(f"{db}{suffix}")
    other = tmp_path / "other"
    if change == "permissions":
        path.chmod(0o644)
    elif change == "hardlink":
        other.hardlink_to(path)
    else:
        _ = path.rename(other)
        path.symlink_to(other)
    before = tree(tmp_path)
    assert unavailable(db) == "unavailable"
    assert tree(tmp_path) == before


@pytest.mark.parametrize("suffix", ["-wal", "-shm", "-journal"])
def test_inspection_preserves_unsafe_sidecars(tmp_path: Path, suffix: str) -> None:
    db = tmp_path / "store.sqlite"
    initialize_database(db)
    path = Path(f"{db}{suffix}")
    _ = path.write_bytes(b"synthetic")
    path.chmod(0o600)
    before = tree(tmp_path)
    assert unavailable(db) == ("unavailable" if suffix == "-journal" else "wal")
    assert tree(tmp_path) == before
    assert path.read_bytes() == b"synthetic"


def test_shared_readonly_snapshot_and_descriptor_lifetime(tmp_path: Path) -> None:
    db = tmp_path / "store.sqlite"
    initialize_database(db)
    Path(f"{db}.access.lock").unlink()
    before = tree(tmp_path)
    with connect_query_database(db, existing_only=True) as reader:
        with connect_query_database(db, existing_only=True) as nested:
            assert nested is reader
            assert fetch_one_int(reader, "pragma query_only") == 1
        with pytest.raises(sqlite3.OperationalError, match="readonly"):
            _ = reader.execute("delete from schema_migrations")
    with pytest.raises(sqlite3.ProgrammingError, match="closed"):
        _ = reader.execute("select 1")
    assert tree(tmp_path) == before


@pytest.mark.parametrize("lock", [database_access_lock, database_lifecycle_lock])
def test_busy_inspection_is_nonblocking(tmp_path: Path, lock: object) -> None:
    db = tmp_path / "store.sqlite"
    initialize_database(db)
    with (
        database_access_lock
        if lock is database_access_lock
        else database_lifecycle_lock
    )(
        db,
        exclusive=True,
        create=False,
    ):
        assert unavailable(db) == "busy"


def test_darwin_observation_does_not_prepare_or_repair_locks(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    db = tmp_path / "store.sqlite"
    initialize_database(db)
    monkeypatch.setattr(sys, "platform", "darwin")
    monkeypatch.setenv("HOME", str(tmp_path))
    root = tmp_path / ".cache/apple-health-ai-bridge/database-locks"
    assert unavailable(db) == "unavailable"
    assert not root.exists()
    for directory in (root.parent.parent, root.parent, root):
        directory.mkdir(mode=0o700)
    assert unavailable(db) == "unavailable"
    lock = root / "database-access.lock"
    assert not lock.exists()
    lock.touch(mode=0o600)
    root.chmod(0o755)
    assert unavailable(db) == "unavailable"
    assert root.stat().st_mode & 0o777 == 0o755
    root.chmod(0o700)
    before = root.stat().st_ctime_ns, tree(tmp_path)
    with connect_query_database(db, existing_only=True) as connection:
        assert fetch_one_int(connection, "pragma query_only") == 1
    assert before == (root.stat().st_ctime_ns, tree(tmp_path))
    lock.unlink()
    # Legacy read-only callers still prepare their stable lock.
    with connect_query_database(db):
        assert lock.exists()


def test_sqlite_exclusive_writer_reports_busy_without_changing_files(
    tmp_path: Path,
) -> None:
    db = tmp_path / "store.sqlite"
    initialize_database(db)
    with closing(sqlite3.connect(db)) as writer:
        _ = writer.execute("begin exclusive")
        before = tree(tmp_path)
        assert unavailable(db) == "busy"
        assert tree(tmp_path) == before


def test_doctor_rejects_external_wal_transition_during_open(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    # Initialization and inspection must share Darwin's per-home stable lock.
    monkeypatch.setenv("HOME", str(tmp_path))
    db = tmp_path / "receiver.sqlite"
    initialize_database(db)
    # The hook is process-global, so run the actual entry in an isolated interpreter.
    reader = """
import subprocess, sys
from pathlib import Path
from health_bridge.cli import run

db = sys.argv[1]
def switch(event, args):
    if event != "sqlite3.connect": return
    subprocess.run([sys.executable, "-I", "-c",
        "import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); "
        "assert c.execute('pragma journal_mode=wal').fetchone()==('wal',); "
        "c.close()", db], check=True, timeout=5)
    assert not any(Path(db + suffix).exists() for suffix in ("-wal", "-shm"))
    print("writer finished", file=sys.stderr)
sys.addaudithook(switch)
sys.argv = ["health-bridge", "doctor", "--db", db, "--json"]
run()
"""
    result = subprocess.run(
        [sys.executable, "-I", "-c", reader, str(db)],
        env={"HOME": str(tmp_path)},
        check=False,
        capture_output=True,
        timeout=15,
    )
    assert result.stderr == b"writer finished\n"
    assert db.read_bytes()[18:20] == b"\x02\x02"
    assert not Path(f"{db}-wal").exists()
    assert not Path(f"{db}-shm").exists()
    assert result.returncode == 1
    assert b'"database": "unavailable"' in result.stdout


def test_guard_excludes_independent_writer_until_sqlite_takes_over(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    db = tmp_path / "receiver.sqlite"
    initialize_database(db)
    attempts: list[str] = []

    def try_switch() -> None:
        script = """
import sqlite3,sys
with sqlite3.connect(sys.argv[1], timeout=0) as db:
    try:
        db.execute('pragma journal_mode=wal')
    except sqlite3.OperationalError as exc:
        assert exc.sqlite_errorcode == sqlite3.SQLITE_BUSY
    else:
        raise AssertionError('mode switch succeeded')
"""
        _ = subprocess.run(
            [sys.executable, "-I", "-c", script, str(db)],
            check=True,
            capture_output=True,
            timeout=5,
        )

    def before_read(connection: sqlite3.Connection, sql: str) -> int:
        attempts.append(sql)
        try_switch()
        return fetch_one_int(connection, sql)

    monkeypatch.setattr(_query_database, "fetch_one_int", before_read)
    with connect_query_database(db, existing_only=True):
        assert attempts
        try_switch()
    assert not Path(f"{db}-wal").exists()
    assert not Path(f"{db}-shm").exists()
    with closing(sqlite3.connect(db, timeout=0)) as writer:
        assert writer.execute("pragma journal_mode=wal").fetchone() == ("wal",)
