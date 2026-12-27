"""Public flags and private interactive picker for independent MCP setup."""

import json
from dataclasses import asdict
from typing import Annotated

import typer
from pydantic import ValidationError

from health_bridge.cli_connections import Result, connection
from health_bridge.cli_ui_launcher import launch
from health_bridge.cli_ui_protocol import ClientApply, ClientInput
from health_bridge.connect_adapters import ADAPTERS, SelectionError, validate_path


def _emit(view: Result, client: str, *, as_json: bool) -> None:
    if as_json:
        data = asdict(view)
        del data["snapshot"]
        typer.echo(json.dumps({"schema_version": 1, "client": client, **data}))
    else:
        typer.echo(view.message, err=bool(view.code))
        if view.state == "preview":
            _describe(view)
            typer.echo("Preview only. Repeat with --apply to confirm.")
        elif view.state == "manual":
            for line in filter(None, (view.path, view.entry, view.notice)):
                typer.echo(line)
        elif view.path:
            typer.echo(f"{view.path} on {view.host}")
        if view.backup:
            typer.echo(f"Private backup kept at {view.backup}")
        if view.readable:
            typer.echo(
                "Local MCP readable." + (" The store is empty." if view.empty else "")
            )
        if view.next_step:
            typer.echo(view.next_step)
    raise typer.Exit(view.code)


def _describe(view: Result, *, err: bool = False) -> None:
    typer.echo(f"Profile on {view.host} — {view.path}", err=err)
    typer.echo(view.entry, err=err)
    typer.echo(view.notice, err=err)


def profiles(  # noqa: PLR0913 - shared Typer command surface
    ctx: typer.Context,
    name: Annotated[
        str | None, typer.Argument(help="Client ID. Omit all options for the picker.")
    ] = None,
    client: Annotated[
        str | None, typer.Option("--client", help=", ".join(ADAPTERS))
    ] = None,
    scope: Annotated[
        str | None, typer.Option("--scope", help="user or project")
    ] = None,
    config: Annotated[
        str | None, typer.Option("--config", help="Exact absolute user profile path.")
    ] = None,
    workspace: Annotated[
        str | None, typer.Option("--workspace", help="Absolute project directory.")
    ] = None,
    db: Annotated[
        str | None,
        typer.Option(
            "--db", help="Absolute path of an existing local receiver database."
        ),
    ] = None,
    host: Annotated[
        str | None,
        typer.Option(
            "--host",
            help="Confirm local or this computer's hostname. Required over SSH.",
        ),
    ] = None,
    apply: Annotated[
        bool,
        typer.Option(
            "--apply",
            help="Confirm a local profile change. The AI provider may process answers.",
        ),
    ] = False,
    as_json: Annotated[
        bool, typer.Option("--json", help="Emit a versioned result.")
    ] = False,
) -> None:
    action = ctx.info_name or "connect"
    options = (name, client, scope, config, workspace, db, host)
    if not (apply or as_json) and all(value is None for value in options):
        status = launch(clients=action)
        if status is not None:
            raise typer.Exit(status)
    key = client or name or ""
    if (client is not None and name is not None) or "" in options:
        _emit(
            Result("invalid", "Supply one client and nonempty options."),
            key,
            as_json=as_json,
        )
    try:
        if db is not None:
            _ = validate_path(db)
        if config is not None:
            _ = validate_path(config, client=key)
        if workspace is not None:
            _ = validate_path(workspace, workspace=True)
        request = ClientInput.model_validate(
            {
                "client": key,
                "scope": scope or "",
                "workspace": workspace or "",
                "db": db or "",
                "config": config or "",
                "host": host or "",
                "disconnect": action == "disconnect",
            }
        )
    except (SelectionError, ValidationError) as exc:
        hint = (
            str(exc)
            if isinstance(exc, SelectionError)
            else "Choose --scope user or project and check the path lengths."
        )
        _emit(Result("invalid", hint), key, as_json=as_json)
        return
    view = connection(request)
    if apply and view.state == "preview":
        _describe(view, err=True)
        view = connection(
            ClientApply.model_validate(
                {**request.model_dump(), "snapshot": view.snapshot, "confirmed": True}
            )
        )
    _emit(view, key, as_json=as_json)
