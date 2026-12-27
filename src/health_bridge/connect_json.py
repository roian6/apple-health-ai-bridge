"""Strict JSON and JSONC edits by source range, never by serializing a profile."""

import json
import math
import re
from dataclasses import dataclass
from typing import Final, cast

NAME: Final = "health-bridge"
_TRIVIA: Final = re.compile(r"[ \t\n\r]*")
_SPECIAL: Final = re.compile(r'["/,]')
_COMMENT: Final = re.compile(r"//[^\r\n]*|/\*.*?\*/", re.DOTALL)


class ManualProfile(ValueError):  # noqa: N818 - a read-only alternative to editing
    """OpenClaw requires a manual edit outside the supported JSONC subset."""


def _unique(pairs: list[tuple[str, object]]) -> dict[str, object]:
    data = dict(pairs)
    if len(data) != len(pairs):
        raise ValueError
    return data


def _finite(value: str) -> float:
    number = float(value)
    if not math.isfinite(number):
        raise ValueError
    return number


_DECODER: Final = json.JSONDecoder(
    object_pairs_hook=_unique, parse_constant=_finite, parse_float=_finite
)


def _skip(data: str, start: int) -> int:
    match = _TRIVIA.match(data, start)
    if not match:
        raise ValueError
    return match.end()


def _clean(source: str, *, openclaw: bool = False) -> str:
    # Replacing trivia with spaces preserves offsets, including CRLF and Unicode.
    chars = list(source)
    commas: list[int] = []
    cursor = 0
    while token := _SPECIAL.search(source, cursor):
        start = token.start()
        if token[0] == '"':
            cursor = _DECODER.raw_decode(source, start)[1]
        elif token[0] == ",":
            commas.append(start)
            cursor = start + 1
        else:
            comment = _COMMENT.match(source, start)
            if not comment:
                raise ValueError
            # JSON5 also ends // comments at Unicode line separators. A
            # JSONC-only reading could miss a live key after such a separator.
            if (
                openclaw
                and comment[0].startswith("//")
                and re.search(r"[\u2028\u2029]", comment[0])
            ):
                raise ValueError
            cursor = comment.end()
            chars[start:cursor] = " " * (cursor - start)
    stripped = "".join(chars)
    for index in commas:
        after = _skip(stripped, index + 1)
        if stripped[after : after + 1] in ("}", "]"):
            # Never turn an empty object with a stray comma into valid JSON.
            before = index - 1
            while before >= 0 and stripped[before] in " \r\n\t":
                before -= 1
            if before < 0 or stripped[before] in "[{,":
                raise ValueError
            chars[index] = " "
    return "".join(chars)


# Only used to recognize a manual fallback. No normalized JSON5 text or
# value is ever used for editing, ownership checks or descriptor verification.
_RICH: Final = re.compile(
    r"""
        (?P<comment>//[^\r\n\u2028\u2029]*|/\*.*?(?:\*/|\Z))
      | (?P<string>
            "(?:[^"\\]++|\\(?:.|\Z))*+(?:"|\Z)
          | '(?:[^'\\]++|\\(?:.|\Z))*+(?:'|\Z)
        )
      | (?P<space>[\ufeff\u2028\u2029\v\f\u00a0])
      | (?<![$\w])(?P<key>(?:\$|[^\W\d])[$\w]*+)(?=\s*:)
      | (?<![\w.])(?P<number>[+-]?(?:0[xX][a-fA-F0-9]++|
        (?:[0-9]++(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?))(?=[\s,/\]}])
    """,
    re.DOTALL | re.VERBOSE,
)


def _escape(match: re.Match[str]) -> str:
    token = match[0]
    if token.startswith(r"\x"):
        return r"\u00" + token[2:]
    if token in ("\\\r\n", "\\\r", "\\\n", "\\\u2028", "\\\u2029"):
        return ""
    return {r"\'": "'", '"': r"\"", r"\v": r"\u000b", r"\0": r"\u0000"}.get(
        token, token
    )


def _recognize(match: re.Match[str]) -> str:
    token = match[0]
    if match.lastgroup == "comment":
        return token
    if match.lastgroup == "space":
        return "\n"
    if match.lastgroup == "key":
        return json.dumps(token)
    if match.lastgroup == "string":
        if token in {'"', "'"} or token[-1] != token[0]:
            raise ValueError
        text = re.sub(
            r'\\(?:\r\n|x[0-9a-fA-F]{2}|.)|"', _escape, token[1:-1], flags=re.DOTALL
        )
        return '"' + text + '"'
    number = token.lstrip("+-")
    if number.lower().startswith("0x"):
        return "0"
    if number.startswith("."):
        number = "0" + number
    number = re.sub(r"\.(?=[eE]|$)", ".0", number)
    return ("-" if token.startswith("-") else "") + number


def _has_include(value: object) -> bool:
    if isinstance(value, dict):
        items = cast("dict[str, object]", value)
        return "$include" in items or any(_has_include(v) for v in items.values())
    if isinstance(value, list):
        return any(_has_include(v) for v in cast("list[object]", value))
    return False


def _parse(
    source: str, *, jsonc: bool, openclaw: bool
) -> tuple[str, dict[str, object]]:
    try:
        clean = _clean(source, openclaw=openclaw) if jsonc else source
        document = cast("object", _DECODER.decode(clean))
    except ValueError:
        if not openclaw:
            raise
        # Still require a complete object with unique keys. Do not offer
        # manual success for truncated files, stray commas or duplicate keys.
        candidate = _RICH.sub(_recognize, source)
        if source != candidate and isinstance(_DECODER.decode(_clean(candidate)), dict):
            raise ManualProfile from None
        raise
    if not isinstance(document, dict):
        raise ValueError  # noqa: TRY004 - malformed profile
    entries = cast("dict[str,object]", document)
    if openclaw and _has_include(entries):
        raise ManualProfile
    return clean, entries


@dataclass(frozen=True, slots=True)
class Member:
    start: int
    value: int
    end: int
    previous: int | None


def _find(text: str, opening: int, key: str) -> Member | None:
    cursor = _skip(text, opening + 1)
    previous = None
    while text[cursor] != "}":
        name, end = cast("tuple[object,int]", _DECODER.raw_decode(text, cursor))
        value = _skip(text, _skip(text, end) + 1)
        end = _DECODER.raw_decode(text, value)[1]
        if name == key:
            return Member(cursor, value, end, previous)
        cursor = _skip(text, end)
        if text[cursor] == ",":
            previous = cursor
            cursor = _skip(text, cursor + 1)
    return None


def _delimiter(source: str, start: int) -> int:
    cursor = _skip(source, start)
    while comment := _COMMENT.match(source, cursor):
        cursor = _skip(source, comment.end())
    return cursor


class Profile:
    def __init__(
        self,
        data: bytes,
        group: str | tuple[str, ...],
        *,
        jsonc: bool,
        openclaw: bool = False,
    ) -> None:
        self.source: str = data.decode("utf-8")
        clean, entries = _parse(self.source, jsonc=jsonc, openclaw=openclaw)
        self.clean: str = clean
        self.group: str | tuple[str, ...] = group
        self.keys: tuple[str, ...] = (group,) if isinstance(group, str) else group
        if not self.keys:
            raise ValueError
        self.root: int = _skip(self.clean, 0)
        self.opening: int = self.root
        self.parents: list[Member] = []
        for key in self.keys:
            parent = _find(self.clean, self.opening, key)
            if parent is None:
                break
            nested = entries[key]
            if not isinstance(nested, dict):
                raise ValueError  # noqa: TRY004 - malformed profile
            entries = cast("dict[str,object]", nested)
            self.opening = parent.value
            self.parents.append(parent)
        self.created: int = len(self.keys) - len(self.parents)
        self.container: Member | None = None if self.created else self.parents[-1]
        self.entry: Member | None = (
            _find(self.clean, self.opening, NAME) if self.container else None
        )
        self.descriptor: object = entries.get(NAME) if self.entry else None

    def original(self) -> str:
        if self.entry is None:
            raise ValueError
        return self.source[self.entry.start : self.entry.end]

    def insert(self, descriptor: dict[str, object]) -> bytes:
        if self.entry:
            raise ValueError
        entry: dict[str, object] = {NAME: descriptor}
        for key in reversed(self.keys[len(self.parents) :]):
            entry = {key: entry}
        addition = json.dumps(entry, ensure_ascii=False, allow_nan=False)[1:-1]
        at = self.opening + 1
        if self.clean[_skip(self.clean, at)] != "}":
            addition += ","
        return (self.source[:at] + addition + self.source[at:]).encode()

    def remove(self, *, created_group: int) -> bytes:
        member = self.entry
        if member is None or not 0 <= created_group <= len(self.parents):
            raise ValueError
        # Collapse only wrappers created by this receipt and still byte-exact.
        # Later comments, sibling keys or formatting belong to the user.
        original = self.original()
        for depth in range(1, created_group + 1):
            parent = self.parents[-depth]
            original = (
                json.dumps(self.keys[-depth], ensure_ascii=False)
                + ": {"
                + original
                + "}"
            )
            if self.source[parent.start : parent.end] != original:
                break
            member = parent
        left = self.source[: member.start]
        right = self.source[member.end :]
        after = _delimiter(self.source, member.end)
        if self.source[after] == ",":
            right = self.source[member.end : after] + self.source[after + 1 :]
        elif member.previous is not None:
            left = (
                self.source[: member.previous]
                + self.source[member.previous + 1 : member.start]
            )
        return (left + right).encode()
