"""Read-only phone list and scoped, confirmed revocation."""

import json
import re
import sqlite3
import sys
from dataclasses import asdict, dataclass
from datetime import UTC, datetime
from pathlib import Path
from typing import Annotated, Final

import typer
from pydantic import TypeAdapter

from health_bridge.cli_installation import Snapshot, State, inspect_installation
from health_bridge.cli_invocation import installed_command
from health_bridge.cli_setup_lock import setup_transaction
from health_bridge.cli_tailscale import fingerprint
from health_bridge.cli_ui_protocol import DeviceList, RemoveDevice
from health_bridge.receiver.invitations import DEVICE_REF_LENGTH, revoke_device_access
from health_bridge.storage._query_database import (
    DatabaseReadError,
    connect_query_database,
)
from health_bridge.storage.database import connect_database

devices_app = typer.Typer(
    invoke_without_command=True,
    add_completion=False,
    help="List paired phones, add one or remove access.",
)
_KEEP: Final = "Local health records and Apple Health data are preserved."
_MAX_LABEL: Final = 64
_ID: Final = re.compile("[a-f0-9]{12}")
_Row = tuple[int, str, str, str | None, str | None]
_ROWS = TypeAdapter(list[_Row])


@dataclass(frozen=True, slots=True)
class Device:
    id: str
    label: str
    active: bool


@dataclass(frozen=True, slots=True)
class Devices:
    state: str
    devices: tuple[Device, ...] = ()
    snapshot: str = ""


def _rows(cx: sqlite3.Connection, source: Snapshot) -> Devices:
    # Bind consent to every live mapping. Cancellation can revoke only a
    # token, leaving the device row in place for idempotent removal.
    data = _ROWS.validate_python(
        cx.execute(
            """select d.receiver_device_id,
               substr(d.installation_id_hash,1,?), d.device_label, d.revoked_at,
               group_concat(t.receiver_token_id)
            from receiver_devices d
            left join receiver_token_devices m using(receiver_device_id)
            left join receiver_tokens t on t.receiver_token_id=m.receiver_token_id
                and t.revoked_at is null
            group by d.receiver_device_id order by d.receiver_device_id""",
            (DEVICE_REF_LENGTH,),
        ).fetchall()
    )
    if len({row[1] for row in data}) != len(data) or any(
        not _ID.fullmatch(row[1]) for row in data
    ):
        raise ValueError
    rows = tuple(
        Device(
            ref,
            label if label.isprintable() and len(label) <= _MAX_LABEL else "iPhone",
            revoked is None and live_tokens is not None,
        )
        for _, ref, label, revoked, live_tokens in data
    )
    saved = source.installation
    return Devices(
        "owned" if saved else "external",
        rows,
        fingerprint(saved.installation_id, data) if saved else "",
    )


def _remove(source: Snapshot, inputs: RemoveDevice) -> Devices:
    if not source.installation or not inputs.confirmed:
        return Devices("declined")
    with setup_transaction(source.db) as tx:
        if tx.saved != source.installation:
            raise ValueError
        with connect_database(source.db, nonblocking=True) as cx:
            _ = cx.execute("begin immediate")
            source.installation.verify()
            current = _rows(cx, source)
            if current.snapshot != inputs.snapshot:
                return Devices("changed")
            selected = [d for d in current.devices if d.id == inputs.device_id]
            if not selected:
                return Devices("missing")
            if not selected[0].active:
                return Devices("removed")
            row = TypeAdapter(tuple[int]).validate_python(
                cx.execute(
                    """select receiver_device_id from receiver_devices
                     where substr(installation_id_hash,1,?)=?""",
                    (DEVICE_REF_LENGTH, inputs.device_id),
                ).fetchone()
            )
            _ = revoke_device_access(
                cx, row[0], datetime.now(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")
            )
    return Devices("removed")


def manage_devices(inputs: DeviceList | RemoveDevice) -> Devices:
    try:
        db = inputs.db if isinstance(inputs, DeviceList) else None
        source = inspect_installation(db)
        if source.state == State.FRESH:
            return Devices("fresh" if db is None else "unavailable")
        record = source.installation
        if (
            source.state == State.INTERRUPTED
            and isinstance(inputs, DeviceList)
            and record
            and not record.removing
            and record.transport == "direct"
            and record.receiving
        ):
            return Devices("verification_pending")
        if source.state not in (State.SAVED, State.UNOWNED):
            return Devices("unavailable")
        if isinstance(inputs, RemoveDevice):
            return _remove(source, inputs)
        with connect_query_database(source.db, existing_only=True) as cx:
            if source.installation:
                source.installation.verify()
            return _rows(cx, source)
    except (OSError, ValueError, RuntimeError, DatabaseReadError, sqlite3.Error):
        return Devices("unavailable")


def _suggest_setup() -> None:
    typer.echo("Run setup to pair your iPhone.")
    try:
        command = installed_command("setup")
    except (OSError, ValueError):
        return
    typer.echo(command)


def _list(db: Path | None, *, as_json: bool) -> None:
    if not as_json:
        from health_bridge.cli_ui_launcher import launch  # noqa: PLC0415

        status = launch(devices="devices", db=db)
        if status is not None:
            raise typer.Exit(status)
    view = manage_devices(DeviceList(db=db))
    rows = [d for d in view.devices if d.active]
    if as_json:
        typer.echo(
            json.dumps(
                {
                    "schema_version": 1,
                    "state": view.state,
                    "devices": [asdict(d) for d in rows],
                }
            )
        )
    elif view.state == "verification_pending":
        typer.echo(
            "Setup paused. Run health-bridge setup to finish route verification.",
            err=True,
        )
    elif view.state == "unavailable":
        typer.echo("Cannot read the receiver. Run health-bridge doctor.", err=True)
    elif not rows:
        typer.echo("No phones paired yet.")
        if db is None or view.state != "external":
            _suggest_setup()
    else:
        for d in rows:
            typer.echo(f"{d.label.strip() or 'iPhone'}  ({d.id})")
    if view.state in {"unavailable", "verification_pending"}:
        raise typer.Exit(1)


JsonFlag = Annotated[bool, typer.Option("--json", help="List paired devices as JSON.")]
Database = Annotated[
    Path | None,
    typer.Option("--db", metavar="PATH", help="Existing receiver database."),
]


@devices_app.callback()
def devices(ctx: typer.Context, db: Database = None, as_json: JsonFlag = False) -> None:
    if ctx.invoked_subcommand is None:
        _list(db, as_json=as_json)
    elif db is not None:
        message = "Use devices --db PATH or devices list --db PATH."
        raise typer.BadParameter(message)
    elif as_json:
        message = "Use devices list --json."
        raise typer.BadParameter(message)


@devices_app.command("list")
def list_devices(db: Database = None, as_json: JsonFlag = False) -> None:
    """List paired phones and their IDs without changing the receiver."""
    _list(db, as_json=as_json)


@devices_app.command()
def add() -> None:
    """Pair another phone using this computer's saved receiver."""
    from health_bridge.cli_ui_launcher import launch  # noqa: PLC0415

    raise typer.Exit(launch(devices="add") or 0)


@devices_app.command()
def remove(
    device_id: str,
    yes: Annotated[
        bool,
        typer.Option(
            "--yes", help="Confirm revocation for this exact ID. Records are preserved."
        ),
    ] = False,
) -> None:
    """Revoke one phone's access. Local records and Apple Health data stay intact."""
    from health_bridge.cli_ui_launcher import launch  # noqa: PLC0415

    if not _ID.fullmatch(device_id):
        message = "Use the exact ID from health-bridge devices."
        raise typer.BadParameter(message)
    if not yes:
        status = launch(devices="remove", device_id=device_id)
        if status is not None:
            raise typer.Exit(status)
    view = manage_devices(DeviceList())
    if view.state != "owned" or not any(d.id == device_id for d in view.devices):
        typer.echo("Cannot verify that ID on a managed receiver.", err=True)
        raise typer.Exit(1)
    label = next(d.label.strip() for d in view.devices if d.id == device_id) or "iPhone"
    typer.echo(_KEEP)
    if not yes and (
        not sys.stdin
        or not sys.stdin.isatty()
        or not typer.confirm(f"Remove access for {label} ({device_id})?", default=False)
    ):
        typer.echo("No changes made.")
        raise typer.Exit(1)
    result = manage_devices(
        RemoveDevice(device_id=device_id, snapshot=view.snapshot, confirmed=True)
    )
    if result.state != "removed":
        typer.echo("Check the device list and retry.", err=True)
        raise typer.Exit(1)
    typer.echo(f"Access removed for {label} ({device_id}).")
