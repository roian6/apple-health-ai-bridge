import json
import os
import shlex
import subprocess
import sys
import sysconfig
import time
from pathlib import Path
from unittest.mock import Mock

import pytest
from pydantic import TypeAdapter

from health_bridge import cli_doctor
from health_bridge.cli_doctor import diagnose, presentation
from health_bridge.cli_installation import (
    RECORD,
    State,
    config_directory,
    inspect_installation,
)
from health_bridge.cli_lifecycle import control
from health_bridge.cli_setup_runtime import receiving_status
from health_bridge.receiver.doctor import read_report
from health_bridge.storage import initialize_database
from health_bridge.storage._database_locks import database_access_lock
from health_bridge.storage.database import connect_database
from tests.cli.service_support import fixture, owned
from tests.cli.test_cli_commands import invoke
from tests.cli.test_cli_installation_state import save
from tests.storage.test_inspection_locks import tree


@pytest.fixture
def home(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.delenv("XDG_CONFIG_HOME", raising=False)
    return tmp_path


def activity(db: Path, *, stopped: bool = False, age: int = 5) -> None:
    now = int(time.time())
    with connect_database(db) as conn:
        _ = conn.execute(
            """insert into receiver_service(singleton,started_at,heartbeat,stopped)
            values (1,?,?,?)""",
            (now - age - 60, now - age, int(stopped)),
        )
        _ = conn.execute("""insert into sync_runs
            (started_at,finished_at,status,fixture_name,origin,sample_count)
          values ('synthetic', datetime('now','-5 minutes'), 'succeeded',
                  'PRIVATE_DEVICE','direct',1)""")
        _ = conn.execute("""insert into receiver_devices
         (installation_id_hash,device_label,platform,created_at,last_paired_at)
        values ('synthetic','PRIVATE_DEVICE','iOS','synthetic','synthetic')""")
        _ = conn.execute("""insert into receiver_tokens
          (token_label,token_prefix,token_hash)
        values ('PRIVATE_DEVICE','private','synthetic')""")
        _ = conn.execute("insert into receiver_token_devices values (1,1,'synthetic')")


def run(home: Path, *args: str) -> subprocess.CompletedProcess[str]:
    cli = Path(sysconfig.get_path("scripts")) / "health-bridge"
    result = subprocess.run(
        [str(cli), "doctor", *args],
        cwd=home,
        env={"HOME": str(home), "PATH": ""},
        capture_output=True,
        text=True,
        check=False,
        timeout=10,
    )
    assert result.stderr == ""
    assert "PRIVATE_DEVICE" not in result.stdout
    return result


def test_fresh_and_explicit_missing_are_distinct(home: Path) -> None:
    view = presentation(None)
    assert shlex.split(view["command"])[1:] == ["setup"]
    assert view["hint"] == "Run setup to connect your iPhone."
    result = run(home, "--json")
    assert result.returncode == 0
    assert json.loads(result.stdout) == {
        "schema_version": 1,
        "installation": "fresh",
        "database": "absent",
        "service": "unknown",
        "heartbeat_age_seconds": None,
        "last_accepted_age_seconds": None,
        "paired_devices": None,
    }
    missing = home / "space ' 雪" / "missing.sqlite"
    result = run(home, "--db", str(missing))
    assert result.returncode == 1
    assert "Cannot read" in result.stdout
    assert shlex.split(result.stdout.splitlines()[-1])[1:] == [
        "doctor",
        "--db",
        str(missing),
    ]
    assert not list(home.iterdir())


@pytest.mark.parametrize(
    ("age", "stopped", "headline"),
    [
        (5, False, "Receiver is running"),
        (240, False, "may be stopped"),
        (5, True, "stopped"),
    ],
)
def test_owned_reports_safe_aggregate_facts(
    home: Path, age: int, stopped: bool, headline: str
) -> None:
    db = Path(save(home).db_identity.path)
    activity(db, stopped=stopped, age=age)
    before = tree(home)
    result = run(home)
    assert result.returncode == 0
    assert headline in result.stdout.splitlines()[0]
    if age == 5 and not stopped:
        assert "Database · Readable" not in result.stdout
        assert "Active · " in result.stdout
        assert "JSON" not in result.stdout
        assert "health-bridge" not in result.stdout
    assert "Paired phones · 1" in result.stdout
    assert "Last sync · 5m ago" in result.stdout
    payload = TypeAdapter(dict[str, str | int | None]).validate_json(
        run(home, "--json").stdout
    )
    assert payload["service"] == read_report(db, existing_only=True).service
    assert payload["installation"] == "saved"
    elapsed = payload["heartbeat_age_seconds"]
    assert isinstance(elapsed, int)
    assert elapsed >= age
    assert payload["paired_devices"] == 1
    assert str(db) not in json.dumps(payload)
    assert tree(home) == before


def test_unowned_receiver_and_pre_origin_history(home: Path) -> None:
    db = inspect_installation().db
    initialize_database(db)
    activity(db)
    with connect_database(db) as conn:
        _ = conn.execute(
            "delete from schema_migrations where migration_id='016_receiver_run_origin'"
        )
    before = tree(home)
    assert diagnose().installation == State.UNOWNED
    assert diagnose().last_accepted_age_seconds is None
    plain = run(home).stdout
    assert "Managed outside this CLI" in plain
    assert "health-bridge doctor" not in plain
    assert tree(home) == before


def test_external_mailbox_reports_only_process_evidence(
    home: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(cli_doctor, "external_mailbox_running", Mock(return_value=True))
    connect = Mock(side_effect=AssertionError)
    monkeypatch.setattr(cli_doctor, "connect_query_database", connect)
    assert not list(home.iterdir())
    assert diagnose().service == "external_mailbox_running"
    assert not list(home.iterdir())
    before = tree(home)
    view = presentation(None)
    assert "external Mailbox LaunchAgent is running" in view["headline"]
    assert "upgrade-or-reconfigure" in view["hint"]
    assert view["details"] == []
    assert view["command"] == ""
    assert str(home) not in str(view)
    assert diagnose().database == "unverified"
    connect.assert_not_called()
    assert tree(home) == before


@pytest.mark.parametrize("explicit", [True, False])
def test_mailbox_cannot_mask_database_failure(
    home: Path, monkeypatch: pytest.MonkeyPatch, *, explicit: bool
) -> None:
    mailbox = Mock(return_value=True)
    monkeypatch.setattr(cli_doctor, "external_mailbox_running", mailbox)
    db = home / "selected.sqlite" if explicit else inspect_installation().db
    args = ["doctor", "--db", str(db)] if explicit else ["doctor"]
    if explicit:
        assert invoke(*args, "--json").exit_code == 1
    initialize_database(db)
    before = tree(home)
    with database_access_lock(db, exclusive=True, create=False):
        result = invoke(*args, "--json")
        assert result.exit_code == 1
        assert json.loads(result.stdout)["database"] == "busy"
        plain = invoke(*args)
        assert plain.exit_code == 1
        assert "database is busy" in plain.stdout
    ready = invoke(*args, "--json", check=True)
    assert json.loads(ready.stdout)["database"] == "ready"
    mailbox.assert_not_called()
    assert tree(home) == before


def test_readiness_with_no_phones_or_revoked_credentials(home: Path) -> None:
    record = save(home)
    db = Path(record.db_identity.path)
    assert diagnose().service == "unknown"
    activity(db)
    with connect_database(db) as conn:
        _ = conn.execute("update receiver_tokens set revoked_at='synthetic'")
    view = presentation(None)
    assert view["headline"] == "No phones paired"
    assert shlex.split(view["command"])[1:] == ["setup"]
    assert view["hint"] == "Pair your iPhone to start syncing."


@pytest.mark.parametrize(
    "cause", ["busy", "missing_lifecycle_lock", "wal", "permissions"]
)
def test_unavailable_is_actionable_and_unchanged(home: Path, cause: str) -> None:
    db = home / "manual.sqlite"
    initialize_database(db)
    if cause == "wal":
        Path(f"{db}-wal").touch(mode=0o600)
    if cause == "missing_lifecycle_lock":
        Path(f"{db}.lifecycle.lock").unlink()
        assert "receiver owner" in presentation(db)["hint"]
    if cause == "wal":
        assert "read-only folder" in presentation(db)["hint"]
    if cause == "permissions":
        db.chmod(0o000)
    before = tree(home)
    if cause == "busy":
        with database_access_lock(db, exclusive=True, create=False):
            assert "Another process" in run(home, "--db", str(db)).stdout
            result = run(home, "--db", str(db), "--json")
    else:
        result = run(home, "--db", str(db), "--json")
    assert result.returncode == 1
    assert json.loads(result.stdout)["database"] == (
        "unverified" if cause == "permissions" else cause
    )
    assert tree(home) == before


@pytest.mark.parametrize(("redirect", "code"), [("0<&-", 0), ("1>&-", 1), ("2>&-", 0)])
def test_closed_doctor_streams(home: Path, redirect: str, code: int) -> None:
    cli = Path(sysconfig.get_path("scripts")) / "health-bridge"
    result = subprocess.run(
        ["/bin/sh", "-c", f'exec "$@" {redirect}', "sh", str(cli), "doctor"],
        env={"HOME": str(home), "PATH": ""},
        capture_output=True,
        check=False,
        timeout=10,
    )
    assert result.returncode == code
    assert result.stderr == b""
    assert not list(home.iterdir())


@pytest.mark.parametrize(("name", "expected"), [(b"\xff", 1), ("a\u00a0b".encode(), 0)])
def test_non_renderable_database_uses_exact_python_path(
    home: Path,
    name: bytes,
    expected: int,
) -> None:
    cli = Path(sysconfig.get_path("scripts")) / "health-bridge"
    path = home / os.fsdecode(name)
    initialize_database(home / name.decode("utf-8", errors="replace"))
    args = ["--db", str(path)]
    plain = run(home, *args)
    machine = run(home, *args, "--json")
    master, slave = os.openpty()
    try:
        interactive = subprocess.run(
            [str(cli), "doctor", *args],
            cwd=home,
            env={"HOME": str(home), "PATH": os.environ["PATH"]},
            stdin=slave,
            stdout=slave,
            stderr=slave,
            check=False,
            timeout=10,
        )
        os.set_blocking(master, False)
        raw = os.read(master, 8192)
    finally:
        os.close(slave)
        os.close(master)
    assert interactive.returncode == plain.returncode == machine.returncode == expected
    assert raw.replace(b"\r\n", b"\n") == plain.stdout.encode()
    assert "Reinstall" not in plain.stdout
    assert "\ufffd" not in plain.stdout
    assert json.loads(machine.stdout)["database"] == (
        "ready" if expected == 0 else "unavailable"
    )


def test_implicit_custom_scope_never_replays_as_fresh(
    home: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setenv("XDG_CONFIG_HOME", str(home / "custom"))
    record = save(home)
    db = Path(record.db_identity.path)
    activity(db)
    healthy = presentation(None)
    assert healthy["tone"] == "success"
    assert healthy["command"] == healthy["hint"] == ""
    Path(f"{db}-wal").touch(mode=0o600)
    for chosen in (None, db):
        view = presentation(chosen)
        assert view["command"] == ""
        assert "original terminal" in view["hint"]
        assert str(home) not in json.dumps(view)
    monkeypatch.delenv("XDG_CONFIG_HOME")
    assert diagnose().installation is State.FRESH


def test_explicit_retry_replays_exact_database_in_clean_shell(
    home: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    db = home / "space ' 雪.sqlite"
    initialize_database(db)
    other = home / "second"
    other.mkdir(mode=0o700)
    if sys.platform == "darwin":
        # Seed the second home's stable lock before read-only inspection.
        with monkeypatch.context() as patch:
            patch.setenv("HOME", str(other))
            with database_access_lock(db, exclusive=False, create=False):
                pass
    Path(f"{db}-wal").touch(mode=0o600)
    monkeypatch.chdir(home)
    command = presentation(Path(db.name))["command"]
    assert shlex.split(command)[-2:] == ["--db", str(db)]
    before = tree(other)
    result = subprocess.run(
        ["/bin/sh", "-c", command],
        cwd=other,
        env={
            "HOME": str(other),
            "PATH": "",
            "XDG_CONFIG_HOME": str(other / "settings"),
        },
        check=False,
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert result.returncode == 1
    assert "write log" in result.stdout
    assert "original terminal" in result.stdout
    assert tree(other) == before


def test_darwin_retry_refuses_missing_lock_in_fresh_home(
    home: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(sys, "platform", "darwin")
    db = home / "receiver.sqlite"
    initialize_database(db)
    Path(f"{db}-wal").touch(mode=0o600)
    other = home / "second"
    other.mkdir(mode=0o700)
    monkeypatch.setenv("HOME", str(other))
    monkeypatch.setenv("XDG_CONFIG_HOME", str(other / "settings"))
    before = tree(home)
    view = presentation(db)
    assert view["headline"] == "Cannot read the receiver database"
    assert "original terminal" in view["hint"]
    assert tree(home) == before


def test_interrupted_setup_replays_setup(home: Path) -> None:
    _ = save(home, "interrupted")
    view = presentation(None)
    assert view["hint"] == "Resume where you left off."
    assert shlex.split(view["command"])[1:] == ["setup"]


def test_inactive_background_receiver_offers_start(
    home: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    record = fixture(home, monkeypatch)
    activity(Path(record.db_identity.path), age=480)
    view = presentation(None)
    assert view["details"][0] == "Last active · 8m ago"
    assert view["hint"] == "Start the background receiver."
    assert shlex.split(view["command"])[1:] == ["start"]


def test_stop_overrides_last_heartbeat_immediately(
    home: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _ = owned(home, monkeypatch)
    db = inspect_installation().db
    activity(db, age=4)
    assert control("stop").ok
    assert read_report(db, existing_only=True).service == "recent_heartbeat"
    before = tree(home)
    view = presentation(None)
    assert view["headline"] == "Receiver stopped"
    assert view["tone"] == "warning"
    assert shlex.split(view["command"])[1:] == ["start"]
    assert diagnose().service == "stopped"
    status = receiving_status()
    assert status.state == "stopped"
    assert status.command == view["command"]
    assert tree(home) == before


@pytest.mark.parametrize("empty_run", [False, True])
def test_no_synced_records_is_not_green(home: Path, *, empty_run: bool) -> None:
    db = Path(save(home).db_identity.path)
    activity(db)
    with connect_database(db) as cx:
        if empty_run:
            _ = cx.execute("update sync_runs set sample_count=0")
        else:
            _ = cx.execute("delete from sync_runs")
    view = presentation(None)
    assert view["tone"] == "info"
    assert view["headline"] == "Paired — waiting for your first sync"
    assert "Last sync · none yet" in view["details"]
    assert "Allow Health Access" in view["hint"]
    assert "Sync Now" in view["hint"]
    assert (diagnose().last_accepted_age_seconds is not None) == empty_run
    assert run(home).returncode == 0


def test_drift_and_retention_have_specific_next_steps(home: Path) -> None:
    record = save(home)
    path = config_directory() / RECORD
    old = record.executable.model_copy(
        update={"path": str(home / "gone/health-bridge")}
    )
    moved = record.model_copy(update={"executable": old})
    _ = path.write_text(moved.model_dump_json())
    assert shlex.split(presentation(None)["command"])[1:] == ["update", "--json"]
    retained = moved.model_copy(
        update={"phase": "retained", "service_receipt": None, "route_receipt": None}
    )
    _ = path.write_text(retained.model_dump_json())
    view = presentation(None)
    assert "restore receiving" in view["hint"]
    assert shlex.split(view["command"])[1:] == ["setup"]


@pytest.mark.parametrize("moved", [False, True])
def test_interrupted_removal_replays_uninstall(home: Path, *, moved: bool) -> None:
    record = save(home, "interrupted")
    entry = record.executable
    if moved:
        entry = entry.model_copy(update={"path": str(home / "gone/health-bridge")})
    pending = record.model_copy(update={"executable": entry, "removal_pending": True})
    path = config_directory() / RECORD
    _ = path.write_text(pending.model_dump_json())
    before = tree(home)
    view = presentation(None)
    assert view["headline"] == "Removal was interrupted"
    assert shlex.split(view["command"])[1:] == ["uninstall", "--json"]
    assert tree(home) == before
