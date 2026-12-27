# pyright: reportUnknownMemberType=false, reportUnknownArgumentType=false
"""Safe YAML profile edits by source range, preserving unrelated bytes."""

import json
from dataclasses import dataclass
from typing import TYPE_CHECKING, Final, cast

from ruamel.yaml import YAML
from ruamel.yaml.error import YAMLError
from ruamel.yaml.nodes import MappingNode
from ruamel.yaml.tokens import AliasToken, AnchorToken, KeyToken, ScalarToken, TagToken

if TYPE_CHECKING:
    from collections.abc import Iterator

    from ruamel.yaml.constructor import SafeConstructor
    from ruamel.yaml.nodes import Node

_NAME: Final = "health-bridge"


@dataclass(frozen=True, slots=True)
class _Member:
    start: int
    value: "Node"


def _find(mapping: MappingNode, name: str) -> _Member | None:
    for key, value in cast("list[tuple[Node, Node]]", mapping.value):
        if key.value == name:
            return _Member(int(key.start_mark.index), value)
    return None


def _end(node: "Node") -> int:
    # A block mapping's end mark includes following comments and blank lines.
    if isinstance(node, MappingNode) and not node.flow_style:
        children = cast("list[tuple[Node, Node]]", node.value)
        return _end(children[-1][1])
    return int(node.end_mark.index)


def _mapping(source: str) -> tuple[MappingNode | None, dict[str, object]]:
    # Scan before construction. Even an unused alias target could make an
    # edit visible elsewhere, and merge processing can hide duplicates.
    yaml = YAML(typ="safe", pure=True)
    yaml.max_depth = 64
    key = False
    for token in cast("Iterator[object]", yaml.scan(source)):
        if isinstance(token, (AliasToken, AnchorToken, TagToken)) or (
            key and isinstance(token, ScalarToken) and token.value == "<<"
        ):
            raise ValueError
        key = isinstance(token, KeyToken)
    root = cast("object", yaml.compose(source))
    if root is None:
        return None, {}
    if not isinstance(root, MappingNode):
        raise ValueError  # noqa: TRY004 - malformed profile
    constructor = cast("SafeConstructor", yaml.constructor)
    return root, cast("dict[str, object]", constructor.construct_document(root))


def _parse(source: str) -> tuple[MappingNode | None, dict[str, object]]:
    try:
        return _mapping(source)
    except (
        YAMLError,
        ValueError,
        TypeError,
        AssertionError,
        LookupError,
        ArithmeticError,
        RecursionError,
    ):
        # Parser diagnostics can include unredacted profile contents.
        raise ValueError from None


class Profile:
    def __init__(self, data: bytes, group: str) -> None:
        self._source: str = data.decode("utf-8")
        self._name: str = group
        root, settings = _parse(self._source)
        container = _find(root, group) if root else None
        self._root: MappingNode | None = root
        self._group: _Member | None = container
        self._entry: _Member | None = None
        self._descriptor: object = None
        if container:
            if not isinstance(container.value, MappingNode):
                raise ValueError
            self._entry = _find(container.value, _NAME)
            self._descriptor = cast("dict[str, object]", settings[group]).get(_NAME)

    @property
    def created(self) -> int:
        return int(self._group is None)

    @property
    def entry(self) -> bool:
        return self._entry is not None

    @property
    def descriptor(self) -> object:
        return self._descriptor

    def original(self) -> str:
        if not self._entry:
            raise ValueError
        return self._source[self._entry.start : _end(self._entry.value)]

    def insert(self, descriptor: dict[str, object]) -> bytes:
        if self.entry:
            raise ValueError
        mapping = self._group.value if self._group else self._root
        if mapping and not isinstance(mapping, MappingNode):
            raise ValueError
        if mapping and mapping.flow_style:
            at = int(mapping.start_mark.index) + 1
            addition = _NAME + ": " + json.dumps(descriptor, ensure_ascii=False)
            if not self._group:
                addition = self._name + ": {" + addition + "}"
            if mapping.value:
                addition += ", "
        else:
            at = (
                int(mapping.start_mark.index)
                if mapping
                else int(self._source.startswith("\ufeff"))
            )
            indent = " " * (int(mapping.start_mark.column) if mapping else 0)
            newline = "\r\n" if "\r\n" in self._source else "\n"
            lines = [] if self._group else [self._name + ":"]
            prefix = "" if self._group else "  "
            lines.append(prefix + _NAME + ":")
            lines.extend(
                prefix + "  " + key + ": " + json.dumps(value, ensure_ascii=False)
                for key, value in descriptor.items()
            )
            addition = (newline + indent).join([*lines, ""])
        return (self._source[:at] + addition + self._source[at:]).encode()

    def _unchanged_group(self, root: MappingNode, container: _Member) -> bool:
        # Only remove an untouched wrapper. A user may have added
        # comments to the group without changing the owned entry.
        original = self.original()
        if root.flow_style:
            expected = self._name + ": {" + original + "}"
        else:
            newline = "\r\n" if "\r\n" in self._source else "\n"
            indent = " " * (int(root.start_mark.column) + 2)
            expected = self._name + ":" + newline + indent + original
        return self._source[container.start : _end(container.value)] == expected

    def remove(self, *, created_group: int) -> bytes:
        if not self._entry or not self._group or not self._root:
            raise ValueError
        mapping = self._group.value
        if not isinstance(mapping, MappingNode):
            raise ValueError  # noqa: TRY004 - malformed profile
        member = self._entry
        end = _end(member.value)
        if (
            created_group
            and len(mapping.value) == 1
            and self._unchanged_group(self._root, self._group)
        ):
            member = self._group
            end = _end(mapping)
            mapping = self._root
        elif not mapping.flow_style and len(mapping.value) == 1:
            return (self._source[: member.start] + "{}" + self._source[end:]).encode()
        return self._without_member(mapping, member.start, end)

    def _without_flow_member(self, start: int, end: int) -> bytes:
        # Comments can contain commas. Keep the complete gap between
        # the owned value and its separator, including line breaks.
        comma = end
        while comma < len(self._source):
            if self._source[comma].isspace():
                comma += 1
            elif self._source[comma] == "#":
                while comma < len(self._source) and self._source[comma] not in "\r\n":
                    comma += 1
            else:
                break
        if self._source.startswith(",", comma):
            tail = comma + 1
            if self._source.startswith(" ", tail):
                tail += 1
            return (
                self._source[:start] + self._source[end:comma] + self._source[tail:]
            ).encode()
        return (self._source[:start] + self._source[end:]).encode()

    def _without_member(self, mapping: MappingNode, start: int, end: int) -> bytes:
        if mapping.flow_style:
            return self._without_flow_member(start, end)
        column = int(mapping.start_mark.column)
        start -= column
        if self._source[start : start + column].strip(" "):
            raise ValueError
        if self._source.startswith("\r\n", end):
            end += 2
        elif self._source.startswith("\n", end):
            end += 1
        elif end != len(self._source):
            raise ValueError
        return (self._source[:start] + self._source[end:]).encode()
