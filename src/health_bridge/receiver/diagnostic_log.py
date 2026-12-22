"""Rate-limited local service logs, emitted only by the diagnostic worker."""

from __future__ import annotations

import json
import logging
import sys
import time
from collections import Counter
from contextlib import suppress
from typing import Final, final

from health_bridge.launchd.service_log import write_service_event

_LOGGER = logging.getLogger("health_bridge.receiver.diagnostics")
_LOGGER.setLevel(logging.INFO)
_PERIOD: Final = 60
_MAX_LINES: Final = 32
_PER_OUTCOME: Final = 5


def _emit(level: int, line: str) -> None:
    with suppress(OSError, ValueError):
        if write_service_event(line):
            return
        if _LOGGER.hasHandlers():
            _LOGGER.log(level, "%s", line)
        else:
            _ = sys.stderr.write(line + "\n")


@final
class DiagnosticLog:
    def __init__(self) -> None:
        self._reset()

    def _reset(self) -> None:
        self._until = time.monotonic() + _PERIOD
        self._counts: Counter[str] = Counter()
        self._classes: Counter[int] = Counter()
        self._lines = 0
        self._suppressed = 0
        self._lost = 0

    def admit(self, outcome: str, status: int = 0) -> bool:
        self._counts[outcome] += 1
        self._classes[status // 100] += 1
        if self._counts[outcome] > _PER_OUTCOME or self._lines >= _MAX_LINES:
            self._suppressed += 1
            return False
        self._lines += 1
        return True

    def event(self, fields: dict[str, int | str | None], *, accepted: bool) -> None:
        _emit(
            logging.INFO if accepted else logging.WARNING,
            json.dumps(fields, separators=(",", ":")),
        )

    def warning(self, reason: str) -> None:
        if self.admit(reason):
            _emit(logging.WARNING, json.dumps({"reason": reason}))

    def summarize(self, lost: int, *, stopped: bool) -> None:
        self._lost += lost
        expired = time.monotonic() >= self._until
        if not stopped and not expired:
            return
        if self._suppressed or self._lost or (expired and self._lines):
            self.event(
                {
                    "reason": "interval_totals",
                    "accepted": self._classes[2],
                    "rejected": self._classes[4],
                    "errors": self._classes[5],
                    "warnings": self._classes[0],
                    "suppressed": self._suppressed,
                    "dropped_events": self._lost,
                },
                accepted=False,
            )
        self._reset()
