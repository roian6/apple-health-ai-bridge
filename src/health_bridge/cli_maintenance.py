"""Read-only maintenance plans and consent bound to an exact local snapshot."""

import json
import sys
from pathlib import Path
from typing import Annotated

import typer

from health_bridge.cli_events import write_event
from health_bridge.cli_installation import State, inspect_installation
from health_bridge.cli_maintenance_plan import ERRORS, Action, Prepared, Result
from health_bridge.cli_setup_lock import checkpoint_phase, setup_transaction
from health_bridge.cli_ui_protocol import renderable_roots

Apply = Annotated[
    bool, typer.Option("--apply", help="Apply the verified local changes.")
]
Json = Annotated[bool, typer.Option("--json", help="Print one schema-v1 result.")]


def _inspect(action: Action) -> Prepared | Result:
    from health_bridge import cli_removal, cli_upgrade  # noqa: PLC0415

    if not renderable_roots():
        return Result(
            action, "invalid", "Check HOME and XDG_CONFIG_HOME before continuing."
        )
    source = inspect_installation(allow_upgrade=action == "update")
    if action == "update":
        return cli_upgrade.plan(source)
    if action == "uninstall" and source.state == State.AMBIGUOUS:
        # Keep discovery strict for every other action. A replacement can
        # finish a recorded removal, never initiate one for another install.
        retry = inspect_installation(allow_upgrade=True)
        if retry.installation and retry.installation.removing:
            source = retry
    return cli_removal.plan(source, restore=action == "restore")


def maintain(
    action: Action, *, apply: bool = False, snapshot: str | None = None
) -> Result:
    """Re-plan under the installation lock. A dry run never takes a write lock."""
    try:
        plan = _inspect(action)
        if isinstance(plan, Result):
            return plan
        if not apply:
            return plan.view
        if snapshot is not None and snapshot != plan.view.snapshot:
            return Result(
                action, "invalid", "The plan changed. Review a fresh preview."
            )
        with setup_transaction(
            Path(plan.record.db_identity.path),
            allow_upgrade=action == "update"
            or (action == "uninstall" and plan.record.removing),
            maintenance=True,
        ) as tx:
            current = _inspect(action)
            if (
                tx.saved != plan.record
                or not isinstance(current, Prepared)
                or current.view != plan.view
                or current.record != plan.record
            ):
                return Result(
                    action, "invalid", "The plan changed. Review a fresh preview."
                )
            with checkpoint_phase():
                return current.apply(tx)
    except ERRORS:
        return Result(
            action,
            "unavailable",
            "Cannot verify this setup. Run health-bridge doctor.",
        )


def _lines(view: Result) -> str:
    rows = [view.message]
    for title, values in (
        ("Planned changes", view.changes),
        ("Kept", view.kept),
        ("Results", view.outcomes),
    ):
        if values:
            rows.extend([title, *("  " + item for item in values)])
    if view.hint:
        rows.append(view.hint)
    if view.state == "preview":
        rows.append(f"Run health-bridge {view.action} --apply to confirm.")
    return "\n".join(rows)


def run_maintenance(
    ctx: typer.Context, apply: Apply = False, as_json: Json = False
) -> None:
    from health_bridge.cli_ui_launcher import launch  # noqa: PLC0415

    action = ctx.info_name
    if action not in ("uninstall", "update"):
        raise typer.Exit(2)
    if not apply and not as_json:
        code = launch(maintenance=action)
        if code is not None:
            raise typer.Exit(code)
    try:
        if sys.stdout is None or sys.stdout.closed:
            raise typer.Exit(1)
        view = maintain(action, apply=apply)
        text = json.dumps(view.public()) if as_json else _lines(view)
        if not write_event(text + "\n"):
            raise typer.Exit(1)
    except (OSError, ValueError):
        raise typer.Exit(1) from None
    raise typer.Exit(view.code)
