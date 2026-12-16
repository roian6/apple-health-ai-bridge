"""Read linked artwork and labels independently of README layout."""

from dataclasses import dataclass, field
from html.parser import HTMLParser

from typing_extensions import override


@dataclass
class Link:
    href: str
    text: str = ""
    images: list[dict[str, str | None]] = field(default_factory=list)


class _LinkParser(HTMLParser):
    def __init__(self) -> None:
        super().__init__()
        self.links: list[Link] = []
        self.current: Link | None = None

    @override
    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        attributes = dict(attrs)
        if tag == "a" and (href := attributes.get("href")):
            self.current = Link(href)
            self.links.append(self.current)
        elif tag in {"img", "source"} and self.current is not None:
            self.current.images.append(attributes)

    @override
    def handle_data(self, data: str) -> None:
        if self.current is not None:
            self.current.text += data

    @override
    def handle_endtag(self, tag: str) -> None:
        if tag == "a":
            self.current = None


def html_links(document: str) -> list[Link]:
    parser = _LinkParser()
    parser.feed(document)
    parser.close()
    return parser.links
