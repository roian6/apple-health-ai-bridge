"""One profile transaction with consent, bounded backup and readback proof."""

import json
import os
import re
import secrets
import stat
import subprocess  # nosec B404
from collections.abc import Callable
from dataclasses import dataclass, replace
from importlib.metadata import PackageNotFoundError
from pathlib import Path
from typing import Final, cast

from health_bridge import connect_config as files
from health_bridge import connect_probe
from health_bridge.cli_installation import (
    FileIdentity,
    Installation,
    State,
    check_parent,
    config_directory,
    inspect_installation,
)
from health_bridge.cli_setup_lock import checkpoint_phase
from health_bridge.cli_tailscale import fingerprint
from health_bridge.cli_ui_protocol import (
    ROOT_HINT,
    ClientApply,
    ClientInput,
    renderable_path,
    renderable_roots,
    strict_json,
)
from health_bridge.connect_adapters import (
    ABSOLUTE,
    ADAPTERS,
    LOCAL,
    PROJECT,
    PROVIDER,
    Adapter,
    SelectionError,
    confirm_host,
    host_name,
    target,
    validate_path,
)
from health_bridge.connect_json import ManualProfile
from health_bridge.connect_probe import Origin
from health_bridge.connect_profiles import (
    Document,
    descriptor,
    manual_entry,
    matches,
    parse,
)
from health_bridge.private_files import ensure_private_directory
from health_bridge.storage._database_lock_files import flock, require_path_identity

_ERRORS: Final = (
    OSError,
    ValueError,
    RuntimeError,
    LookupError,
    subprocess.SubprocessError,
    PackageNotFoundError,
)
RECEIPT_VERSION: Final = 2
_UNSAFE: Final = "Check the database, installed CLI, JSON settings and permissions."
_CHANGE: Final = (
    "The profile or receiver changed. Review the current settings and retry."
)
_CONFLICT: Final = "A different health-bridge entry exists. Review it in the app."
_FOREIGN: Final = "This entry is not owned by this connection. It was left unchanged."


@dataclass(frozen=True, slots=True)
class Result:
    state: str
    message: str
    path: str = ""
    host: str = ""
    entry: str = ""
    notice: str = ""
    backup: str = ""
    readable: bool = False
    empty: bool | None = None
    next_step: str = ""
    snapshot: str = ""

    @property
    def code(self) -> int:
        if self.state == "invalid":
            return 2
        return int(
            self.state
            not in {
                "manual",
                "preview",
                "saved",
                "removed",
                "matching",
                "equivalent",
                "absent",
            }
        )


@dataclass(frozen=True, slots=True)
class ProfileRef:
    """Private locator, bound to the same installation, file and user as consent."""

    client: str
    path: Path
    folder: Path
    owner: str
    recorded: FileIdentity | None

    @classmethod
    def for_database(
        cls,
        client: str,
        path: Path,
        installation: Installation | None,
        db: FileIdentity,
    ) -> "ProfileRef":
        return cls(
            client,
            path,
            config_directory(),
            fingerprint(
                installation.installation_id if installation else "", db.model_dump()
            ),
            installation.executable if installation else None,
        )

    @property
    def receipt(self) -> Path:
        return self.folder / (
            "connection-" + fingerprint(self.client, str(self.path)) + ".json"
        )

    def scope(self, origin: Origin) -> str:
        # A verified reinstall can replace the script at this exact location.
        # Preserve the original guided binding. Standalone databases have no
        # installation receipt, so bind them to the verified path and device.
        current = origin.executable
        if self.recorded and (self.recorded.path, self.recorded.device) != (
            current.path,
            current.device,
        ):
            raise files.ChangedError
        return fingerprint(
            host_name(),
            os.getuid(),
            str(self.folder),
            self.client,
            str(self.path),
            self.recorded.model_dump()
            if self.recorded
            else current.model_dump(exclude={"inode"}),
            origin.database.model_dump(),
        )

    def metadata(self, scope: str) -> dict[str, object]:
        return {
            "schema_version": RECEIPT_VERSION,
            "scope": fingerprint(scope, self.owner),
            "owner": self.owner,
            "client": self.client,
            "path": str(self.path),
        }


@dataclass(frozen=True, slots=True)
class Plan:
    view: Result
    origin: Origin
    adapter: Adapter
    before: files.Snapshot | None
    after: bytes
    ref: ProfileRef
    previous: files.Snapshot | None
    expected: dict[str, object]
    created_group: int
    scope: str
    refresh: bool = False

    @property
    def proof_only(self) -> bool:
        return (
            self.refresh and self.before is not None and self.after == self.before.data
        )


def _origin(inputs: ClientInput) -> tuple[Origin, Installation | None] | None:
    db = validate_path(inputs.db) if inputs.db else None
    source = inspect_installation(db)
    if inputs.disconnect and source.state == State.AMBIGUOUS:
        # A verified reinstall can clear tracking for the same saved database.
        candidate = inspect_installation(db, allow_upgrade=True)
        if candidate.installation:
            source = candidate
    if source.state == State.FRESH and db is None:
        return None
    # Let the owner supply the exact path for an opaque legacy receipt
    # while uninstall is pending. New connections stay disabled.
    pending_removal = (
        inputs.disconnect
        and source.state == State.INTERRUPTED
        and source.installation is not None
        and source.installation.removal_pending
    )
    if source.state not in {State.SAVED, State.UNOWNED} and not pending_removal:
        raise ValueError
    if not renderable_path(str(source.db)):
        raise SelectionError(ABSOLUTE)
    current = Origin.observe(source.db)
    record = source.installation
    if record and current.database != record.db_identity:
        raise files.ChangedError
    return current, record


def _receipt(
    profile: Document, saved: files.Snapshot, *, created: int
) -> dict[str, object]:
    return {
        "entry": fingerprint(profile.original()),
        # Preserve the v1 boolean for single-container profiles.
        "created_group": bool(created) if created <= 1 else created,
        "device": saved.identity[0],
        "inode": saved.identity[1],
    }


def owned_group(
    ref: ProfileRef,
    origin: Origin,
    profile: Document,
    current: files.Snapshot | None,
    previous: files.Snapshot | None,
) -> int | None:
    if not current or not previous or not profile.entry:
        return None
    try:
        receipt = _receipt(profile, current, created=0)
    except ValueError:
        return None
    return _verified_group(ref, origin, receipt, previous)


def _verified_group(
    ref: ProfileRef,
    origin: Origin,
    receipt: dict[str, object],
    previous: files.Snapshot,
) -> int | None:
    scope = ref.scope(origin)
    # The first receipts carry only a scope digest. They remain valid at
    # an independently selected, verified location (including legacy defaults).
    for fields in (ref.metadata(scope), {"schema_version": 1, "scope": scope}):
        for created in (False, True, 2):
            if (
                _encode({**receipt, **fields, "created_group": created})
                == previous.data
            ):
                return int(created)
    return None


def _encode(data: dict[str, object]) -> bytes:
    return (json.dumps(data, sort_keys=True) + "\n").encode()


def _identity(snapshot: files.Snapshot | None) -> object:
    return (snapshot.identity, snapshot.digest) if snapshot else None


def _profile_identity(path: Path) -> tuple[int, ...] | None:
    """Inspect only metadata. A replacement may have arbitrary contents."""
    check_parent(path.parent)
    if path.parent.resolve() != path.parent:
        raise ValueError
    try:
        info = path.lstat()
    except FileNotFoundError:
        return None
    if (
        not stat.S_ISREG(info.st_mode)
        or info.st_uid != os.geteuid()
        or info.st_nlink != 1
    ):
        raise ValueError
    return info.st_dev, info.st_ino, info.st_ctime_ns, info.st_mtime_ns, info.st_size


def _tracked_identity(
    ref: ProfileRef, origin: Origin, previous: files.Snapshot
) -> tuple[int, int] | None:
    """Authenticate the receipt independently of any replacement profile."""
    obj = strict_json(previous.data)
    if not isinstance(obj, dict):
        return None
    fields = cast("dict[str,object]", obj)
    device, inode = fields.get("device"), fields.get("inode")
    digest = fields.get("entry")
    if (
        type(device) is not int
        or type(inode) is not int
        or inode <= 0
        or not isinstance(digest, str)
        or not re.fullmatch("[a-f0-9]{64}", digest)
    ):
        return None
    receipt: dict[str, object] = {"device": device, "inode": inode, "entry": digest}
    if _verified_group(ref, origin, receipt, previous) is None:
        return None
    return device, inode


@dataclass(frozen=True, slots=True)
class Retirement:
    """Consent to forget a detached file, never to publish to its old name."""

    view: Result
    ref: ProfileRef
    current: Origin
    marker: tuple[int, ...] | None
    receipt: files.Snapshot

    def apply(self) -> Callable[[], None]:
        self.current.verify()
        if (
            self.ref.folder != config_directory()
            or _profile_identity(self.ref.path) != self.marker
            or files.read(self.ref.receipt, private=True) != self.receipt
        ):
            raise files.ChangedError
        files.remove(self.ref.receipt, self.receipt)

        def undo() -> None:
            if _profile_identity(self.ref.path) != self.marker:
                raise files.ChangedError
            _ = files.replace(self.ref.receipt, None, self.receipt.data)

        return undo


def stale_tracking(
    ref: ProfileRef, current: Origin, previous: files.Snapshot
) -> Retirement | None:
    # A replacement executable may retire a verified stale receipt. It
    # cannot use the old binding to edit a profile through disconnect.
    bound = Origin(ref.recorded or current.executable, current.database)
    tracked = _tracked_identity(ref, bound, previous)
    if tracked is None and bound != current:
        # An interrupted upgrade can publish a new receipt before the
        # installation checkpoint. Authenticate it against the live entry.
        bound = current
        ref = replace(ref, recorded=current.executable)
        tracked = _tracked_identity(ref, bound, previous)
    if tracked is None:
        return None
    marker = _profile_identity(ref.path)
    missing_entry = None
    if marker and marker[:2] == tracked:
        # Only parse the tracked file. A replacement may have arbitrary
        # contents. An in-place edit can leave the inode but remove the entry.
        missing_entry = files.read(ref.path)
        if not missing_entry or marker != missing_entry.identity[:5]:
            raise files.ChangedError
        try:
            if parse(ADAPTERS[ref.client], missing_entry.data).entry:
                return None
        except ManualProfile:
            return None
    view = Result(
        "preview",
        "Clear stale Health Bridge tracking only?",
        path=str(ref.path),
        host=host_name(),
        notice=(
            "The entry is missing or the profile was removed or replaced. "
            "The profile will stay untouched. "
            "The app may still have access. Review its settings."
        ),
        snapshot=fingerprint(
            "retire",
            ref.owner,
            ref.scope(bound),
            current.executable.model_dump(),
            marker,
            _identity(missing_entry),
            _identity(previous),
        ),
    )
    return Retirement(view, ref, current, marker, previous)


def _manual(
    inputs: ClientInput,
    adapter: Adapter,
    origin: Origin,
    host: str,
    path: Path | None = None,
) -> Result:
    # Never parse a rich profile for an executable or run an app command.
    empty = connect_probe.smoke(origin)
    message = (
        "This OpenClaw profile uses rich JSON5. The file was left untouched."
        if path
        else f"{adapter.name} uses manual app settings."
    )
    if inputs.disconnect:
        next_step = {
            "warp": (
                "Open Settings > Agents > MCP servers in Warp and remove health-bridge."
            ),
            "cherry-studio": (
                "Open Settings > MCP > MCP Servers in Cherry Studio and "
                "remove health-bridge."
            ),
            "openclaw": (
                "Review mcp.servers in the selected profile. Remove only "
                "the intended health-bridge entry, then reload OpenClaw."
            ),
        }[inputs.client]
    else:
        next_step = (
            (
                "Merge this block at the top level of openclaw.json (or add the "
                "health-bridge entry inside your existing mcp.servers object) "
                "without replacing other settings. "
            )
            if path
            else ""
        ) + adapter.next_step
    return Result(
        "manual",
        message,
        path=str(path) if path else "",
        host=host,
        entry="" if inputs.disconnect else manual_entry(inputs.client, origin),
        notice="" if inputs.disconnect else f"{PROVIDER} {LOCAL}",
        readable=True,
        empty=empty,
        next_step=next_step,
    )


def _plan(inputs: ClientInput) -> Result | Plan | Retirement:
    host = confirm_host(inputs.host)
    adapter, path = target(inputs)
    selected = _origin(inputs)
    if selected is None:
        return Result(
            "unavailable", "No receiver database yet. Run health-bridge setup first."
        )
    origin, owner = selected
    same_install = not owner or (owner.executable.path, owner.executable.device) == (
        origin.executable.path,
        origin.executable.device,
    )
    if path is None:
        if not same_install:
            raise ValueError
        return _manual(inputs, adapter, origin, host)
    ref = ProfileRef.for_database(inputs.client, path, owner, origin.database)
    previous = files.read(ref.receipt, private=True)
    if inputs.disconnect and previous:
        retirement = stale_tracking(ref, origin, previous)
        if retirement:
            return retirement
    if not same_install:
        raise ValueError
    return _profile(inputs, ref, origin, adapter, host, previous)


def _profile(  # noqa: PLR0913 - selected profile and checked private receipt
    inputs: ClientInput,
    ref: ProfileRef,
    origin: Origin,
    adapter: Adapter,
    host: str,
    previous: files.Snapshot | None,
) -> Result | Plan:
    path = ref.path
    before = files.read(path)
    try:
        document = parse(adapter, before.data if before else None)
    except ManualProfile:
        return _manual(inputs, adapter, origin, host, path)
    if inputs.disconnect and previous and not document.entry:
        # A valid retirement would already have been offered.
        raise files.ChangedError
    expected = descriptor(inputs.client, adapter, origin)
    scope = ref.scope(origin)
    ownership = owned_group(ref, origin, document, before, previous)
    notice = " ".join((PROVIDER, LOCAL, PROJECT if inputs.workspace else "")).strip()
    view = Result(
        "preview",
        "Remove the recorded entry?"
        if inputs.disconnect
        else "Save this read-only connection?",
        path=str(path),
        host=host,
        entry=json.dumps(expected, ensure_ascii=False),
        notice=notice,
        snapshot=fingerprint(
            scope,
            ref.owner,
            origin.executable.model_dump(),
            inputs.disconnect,
            inputs.workspace,
            _identity(before),
            _identity(previous),
        ),
    )
    work = _edit(view, document, expected, ownership, previous, inputs)
    if isinstance(work, Result):
        return work
    if len(work) > files.LIMIT:
        raise ValueError
    updated = parse(adapter, work)
    if inputs.disconnect:
        if updated.entry:
            raise ValueError
    elif not matches(updated.descriptor, expected):
        raise ValueError
    return Plan(
        view,
        origin,
        adapter,
        before,
        work,
        ref,
        previous,
        expected,
        document.created,
        scope,
    )


def _edit(  # noqa: PLR0913 - compare selected document, receipt and generated entry
    view: Result,
    document: Document,
    expected: dict[str, object],
    ownership: int | None,
    previous: files.Snapshot | None,
    inputs: ClientInput,
) -> Result | bytes:
    if inputs.disconnect:
        if not document.entry:
            return replace(view, state="absent", message="No entry to remove.")
        if ownership is None or not matches(document.descriptor, expected):
            return replace(view, state="conflict", message=_FOREIGN)
        return document.remove(created_group=ownership)
    if document.entry:
        equivalent = matches(document.descriptor, expected)
        if inputs.client in {"cursor", "vscode", "claude-desktop", "claude-code"}:
            # These clients also accept the same stdio descriptor with type omitted.
            alternate = dict(expected)
            if "type" in alternate:
                del alternate["type"]
            else:
                alternate["type"] = "stdio"
            equivalent |= matches(document.descriptor, alternate)
        return _existing(view, equivalent=equivalent, owned=ownership is not None)
    if previous:
        return replace(view, state="conflict", message=_CHANGE)
    return document.insert(expected)


def _existing(view: Result, *, equivalent: bool, owned: bool) -> Result:
    if not equivalent:
        return replace(view, state="conflict", message=_CONFLICT)
    return replace(
        view,
        state="matching" if owned else "equivalent",
        message="Already connected. Settings unchanged."
        if owned
        else "An equivalent entry already exists. This CLI did not take ownership.",
    )


@dataclass(slots=True)
class _Publication:
    """Roll back only the exact replacements, rebinding the prior receipt's inode."""

    plan: Plan
    saved: files.Snapshot
    receipt: files.Snapshot | None

    def restore(self) -> None:
        plan = self.plan
        path, owner = plan.ref.path, plan.ref.receipt
        if files.read(owner, private=True) != self.receipt:
            raise files.ChangedError
        if plan.proof_only and plan.previous:
            if files.read(path, private=True) != self.saved:
                raise files.ChangedError
            if self.receipt != plan.previous:
                _ = files.replace(owner, self.receipt, plan.previous.data)
            return
        if plan.before is None:
            files.remove(path, self.saved)
        else:
            restored = files.replace(path, self.saved, plan.before.data)
            if plan.previous:
                old = cast("dict[str,object]", strict_json(plan.previous.data))
                old.update(device=restored.identity[0], inode=restored.identity[1])
                _ = files.replace(owner, self.receipt, _encode(old))
                return
        if self.receipt:
            files.remove(owner, self.receipt)

    def verify(self) -> Result:
        plan = self.plan
        path, owner = plan.ref.path, plan.ref.receipt
        current = files.read(path, private=True)
        if not current or current != self.saved or current.data != plan.after:
            raise files.ChangedError
        profile = parse(plan.adapter, current.data)
        if plan.previous and not plan.refresh:
            if profile.entry:
                raise ValueError
            try:
                files.remove(owner, plan.previous)
            except OSError:
                if not files.read(owner, private=True):
                    self.receipt = None
                raise
            self.receipt = None
            return replace(
                plan.view,
                state="removed",
                message="Connection removed.",
                next_step="Reload the app to stop using this connection.",
            )
        if not matches(profile.descriptor, plan.expected):
            raise ValueError
        empty = connect_probe.smoke(plan.origin)
        if files.read(path, private=True) != self.saved:
            raise files.ChangedError
        self._record(profile)
        return replace(
            plan.view,
            state="saved",
            message="Settings saved.",
            readable=True,
            empty=empty,
            next_step=plan.adapter.next_step + " AI response unverified.",
        )

    def _record(self, profile: Document) -> None:
        plan = self.plan
        owner = plan.ref.receipt
        fields = _receipt(profile, self.saved, created=plan.created_group)
        data = _encode({**fields, **plan.ref.metadata(plan.scope)})
        if plan.proof_only and plan.previous and data == plan.previous.data:
            if files.read(owner, private=True) != plan.previous:
                raise files.ChangedError
        else:
            try:
                self.receipt = files.replace(owner, plan.previous, data)
            except files.PublicationError as exc:
                self.receipt = exc.saved
                raise


def publish_profile(plan: Plan) -> tuple[Result, Callable[[], None] | None]:
    """Caller holds the config directory lock through commit and any later undo."""
    if (
        plan.ref.folder != config_directory()
        or plan.scope != plan.ref.scope(plan.origin)
        or files.read(plan.ref.receipt, private=True) != plan.previous
        or files.read(plan.ref.path) != plan.before
    ):
        raise files.ChangedError
    if plan.before and not plan.proof_only:
        backup = plan.ref.folder / ("profile-" + secrets.token_hex(16) + ".bak")
        kept = files.replace(backup, None, plan.before.data)
        if files.read(backup, private=True) != kept:
            raise files.ChangedError
        plan = replace(plan, view=replace(plan.view, backup=str(backup)))
    plan.origin.verify()
    if files.read(plan.ref.receipt, private=True) != plan.previous:
        raise files.ChangedError
    try:
        saved = (
            plan.before
            if plan.before and plan.proof_only
            else files.replace(plan.ref.path, plan.before, plan.after)
        )
    except files.PublicationError as exc:
        effect = _Publication(plan, exc.saved, plan.previous)
    else:
        effect = _Publication(plan, saved, plan.previous)
        try:
            return effect.verify(), effect.restore
        except _ERRORS:
            pass  # Recover the exact publication below.
    try:
        effect.restore()
    except _ERRORS:
        return replace(
            plan.view,
            state="conflict",
            message="Verification failed. Check the profile before restoring it.",
        ), None
    return replace(
        plan.view,
        state="rolled_back",
        message="Verification failed. Restored the previous settings.",
    ), None


@checkpoint_phase()
def _apply(inputs: ClientApply) -> Result:
    if not inputs.confirmed:
        return Result("declined", "No settings changed.")
    plan = _plan(inputs)
    if isinstance(plan, Result) or plan.view.snapshot != inputs.snapshot:
        return Result("conflict", _CHANGE)
    folder = config_directory()
    ensure_private_directory(folder)
    fd = os.open(folder, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        flock(fd, exclusive=True, nonblocking=True)
        require_path_identity(config_directory(), os.fstat(fd))
        if _plan(inputs) != plan:
            raise files.ChangedError
        if isinstance(plan, Retirement):
            _ = plan.apply()
            return replace(
                plan.view,
                state="removed",
                message=(
                    "Cleared stale Health Bridge tracking. The profile was left "
                    "untouched. The app may still have access. Review its settings."
                ),
                snapshot="",
            )
        return publish_profile(plan)[0]
    finally:
        os.close(fd)


def connection(inputs: ClientInput) -> Result:
    if not renderable_roots():
        return Result("invalid", ROOT_HINT)
    try:
        result = _apply(inputs) if isinstance(inputs, ClientApply) else _plan(inputs)
        return result if isinstance(result, Result) else result.view
    except SelectionError as exc:
        return Result("invalid", str(exc))
    except files.UnsupportedError:
        return Result(
            "unavailable",
            "Use a local filesystem that supports atomic profile changes.",
        )
    except files.ChangedError:
        return Result("conflict", _CHANGE)
    except _ERRORS:
        return Result("unavailable", _UNSAFE)
