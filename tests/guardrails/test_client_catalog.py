import hashlib
import re
from pathlib import Path

from pydantic import TypeAdapter
from typing_extensions import TypedDict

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
    coding = readme.split("### Coding agents & developer tools\n")[1].split("\n### ")[0]
    cloud = readme.split("### Cloud personal agents\n")[1].split("\n## ")[0]
    links = r'<a href="docs/clients.md#([^"]+)">([^\n]*?)<br>([^<]+)</a>'
    build = [m for m in re.finditer(links, coding) if m[3] == "Grok Build"]
    cloud_entries = list(re.finditer(links, cloud))
    assert len(build) == 1
    assert "<br>Cursor</a>" not in readme
    assert [m[3] for m in cloud_entries] == [
        "Grok Bot",
        "OpenAI dots",
        "Muse",
        "Tasks in Gemini",
    ]
    for entry in [*build, *cloud_entries]:
        fragment, artwork, label = entry[1], entry[2], entry[3]
        assert fragments.count(fragment) == 1
        assert readme.count(f'<a href="docs/clients.md#{fragment}">') == 1
        sources = re.finditer(r'(?:src|srcset)="assets/clients/([^"]+)"', artwork)
        files = [m[1] for m in sources]
        assert files
        assert all(products[name] == label for name in files)
    build_recipe = clients.split("### Grok Build\n")[1].split("\n### ")[0]
    assert '<a id="cursor"></a>' in build_recipe
