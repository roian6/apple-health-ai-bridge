"""Resolve private connection receipts without scanning client directories."""

import re
from collections.abc import Callable
from dataclasses import dataclass, field, replace
from pathlib import Path
from typing import Final, Literal, cast

from health_bridge import __version__, connect_probe
from health_bridge import connect_config as files
from health_bridge.cli_connections import (
    RECEIPT_VERSION,
    Plan,
    ProfileRef,
    Result,
    owned_group,
    publish_profile,
    stale_tracking,
)
from health_bridge.cli_installation import Installation, config_directory, present
from health_bridge.cli_tailscale import fingerprint
from health_bridge.cli_ui_protocol import ClientInput, renderable_roots, strict_json
from health_bridge.connect_adapters import ADAPTERS, target, validate_path
from health_bridge.connect_probe import Origin
from health_bridge.connect_profiles import descriptor, matches, parse

_RECEIPT: Final = re.compile(r"connection-[0-9a-f]{64}\.json")
_UNKNOWN: Final = "Unverified client profile"
_ERRORS: Final = (ValueError, OSError, RuntimeError, LookupError)
Undo = Callable[[], None]


@dataclass(frozen=True, slots=True)
class ClientPlan:
    label: str
    state: Literal["change", "unchanged", "conflict", "retire"]
    snapshot: str
    _action: Callable[[], Undo] | None = field(default=None, repr=False, compare=False)

    def apply(self) -> Undo:
        """Run only under the caller's verified installation lock."""
        if not self._action or self.state not in {"change", "retire"}:
            raise ValueError
        return self._action()


@dataclass(frozen=True, slots=True)
class _Selection:
    record: Installation
    current: Origin
    upgrade: bool

    def ref(self, client: str, path: Path) -> ProfileRef:
        return ProfileRef.for_database(
            client, path, self.record, self.record.db_identity
        )

    def _legacy(self, receipt: Path) -> ProfileRef:
        # Opaque receipts cannot safely identify custom or project paths.
        # Only try explicit user defaults and compare the exact receipt name.
        for client in ADAPTERS:
            try:
                _, path = target(ClientInput(client=client, scope="user"))
            except _ERRORS:
                continue
            if path and (ref := self.ref(client, path)).receipt == receipt:
                return ref
        raise ValueError

    def resolve(
        self, receipt: Path, previous: files.Snapshot
    ) -> tuple[ProfileRef, Origin] | None:
        obj = strict_json(previous.data)
        if not isinstance(obj, dict):
            raise ValueError  # noqa: TRY004 - malformed private metadata
        data = cast("dict[str,object]", obj)
        old = Origin(self.record.executable, self.record.db_identity)
        if data.get("schema_version") == 1:
            ref = self._legacy(receipt)
            for origin in (old, self.current):
                bound = replace(ref, recorded=origin.executable)
                if data.get("scope") == bound.scope(origin):
                    return bound, origin
            raise ValueError
        ref = self._locator(data, receipt)
        if data.get("owner") != ref.owner:
            # Explicit --db connections for other databases are out of scope.
            return None
        for origin in (old, self.current):
            bound = replace(ref, recorded=origin.executable)
            metadata = bound.metadata(bound.scope(origin))
            if all(data.get(key) == value for key, value in metadata.items()):
                return bound, origin
        raise ValueError

    def _locator(self, data: dict[str, object], receipt: Path) -> ProfileRef:
        owner = data.get("owner")
        if (
            data.get("schema_version") != RECEIPT_VERSION
            or not isinstance(owner, str)
            or not re.fullmatch("[a-f0-9]{64}", owner)
        ):
            raise ValueError
        client, path = data.get("client"), data.get("path")
        if not isinstance(client, str) or not isinstance(path, str):
            raise ValueError  # noqa: TRY004 - malformed private metadata
        ref = self.ref(client, validate_path(path))
        adapter = ADAPTERS[client]
        if (
            adapter.format == "gui"
            or ref.receipt != receipt
            or str(ref.path) != path
            or ref.path.suffix not in adapter.suffixes
            or ref.path.is_relative_to(ref.folder)
        ):
            raise ValueError
        return ref

    def inspect(self, receipt: Path) -> ClientPlan | None:
        label = _UNKNOWN
        token = fingerprint(receipt.name, self.upgrade)
        try:
            previous = files.read(receipt, private=True)
            if not previous:
                raise ValueError
            token = fingerprint(token, previous.identity, previous.digest)
            source = self.resolve(receipt, previous)
            if source is None:
                return None
            ref, old = source
            label = f"{ADAPTERS[ref.client].name} · {ref.path}"
            if retirement := stale_tracking(ref, self.current, previous):
                if self.upgrade:
                    return ClientPlan(label, "conflict", token)
                return ClientPlan(
                    label, "retire", retirement.view.snapshot, retirement.apply
                )
            plan = self._plan(ref, old, previous)
            return self._consent(plan, token, label)
        except _ERRORS:
            return ClientPlan(label, "conflict", token)

    def _plan(self, ref: ProfileRef, old: Origin, previous: files.Snapshot) -> Plan:
        before = files.read(ref.path, private=True)
        if not before:
            raise ValueError
        adapter = ADAPTERS[ref.client]
        profile = parse(adapter, before.data)
        created = owned_group(ref, old, profile, before, previous)
        if created is None or not matches(
            profile.descriptor, descriptor(ref.client, adapter, old)
        ):
            raise ValueError
        expected = descriptor(ref.client, adapter, self.current)
        if self.upgrade and matches(profile.descriptor, expected):
            after = before.data
        else:
            after = profile.remove(created_group=created)
            if self.upgrade:
                remainder = parse(adapter, after)
                created = remainder.created
                after = remainder.insert(expected)
        if len(after) > files.LIMIT:
            raise ValueError
        check = parse(adapter, after)
        if self.upgrade:
            if not matches(check.descriptor, expected):
                raise ValueError
        elif check.entry:
            raise ValueError
        # The receipt was checked against the old binding. A successful
        # update must publish proof for the new installation checkpoint.
        ref = replace(ref, recorded=self.current.executable)
        return Plan(
            view=Result("preview", "", path=str(ref.path)),
            origin=self.current,
            adapter=adapter,
            before=before,
            after=after,
            ref=ref,
            previous=previous,
            expected=expected,
            created_group=created,
            scope=ref.scope(self.current),
            refresh=self.upgrade,
        )

    def _consent(self, plan: Plan, token: str, label: str) -> ClientPlan:
        before = plan.before
        if before is None:
            raise ValueError
        snapshot = fingerprint(
            token,
            plan.scope,
            before.identity,
            before.digest,
            self.record.package_version,
        )
        if (
            self.upgrade
            and self.record.executable == self.current.executable
            and self.record.package_version == __version__
            and before.data == plan.after
        ):
            return ClientPlan(label, "unchanged", snapshot)

        def commit() -> Undo:
            result, undo = publish_profile(plan)
            if not undo:
                raise RuntimeError(result.message)
            return undo

        return ClientPlan(label, "change", snapshot, commit)


def inspect_clients(record: Installation, *, upgrade: bool) -> tuple[ClientPlan, ...]:
    """Plan edits to entries proved by the original or current executable identity."""
    if not renderable_roots():
        raise ValueError
    record.verify(allow_upgrade=upgrade or record.removing)
    folder = config_directory()
    if not present(folder):
        return ()
    selected = _Selection(
        record, Origin(connect_probe.stable_entry(), record.db_identity), upgrade
    )
    receipts = sorted(p for p in folder.iterdir() if _RECEIPT.fullmatch(p.name))
    return tuple(view for p in receipts if (view := selected.inspect(p)) is not None)
