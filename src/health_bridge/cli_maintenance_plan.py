"""Shared public maintenance result and private scoped effect."""

import sqlite3
from dataclasses import asdict, dataclass
from typing import TYPE_CHECKING, Literal

from health_bridge.cli_installation import Installation

if TYPE_CHECKING:
    from collections.abc import Callable

    from health_bridge.cli_setup_lock import SetupTransaction

Action = Literal["uninstall", "update", "restore"]
ERRORS = (OSError, ValueError, RuntimeError, sqlite3.Error)


@dataclass(frozen=True, slots=True)
class Result:
    action: Action
    state: str
    message: str
    changes: tuple[str, ...] = ()
    kept: tuple[str, ...] = ()
    outcomes: tuple[str, ...] = ()
    hint: str = ""
    snapshot: str = ""

    @property
    def code(self) -> int:
        if self.state == "invalid":
            return 2
        return int(
            self.state
            not in {
                "preview",
                "removed",
                "restored",
                "nothing_to_remove",
                "updated",
                "up_to_date",
            }
        )

    def public(self) -> dict[str, object]:
        data = asdict(self)
        del data["snapshot"]
        return {"schema_version": 1, **data}


@dataclass(frozen=True, slots=True)
class Prepared:
    record: Installation
    view: Result
    apply: "Callable[[SetupTransaction],Result]"
