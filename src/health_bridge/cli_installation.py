"""Read-only discovery of the single local installation record."""

import base64
import csv
import hashlib
import json
import operator
import os
import shlex
import stat
import sys
import sysconfig
from dataclasses import dataclass
from enum import StrEnum
from importlib.metadata import distributions
from pathlib import Path
from typing import Annotated, ClassVar, Final, Literal, Self, cast

from pydantic import BaseModel, ConfigDict, Field, model_validator

from health_bridge import __version__
from health_bridge.private_files import (
    PRIVATE_DIRECTORY_MODE,
    PRIVATE_FILE_MODE,
    require_private_parent,
)
from health_bridge.storage._database_lock_files import require_path_identity

RECORD: Final = "installation.json"
PENDING: Final = ".installation.pending"
_MAX_SCRIPT: Final = 8192
MAX_RECORD: Final = 16_384
_SERVICE_FILE_COUNT: Final = 3
ArtifactProof = Annotated[str, Field(pattern=r"^[a-f0-9]{64}$")]
Identifier = Annotated[str, Field(pattern=r"^[0-9a-f]{32}$")]


class State(StrEnum):
    FRESH = "fresh"
    SAVED = "saved"
    INTERRUPTED = "interrupted"
    RETAINED = "retained"
    UNOWNED = "unowned_existing"
    HISTORICAL = "historical_preview"
    INCOMPATIBLE = "incompatible"
    AMBIGUOUS = "ambiguous"


class _Metadata(BaseModel):
    model_config: ClassVar[ConfigDict] = ConfigDict(
        strict=True, extra="forbid", frozen=True
    )


class FileIdentity(_Metadata):
    path: str
    device: int
    inode: int

    @classmethod
    def capture(cls, path: Path) -> Self:
        entry = path.lstat()
        if not stat.S_ISREG(entry.st_mode) or entry.st_nlink != 1:
            raise ValueError
        return cls(path=str(path.absolute()), device=entry.st_dev, inode=entry.st_ino)


class Receiving(_Metadata):
    route: Literal["lan", "https", "tailscale"]
    upload: str = Field(max_length=2048)
    host: str
    background: bool
    stopped: bool = False
    service_file: FileIdentity | None = None
    pending_service: Identifier | None = None
    create_serve: bool = False
    route_scope: str = Field(default="", pattern=r"^([0-9a-f]{64})?$")
    route_snapshot: str = Field(default="", pattern=r"^([0-9a-f]{64})?$")


class PairingPage(_Metadata):
    invitation: Identifier
    file: FileIdentity
    digest: str = Field(pattern=r"^[a-f0-9]{64}$")
    modified_ns: int
    changed_ns: int
    created_at: str
    expires_at: str
    pending: bool
    replaces: Identifier | None = None


class Installation(_Metadata):
    schema_version: Literal[1] = 1
    canonical_home: str
    uid: int
    installation_id: Identifier
    package_version: str = Field(
        default=__version__, max_length=64, pattern=r"^[0-9A-Za-z.+-]*$"
    )
    # Keep ordinary v1 checkpoints readable by older strict parsers.
    removal_pending: bool = Field(default=False, exclude_if=operator.not_)
    mailbox_removal: tuple[ArtifactProof, ...] = Field(
        default=(), max_length=5, exclude_if=operator.not_
    )
    executable: FileIdentity
    db_identity: FileIdentity
    transport: Literal["direct", "icloud-mailbox"]
    phase: Literal["saved", "interrupted", "retained"]
    service_receipt: Identifier | None = None
    route_receipt: Identifier | None = None
    receiving: Receiving | None = None
    primary_phone: Identifier | None = None
    pairing_page: PairingPage | None = None
    added_phones: tuple[Identifier, ...] = ()
    added_page: PairingPage | None = None
    mailbox_binding: str | None = Field(default=None, pattern=r"^[a-f0-9]{64}$")
    native_identity: str | None = Field(default=None, pattern=r"^[a-f0-9]{64}$")

    @property
    def removing(self) -> bool:
        """Only an interrupted uninstall authorizes a removal retry."""
        return self.phase == "interrupted" and self.removal_pending

    @property
    def retained(self) -> bool:
        """Only a fully retired record can rebind without live service checks."""
        return (
            self.phase == "retained"
            and not self.removal_pending
            and not self.service_receipt
            and not self.route_receipt
            and not self.mailbox_binding
            and not (
                self.receiving
                and (self.receiving.service_file or self.receiving.pending_service)
            )
        )

    def selected(self, *, added: bool) -> PairingPage | None:
        return self.added_page if added else self.pairing_page

    @model_validator(mode="after")
    def distinct_scopes(self) -> Self:
        if self.mailbox_removal and not (
            self.removing
            and self.transport == "icloud-mailbox"
            and self.service_receipt
            and self.native_identity
            and self.mailbox_binding
            and len(self.mailbox_removal) >= _SERVICE_FILE_COUNT
        ):
            raise ValueError
        if self.added_page and (
            not self.added_phones
            or (
                self.pairing_page
                and self.added_page.invitation == self.pairing_page.invitation
            )
        ):
            raise ValueError
        if self.primary_phone in self.added_phones or len(
            set(self.added_phones)
        ) != len(self.added_phones):
            raise ValueError
        return self

    def verify(self, *, allow_upgrade: bool = False) -> None:
        if self.canonical_home != str(home_directory()) or self.uid != os.getuid():
            raise ValueError
        if allow_upgrade:
            # A previous entry need no longer exist. Its path is data only.
            path = Path(self.executable.path)
            if (
                not path.is_absolute()
                or path.name != "health-bridge"
                or ".." in path.parts
                or not self.executable.path.isprintable()
                or str(path) != self.executable.path
            ):
                raise ValueError
        else:
            # Installers replace the generated console script on every upgrade.
            # Verify the current launcher at the same location. Keep the original
            # inode in the receipt for explicit reconciliation of dependent files.
            current = executable_identity()
            if (current.path, current.device) != (
                self.executable.path,
                self.executable.device,
            ):
                raise ValueError
        db = Path(self.db_identity.path)
        if (
            not db.is_absolute()
            or not str(db).isprintable()
            or db.resolve(strict=True) != db
        ):
            raise ValueError
        if self.db_identity != database_identity(Path(self.db_identity.path)):
            raise ValueError


@dataclass(frozen=True, slots=True)
class Snapshot:
    state: State
    db: Path
    installation: Installation | None = None


def home_directory() -> Path:
    home = Path.home()
    if (
        not home.is_absolute()
        or home.resolve(strict=True) != home
        or home.lstat().st_uid != os.getuid()
        or os.getuid() != os.geteuid()
    ):
        raise ValueError
    require_private_parent(home)
    return home


def _verify_script(path: Path, script: bytes) -> None:
    # Limit discovery to this interpreter's installation, never cwd or PYTHONPATH.
    (package,) = distributions(
        name="apple-health-ai-bridge", path=[sysconfig.get_path("purelib")]
    )
    commands = [
        item.value
        for item in package.entry_points
        if item.group == "console_scripts" and item.name == path.name
    ]
    if (
        package.name != "apple-health-ai-bridge"
        or package.version != __version__
        or commands != ["health_bridge.cli:run"]
        or b"from health_bridge.cli import run" not in script
    ):
        raise ValueError
    (entry,) = [
        item
        for item in package.files or ()
        if item.name == path.name
        and Path(str(item.locate())).resolve(strict=True) == path
    ]
    digest = base64.urlsafe_b64encode(hashlib.sha256(script).digest()).rstrip(b"=")
    if (
        not entry.hash
        or entry.hash.mode != "sha256"
        or entry.hash.value != digest.decode()
    ):
        raise ValueError
    # pip and uv use a shell trampoline for long or space-containing prefixes.
    first, _, rest = script.partition(b"\n")
    if first == b"#!/bin/sh":
        match shlex.split(os.fsdecode(rest.partition(b"\n")[0])):
            case ["exec", program, "$0", "$@"]:
                python = Path(program)
            case _:
                raise ValueError
    elif first.startswith(b"#!"):
        python = Path(os.fsdecode(first[2:]))
    else:
        raise ValueError
    if (
        python.parent != path.parent
        or Path(sys.executable).parent != path.parent
        or not python.name.startswith("python")
        or not python.samefile(sys.executable)
    ):
        raise ValueError


def executable_identity() -> FileIdentity:
    path = Path(sysconfig.get_path("scripts")) / "health-bridge"
    if (
        path.resolve(strict=True) != path
        or not str(path).isprintable()
        or not os.access(path, os.X_OK)
    ):
        raise ValueError
    identity = FileIdentity.capture(path)
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        info = os.fstat(fd)
        if (
            not stat.S_ISREG(info.st_mode)
            or info.st_uid != os.getuid()
            or info.st_mode & (stat.S_IWOTH | stat.S_ISUID | stat.S_ISGID)
            or info.st_nlink != 1
            or (info.st_dev, info.st_ino) != (identity.device, identity.inode)
            or not 0 < info.st_size <= _MAX_SCRIPT
        ):
            raise ValueError
        script = os.read(fd, info.st_size + 1)
        if len(script) != info.st_size:
            raise ValueError
        try:
            _verify_script(path, script)
        except (AttributeError, IndexError, KeyError, TypeError, csv.Error) as exc:
            # Malformed entry point or RECORD metadata cannot prove ownership.
            raise ValueError from exc
        require_path_identity(path, info)
        if (
            os.fstat(fd).st_ctime_ns != info.st_ctime_ns
            or path.resolve(strict=True) != path
        ):
            raise ValueError
        return identity
    finally:
        os.close(fd)


def database_identity(path: Path) -> FileIdentity:
    _check_existing_parent(path.parent)
    entry = path.lstat()
    if entry.st_uid != os.getuid() or stat.S_IMODE(entry.st_mode) != PRIVATE_FILE_MODE:
        raise ValueError
    return FileIdentity.capture(path)


def present(path: Path) -> bool:
    try:
        _ = path.lstat()
    except FileNotFoundError:
        return False
    return True


def check_parent(path: Path) -> None:
    if not path.is_absolute() or ".." in path.parts:
        raise ValueError
    while not present(path):
        path = path.parent
    _check_existing_parent(path)


def _check_existing_parent(path: Path) -> None:
    require_private_parent(path)
    if path.resolve(strict=True) == Path.home() / ".local/share/health-bridge":
        _require_private_directory(path)


def _require_private_directory(folder: Path) -> None:
    entry = folder.lstat()
    if (
        entry.st_uid != os.getuid()
        or stat.S_IMODE(entry.st_mode) != PRIVATE_DIRECTORY_MODE
    ):
        raise ValueError


def config_directory() -> Path:
    home = home_directory()
    root = os.getenv("XDG_CONFIG_HOME")
    folder = (Path(root) if root else home / ".config") / "health-bridge"
    check_parent(folder)
    if present(folder):
        _require_private_directory(folder)
    return folder


def _unique(pairs: list[tuple[str, object]]) -> dict[str, object]:
    fields = dict(pairs)
    if len(fields) != len(pairs):
        raise ValueError
    return fields


def read_record(folder: Path) -> bytes | None:
    path = folder / RECORD
    if not present(path):
        return None
    initial = path.lstat()
    if (
        not stat.S_ISREG(initial.st_mode)
        or initial.st_nlink != 1
        or stat.S_IMODE(initial.st_mode) != PRIVATE_FILE_MODE
        or initial.st_uid != os.getuid()
        or initial.st_size > MAX_RECORD
    ):
        raise ValueError
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        data = os.read(fd, MAX_RECORD + 1)
        current = os.fstat(fd)
        require_path_identity(path, current)
        if (
            not os.path.samestat(current, initial)
            or current.st_ctime_ns != initial.st_ctime_ns
            or len(data) != initial.st_size
        ):
            raise ValueError
        return data
    finally:
        os.close(fd)


def _discover(db: Path, *, explicit: bool, allow_upgrade: bool) -> Snapshot:
    folder = config_directory()
    raw = read_record(folder)
    foreign = any(present(folder / name) for name in ("config.json", "guided.json"))
    if foreign:
        return Snapshot(State.HISTORICAL if raw is None else State.AMBIGUOUS, db)
    if present(folder / PENDING):
        return Snapshot(State.INTERRUPTED, db)
    if raw is not None:
        value = cast("object", json.loads(raw.decode(), object_pairs_hook=_unique))
        if not isinstance(value, dict):
            raise ValueError
        revision = cast("dict[str, object]", value).get("schema_version")
        if type(revision) is not int:
            raise ValueError
        if revision != 1:
            return Snapshot(State.INCOMPATIBLE, db)
        record = Installation.model_validate_json(raw)
        if "package_version" not in record.model_fields_set:
            record = record.model_copy(update={"package_version": ""})
        # Discovery of retained data is read-only. A new executable still
        # needs a verified update or explicit restore before it can receive.
        record.verify(allow_upgrade=allow_upgrade or record.retained)
        saved = Path(record.db_identity.path)
        if not explicit or saved == db:
            return Snapshot(State(record.phase), saved, record)
        return _unmanaged(db, other_saved=record.db_identity)
    return _unmanaged(db)


def _unmanaged(db: Path, *, other_saved: FileIdentity | None = None) -> Snapshot:
    check_parent(db.parent)
    if present(db):
        identity = database_identity(db)
        # An alternate spelling of a managed path must not bypass its phase.
        if other_saved and (identity.device, identity.inode) == (
            other_saved.device,
            other_saved.inode,
        ):
            return Snapshot(State.AMBIGUOUS, db)
        return Snapshot(State.UNOWNED, db)
    if other_saved or any(
        present(Path(f"{db}{suffix}"))
        for suffix in (
            "-wal",
            "-shm",
            "-journal",
            ".lifecycle.lock",
            ".access.lock",
            ".receiver.lock",
        )
    ):
        return Snapshot(State.AMBIGUOUS, db)
    return Snapshot(State.FRESH, db)


def inspect_installation(
    db: Path | None = None, *, allow_upgrade: bool = False
) -> Snapshot:
    target = (db or Path.home() / ".local/share/health-bridge/health.sqlite").absolute()
    try:
        return _discover(target, explicit=db is not None, allow_upgrade=allow_upgrade)
    except (ValueError, OSError, RuntimeError):
        return Snapshot(State.AMBIGUOUS, target)
