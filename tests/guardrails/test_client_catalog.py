import hashlib
import re
from collections import Counter
from pathlib import Path

from pydantic import TypeAdapter
from typing_extensions import TypedDict

from tests.guardrails.html_links import html_links

ROOT = Path(__file__).resolve().parents[2]
ASSETS = ROOT / "assets/clients"


class CatalogMark(TypedDict):
    file: str
    product: str
    packagedSHA256: str


class Provenance(TypedDict):
    assets: list[CatalogMark]


def catalog_marks() -> list[CatalogMark]:
    source = (ASSETS / "provenance.json").read_bytes()
    return TypeAdapter(Provenance).validate_json(source)["assets"]


def test_catalog_marks_match_recorded_bytes() -> None:
    for mark in catalog_marks():
        path = ASSETS / mark["file"]
        digest = hashlib.sha256(path.read_bytes()).hexdigest()
        assert digest == mark["packagedSHA256"], path


def test_catalog_links_identify_products_and_resolve_to_client_sections() -> None:
    readme = (ROOT / "README.md").read_text(encoding="utf-8")
    clients = (ROOT / "docs/clients.md").read_text(encoding="utf-8")
    headings = re.finditer(r"^#{2,4} (.+)$", clients, re.MULTILINE)
    fragments = [m[1].lower().replace(" ", "-") for m in headings]
    products = {mark["file"]: mark["product"] for mark in catalog_marks()}
    links = [
        link for link in html_links(readme) if link.href.startswith("docs/clients.md#")
    ]
    # Some cards intentionally share a product-family mark.
    aliases = {"ChatGPT Desktop": "Codex CLI", "GitHub Copilot CLI": "GitHub Copilot"}
    approved = (set(products.values()) - {"Cursor", "GitHub Copilot"}) | aliases.keys()
    labels = [" ".join(link.text.split()) for link in links]
    assert {
        "Grok Build",
        "Grok Bot",
        "OpenAI dots",
        "Muse",
        "Tasks in Gemini",
    } <= approved
    assert Counter(labels) == Counter(approved)
    assert len({link.href for link in links}) == len(links)
    for label, link in zip(labels, links, strict=True):
        fragment = link.href.split("#", 1)[1]
        assert fragments.count(fragment) == 1
        assert link.images
        for image in link.images:
            sources = [image[key] for key in ("src", "srcset") if key in image]
            assert sources
            for source in sources:
                assert source
                assert source.startswith("assets/clients/")
                assert products[source.removeprefix("assets/clients/")] == aliases.get(
                    label, label
                )

    # Existing Cursor bookmarks must still land in the Grok Build recipe.
    recipe = re.search(
        r"^#{2,4} Grok Build\s*$(.*?)(?=^#{2,4} |\Z)", clients, re.MULTILINE | re.DOTALL
    )
    assert recipe
    assert re.search(r"""<a\s+id=["']cursor["']""", recipe[1])
