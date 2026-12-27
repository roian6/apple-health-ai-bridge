"""Source-preserving edits to shared Codex and ChatGPT Desktop profiles."""

import re
import tomllib
from os.path import commonprefix
from typing import Final, cast

import tomlkit
from tomlkit.exceptions import TOMLKitError
from tomlkit.items import InlineTable

NAME: Final = "health-bridge"
_SEPARATOR: Final = 2
_INLINE_SEPARATOR: Final = re.compile(r"[ \t]*, ?")


def _inline_start(source: str, group: str) -> int | None:
    """Locate the real table even if its text also occurs in a comment or string."""
    document = tomlkit.parse(source)
    if group not in document:
        return None
    table = document.item(group)
    if not isinstance(table, InlineTable):
        return None
    # Use a stand-in only for locating the value. Never serialize the rest
    # of the profile back to disk, even when tomlkit would normalize it.
    document[group] = False
    rendered = document.as_string()
    left = commonprefix((source, rendered))
    right = source[len(left) + len(table.as_string()) :]
    if not source.startswith("{", len(left)) or left + "false" + right != rendered:
        raise ValueError
    return len(left) + 1


class Profile:
    def __init__(self, data: bytes, group: str) -> None:
        self._group: str = group
        try:
            self._source: str = data.decode("utf-8")
            document: dict[str, object] = tomllib.loads(self._source)
            self._inline: int | None = _inline_start(self._source, group)
        except (
            ValueError,
            TOMLKitError,
            LookupError,
            TypeError,
            RecursionError,
            OverflowError,
        ) as exc:
            raise ValueError from exc
        servers = document.get(group, {})
        if not isinstance(servers, dict):
            raise ValueError  # noqa: TRY004 - malformed profile
        self._servers: dict[str, object] = cast("dict[str, object]", servers)
        self._new_group: bool = group not in document
        self._newline: str = "\r\n" if "\r\n" in self._source else "\n"

    @property
    def entry(self) -> bool:
        return NAME in self._servers

    @property
    def descriptor(self) -> object:
        return self._servers.get(NAME)

    @property
    def created(self) -> int:
        # The receipt must record an inserted boundary newline so removing
        # a final table can restore a file that lacked a terminal newline.
        if self._inline is None and self._source and not self._source.endswith("\n"):
            return _SEPARATOR
        return int(self._new_group)

    def _render(self, descriptor: dict[str, object]) -> str:
        if self._inline is not None:
            table = tomlkit.inline_table()
            for key, value in descriptor.items():
                table[key] = value
            return f"{NAME} = {table.as_string()}"
        block = tomlkit.dumps({self._group: {NAME: descriptor}})
        return block.replace("\n", self._newline)

    def insert(self, descriptor: dict[str, object]) -> bytes:
        if self.entry:
            raise ValueError
        block = self._render(descriptor)
        at = self._inline
        if at is None:
            separator = self._newline if self.created == _SEPARATOR else ""
            return (self._source + separator + block).encode()
        comma = ", " if self._servers else ""
        return (self._source[:at] + block + comma + self._source[at:]).encode()

    def _owned_range(self) -> tuple[int, int]:
        if not isinstance(self.descriptor, dict):
            raise ValueError  # noqa: TRY004 - missing or foreign table
        block = self._render(cast("dict[str, object]", self.descriptor))
        if self._inline is not None:
            # Locate the value via its parsed key, even if the same text
            # appears in a string, nested table or comment.
            document = tomlkit.parse(self._source)
            table = cast("InlineTable", document.item(self._group))
            table[NAME] = False
            rendered = document.as_string()
            key = NAME + " = "
            start = len(commonprefix((self._source, rendered))) - len(key)
            end = start + len(block)
            if (
                start < self._inline
                or self._source[start:end] != block
                or self._source[:start] + key + "false" + self._source[end:] != rendered
            ):
                raise ValueError
            return start, end
        before, found, after = self._source.partition(block)
        if not found or block in after or (before and not before.endswith("\n")):
            raise ValueError
        # A copy inside a multiline string must not establish ownership.
        if Profile((before + after).encode(), self._group).entry:
            raise ValueError
        return len(before), len(before) + len(block)

    def original(self) -> str:
        start, end = self._owned_range()
        return self._source[start:end]

    def remove(self, *, created_group: int) -> bytes:
        start, end = self._owned_range()
        if self._inline is not None:
            # A sibling added later need not use the spacing we insert.
            if separator := _INLINE_SEPARATOR.match(self._source, end):
                end = separator.end()
            elif len(self._servers) > 1:
                comma = self._source.rfind(",", self._inline, start)
                if comma < 0 or self._source[comma + 1 : start].strip(" \t"):
                    raise ValueError
                start = comma
        elif created_group == _SEPARATOR and end == len(self._source):
            if not self._source[:start].endswith(self._newline):
                raise ValueError
            start -= len(self._newline)
        return (self._source[:start] + self._source[end:]).encode()
