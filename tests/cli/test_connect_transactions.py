import json
import os
from pathlib import Path
from typing import cast
from unittest.mock import Mock

import pytest

from health_bridge import connect_config as files
from health_bridge import connect_probe
from health_bridge.cli_connections import Result, connection
from health_bridge.cli_ui_protocol import ClientApply, ClientInput
from health_bridge.connect_adapters import ADAPTERS
from health_bridge.storage import initialize_database


def selection(home: Path, patch: pytest.MonkeyPatch, client: str) -> ClientInput:
    home.chmod(0o700)
    patch.setenv("HOME", str(home))
    patch.delenv("XDG_CONFIG_HOME", raising=False)
    for key in ("SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY"):
        patch.delenv(key, raising=False)
    db = home / "receiver.sqlite"
    initialize_database(db)
    return ClientInput(client=client, db=str(db), config=str(home / "profile.json"))


def confirm(inputs: ClientInput) -> ClientApply:
    plan = connection(inputs)
    assert plan.state == "preview", plan.message
    return ClientApply.model_validate(
        {**inputs.model_dump(), "snapshot": plan.snapshot, "confirmed": True}
    )


def apply(inputs: ClientInput) -> Result:
    return connection(confirm(inputs))


JSON_CLIENTS = tuple(
    key for key, adapter in ADAPTERS.items() if adapter.format == "json"
)


@pytest.fixture(params=JSON_CLIENTS)
def profile(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, request: pytest.FixtureRequest
) -> ClientInput:
    return selection(tmp_path, monkeypatch, cast("str", request.param))


@pytest.mark.parametrize(
    "value",
    [
        b"",
        b"[]",
        b"{",
        b'{"x": 1, "x":2}',
        rb'{"x":{"a":1,"\u0061":3}}',
        b'{"x": NaN}',
        b'{"x": 1e999}',
        b'{"x":1,,}',
        b"{,}",
        b'{"x":1}/*',
        b'{"x":1} extra',
        b"\xff",
    ],
)
def test_invalid_never_rewritten(profile: ClientInput, value: bytes) -> None:
    path = Path(profile.config)
    _ = path.write_bytes(value)
    path.chmod(0o600)
    assert connection(profile).code == 1
    assert path.read_bytes() == value


@pytest.mark.parametrize(
    "case",
    [
        "symlink",
        "hardlink",
        "permission",
        "oversize",
        "directory",
        "wrong_map",
        "parent",
    ],
)
def test_unsafe_profile(profile: ClientInput, case: str) -> None:
    path = Path(profile.config)
    other = path.with_name("other")
    _ = other.write_text("{}")
    other.chmod(0o600)
    if case == "symlink":
        path.symlink_to(other)
    elif case == "hardlink":
        path.hardlink_to(other)
    elif case == "directory":
        path.mkdir(mode=0o700)
    elif case == "parent":
        path.symlink_to(path.parent, target_is_directory=True)
        profile = profile.model_copy(update={"config": str(path / "nested.json")})
    else:
        data = {
            "permission": "{}",
            "oversize": " " * files.LIMIT + "{}",
            "wrong_map": json.dumps({ADAPTERS[profile.client].group: []}),
        }
        _ = path.write_text(data[case])
        path.chmod(0o400 if case == "permission" else 0o600)
    assert connection(profile).code == 1
    assert not (path.parent / ".config").exists()


def test_consent_and_concurrent_edit(profile: ClientInput) -> None:
    path = Path(profile.config)
    request = confirm(profile)
    assert (
        connection(request.model_copy(update={"confirmed": False})).state == "declined"
    )
    assert not path.exists()
    assert not (path.parent / ".config").exists()
    _ = path.write_text("{}")
    path.chmod(0o600)
    assert connection(request).state == "conflict"
    request = confirm(profile)
    replacement = path.with_name("other")
    _ = replacement.write_text("{}")
    replacement.chmod(0o600)
    _ = replacement.replace(path)
    assert connection(request).state == "conflict"
    assert path.read_text() == "{}"


def test_cas_before_replace(
    profile: ClientInput, monkeypatch: pytest.MonkeyPatch
) -> None:
    path = Path(profile.config)
    _ = path.write_text("{}")
    path.chmod(0o600)
    request = confirm(profile)
    original = files.read

    def during_stage(selected: Path, *, private: bool = False) -> files.Snapshot | None:
        if selected == path and list(path.parent.glob(".bridge-*")):
            _ = path.write_text('{"other":true}')
        return original(selected, private=private)

    monkeypatch.setattr(files, "read", during_stage)
    assert connection(request).state == "conflict"
    assert path.read_text() == '{"other":true}'
    assert not list(path.parent.glob(".bridge-*"))


def test_owner_only_backup_noop_and_disconnect(
    profile: ClientInput, monkeypatch: pytest.MonkeyPatch
) -> None:
    verify = Mock(return_value=True)
    monkeypatch.setattr(connect_probe, "smoke", verify)
    path = Path(profile.config)
    original = b'{ "untouched": [1.0, true] }\r\n'
    _ = path.write_bytes(original)
    path.chmod(0o600)
    result = apply(profile)
    assert result.state == "saved"
    backup = Path(result.backup)
    assert backup.read_bytes() == original
    assert backup.stat().st_mode & 0o777 == 0o600
    assert path.stat().st_mode & 0o777 == 0o600
    saved = path.read_bytes()
    previous = path.stat()
    assert connection(profile).state == "matching"
    assert path.read_bytes() == saved
    assert path.stat().st_mtime_ns == previous.st_mtime_ns
    assert os.path.samestat(path.stat(), previous)
    verify.assert_called_once()
    second = path.with_name("alternate.json")
    _ = second.write_bytes(saved)
    second.chmod(0o600)
    foreign = profile.model_copy(update={"config": str(second)})
    assert connection(foreign).state == "equivalent"
    assert (
        connection(foreign.model_copy(update={"disconnect": True})).state == "conflict"
    )
    assert apply(profile.model_copy(update={"disconnect": True})).state == "removed"
    assert path.read_bytes() == original
    assert second.read_bytes() == saved


@pytest.mark.parametrize("previous", [None, b'{"key":"kept"}'])
def test_failed_proof_restores(
    profile: ClientInput, monkeypatch: pytest.MonkeyPatch, previous: bytes | None
) -> None:
    path = Path(profile.config)
    if previous:
        _ = path.write_bytes(previous)
        path.chmod(0o600)
    monkeypatch.setattr(connect_probe, "smoke", Mock(side_effect=OSError))
    result = apply(profile)
    assert result.state == "rolled_back"
    if previous:
        assert path.read_bytes() == previous
        assert Path(result.backup).read_bytes() == previous
    else:
        assert not path.exists()
    assert not list(path.parent.rglob("connection-*.json"))


def test_concurrent_change_during_verification_is_preserved(
    profile: ClientInput, monkeypatch: pytest.MonkeyPatch
) -> None:
    path = Path(profile.config)

    def changed(_origin: connect_probe.Origin) -> bool:
        _ = path.write_text('{"owner":"edited"}')
        return True

    monkeypatch.setattr(connect_probe, "smoke", changed)
    assert apply(profile).state == "conflict"
    assert path.read_text() == '{"owner":"edited"}'


def test_refuse_drift(profile: ClientInput, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(connect_probe, "smoke", Mock(return_value=False))
    path = Path(profile.config)
    assert apply(profile).state == "saved"
    changed = path.read_text().replace('"--db"', '"--other"')
    _ = path.write_text(changed)
    assert connection(profile).state == "conflict"
    assert (
        connection(profile.model_copy(update={"disconnect": True})).state == "conflict"
    )
    assert path.read_text() == changed


def test_directory_sync_failure_restores_profile(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    selected = selection(tmp_path, monkeypatch, "cursor")
    path = Path(selected.config)
    _ = path.write_text("{}")
    path.chmod(0o600)
    original = os.fsync

    def fail_after_replace(fd: int) -> None:
        if (
            os.path.samestat(os.fstat(fd), path.parent.stat())
            and path.read_text() != "{}"
        ):
            raise OSError
        original(fd)

    monkeypatch.setattr(os, "fsync", fail_after_replace)
    assert apply(selected).state == "rolled_back"
    assert path.read_bytes() == b"{}"
