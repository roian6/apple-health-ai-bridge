#!/usr/bin/env python3
from __future__ import annotations

import re
from dataclasses import dataclass, field
from html.parser import HTMLParser
from typing import Final, cast

from markdown_it import MarkdownIt
from typing_extensions import override

MARKDOWN: Final = MarkdownIt("commonmark").enable(["table", "strikethrough"])
BLOCK_ELEMENTS: Final = frozenset(
    {
        "address",
        "article",
        "aside",
        "blockquote",
        "caption",
        "dd",
        "details",
        "div",
        "dl",
        "dt",
        "figcaption",
        "figure",
        "footer",
        "h1",
        "h2",
        "h3",
        "h4",
        "h5",
        "h6",
        "header",
        "hr",
        "li",
        "main",
        "nav",
        "ol",
        "p",
        "pre",
        "section",
        "summary",
        "table",
        "td",
        "th",
        "tr",
        "ul",
    }
)
TASK_MARKER: Final = re.compile(r"^\[[ xX]\]\s+")
RELEASE_LABEL: Final = (
    r"(?:release\W+(?:draft|proposal|proposed)|(?:draft|proposal|proposed)\W+release)"
)
COMPLETE_LABEL: Final = re.compile(rf"{RELEASE_LABEL}[^\w]*", re.IGNORECASE)
PROVISIONAL: Final = re.compile(
    (
        r"\b(?:coordinated|receiver\W+only)\W+release\W+(?:draft|proposal|proposed)\b"
        r"|(?:^|[:|])[^\w\n]*(?:draft|proposal|proposed)\W+"
        r"(?:coordinated|receiver\W+only)\W+release\b"
        rf"|(?:^|[:|]|(?<=\d)[.)])[^\w\n]*{RELEASE_LABEL}"
        r"(?=(?:[ \t]+v?[0-9]+(?:\.[0-9]+)*)?"
        r"(?:[ \t]*[:|\u2013\u2014]|[ \t]+-[ \t]+|[^\w\n]*(?:\n?\Z|\n[ \t]*\n)))"
        r"|\b(?:draft|proposed)[ \t]+coordinated[ \t]+release\b"
        r"|\bdraft\W+proposes\b|\(\W*proposed\W*\)"
        r"|^[^\w\n]*(?:(?:release[^\w\n]+)?(?:draft|proposal|proposed)"
        r"|(?:draft|proposal|proposed)[^\w\n]+release)[^\w\n]*$"
    ),
    re.IGNORECASE | re.MULTILINE,
)


@dataclass(eq=False)
class _Line:
    parts: list[str] = field(default_factory=list)
    hard_break_count: int = 0
    top_level_emphasis: bool = False
    complete_emphasized_label: bool = False
    bare_emphasized_label: str | None = None


@dataclass
class _Span:
    top_level: bool
    starts_block: bool
    parts_by_line: dict[_Line, list[str]] = field(default_factory=dict)

    def finish(self) -> None:
        visible = {
            line: text
            for line, parts in self.parts_by_line.items()
            if (text := "".join(parts).strip())
        }
        self.parts_by_line.clear()
        if visible:
            first = next(iter(visible))
            if self.top_level and len(visible) == 1:
                first.top_level_emphasis = True
                if re.fullmatch(RELEASE_LABEL, visible[first], re.IGNORECASE):
                    first.bare_emphasized_label = visible[first]
            if self.starts_block and COMPLETE_LABEL.fullmatch(
                " ".join(visible.values())
            ):
                first.complete_emphasized_label = True


class _VisibleText(HTMLParser):
    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.blocks: list[list[_Line]] = [[_Line()]]
        self._open_spans: dict[str, list[_Span]] = {"em": [], "strong": []}

    def _boundary(self, tag: str) -> None:
        if tag in BLOCK_ELEMENTS:
            for spans in self._open_spans.values():
                for span in spans:
                    span.finish()
                    span.starts_block = True
            self.blocks.append([_Line()])

    @override
    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        self._boundary(tag)
        if tag == "br":
            lines = self.blocks[-1]
            lines.append(_Line(hard_break_count=lines[-1].hard_break_count + 1))
        if tag in self._open_spans:
            prefix = " ".join("".join(line.parts) for line in self.blocks[-1]).lstrip()
            self._open_spans[tag].append(
                _Span(
                    top_level=not any(self._open_spans.values()),
                    starts_block=not TASK_MARKER.sub("", prefix).strip(),
                )
            )

    @override
    def handle_endtag(self, tag: str) -> None:
        self._boundary(tag)
        if spans := self._open_spans.get(tag):
            spans.pop().finish()

    @override
    def handle_data(self, data: str) -> None:
        lines = self.blocks[-1]
        for index, part in enumerate(data.split("\n")):
            if index:
                lines.append(_Line(hard_break_count=lines[-1].hard_break_count))
            line = lines[-1]
            line.parts.append(part)
            for spans in self._open_spans.values():
                for span in spans:
                    span.parts_by_line.setdefault(line, []).append(part)

    @override
    def close(self) -> None:
        super().close()
        for spans in self._open_spans.values():
            while spans:
                spans.pop().finish()


def _provisional_block(lines: list[_Line]) -> bool:
    visible = [(line, text) for line in lines if (text := "".join(line.parts).strip())]
    for index, (line, text) in enumerate(visible):
        wrapped_label = (
            text == line.bare_emphasized_label
            and 0 < index < len(visible) - 1
            and visible[index - 1][0].hard_break_count
            == visible[index + 1][0].hard_break_count
            and not PROVISIONAL.match(" ".join(part for _, part in visible[index:]))
        )
        if line.complete_emphasized_label or (
            line.top_level_emphasis
            and not wrapped_label
            and PROVISIONAL.match(TASK_MARKER.sub("", text))
        ):
            return True
    prose = " ".join(text for _, text in visible)
    return bool(PROVISIONAL.search(TASK_MARKER.sub("", prose)))


def provisional_release_notes(notes: str) -> bool:
    visible = _VisibleText()
    visible.feed(cast("str", MARKDOWN.render(notes)))
    visible.close()
    return any(_provisional_block(block) for block in visible.blocks)
