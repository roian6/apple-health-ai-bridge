"""Bounded, redacted event summaries from local receiver counters."""

import io
import os
import re
import sys
import time
from collections.abc import Iterator
from typing import Final

from health_bridge.cli_installation import Installation, inspect_installation
from health_bridge.receiver.doctor import read_report

MAX_EVENTS: Final = 200
_MAX_POLLS: Final = 150
_GAP: Final = "… Gap in receiver events. Some activity is unavailable."


def _events(record: Installation) -> list[str]:
    snapshot = inspect_installation()
    if snapshot.installation != record:
        raise ValueError
    report = read_report(snapshot.db, existing_only=True)
    if report.database != "ready" or inspect_installation() != snapshot:
        raise ValueError
    rows = sorted(report.http_24h, key=lambda row: row.last_at)
    lines = [
        (
            f"{row.last_at}  {row.route.value}  HTTP {row.status.value}"
            f"  {row.reason.value}  x{row.count}"
        )
        for row in rows
        if re.fullmatch(r"[0-9T:Z-]{20}", row.last_at)
    ]
    if report.dropped_events:
        lines.append(f"{_GAP} Dropped: {report.dropped_events}.")
    return lines


def events(limit: int, *, follow: bool) -> Iterator[str]:
    if not 1 <= limit <= MAX_EVENTS:
        raise ValueError
    record = inspect_installation().installation
    if not record or record.transport != "direct":
        raise ValueError
    previous: set[str] = set()
    for index in range(_MAX_POLLS if follow else 1):
        if index:
            time.sleep(2)
        current = _events(record)
        new = [line for line in current if line not in previous]
        if not index and not current:
            yield "No recent receiver events."
        if len(new) > limit:
            yield _GAP
        yield from new[-limit:]
        previous = set(current)


def write_event(text: str) -> bool:
    """Avoid buffering pipe failures until interpreter shutdown."""
    stream = sys.stdout
    if stream is None or stream.closed:
        return False
    try:
        try:
            fd = stream.fileno()
        except io.UnsupportedOperation:
            return stream.write(text) == len(text)
        data = text.encode()
        return os.write(fd, data) == len(data)
    except (OSError, ValueError):
        return False
