import hashlib
import re
import shutil
import subprocess
from collections import Counter
from importlib.metadata import distribution
from pathlib import Path

from markdown_it import MarkdownIt
from markdown_it.tree import SyntaxTreeNode
from pydantic import TypeAdapter
from typing_extensions import TypedDict

from health_bridge.connect_adapters import ADAPTERS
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


def _picker_clients() -> list[tuple[str, str]]:
    # Release verification runs pytest before setting up the renderer. The
    # locked dev environment also provides a Node binary for basedpyright.
    node = shutil.which("node") or str(
        distribution("nodejs-wheel-binaries").locate_file("nodejs_wheel/bin/node")
    )
    source = """
        import { catalog } from "./node-cli/clients.mjs";
        process.stdout.write(JSON.stringify(catalog.map(([id, name]) => [id, name])));
    """
    result = subprocess.run(
        [node, "--input-type=module", "--eval", source],
        cwd=ROOT,
        env={},
        check=True,
        capture_output=True,
        timeout=10,
    )
    return TypeAdapter(list[tuple[str, str]]).validate_json(result.stdout)


def test_local_client_catalog_matches_the_interactive_and_flag_adapters() -> None:
    docs = (ROOT / "docs/clients.md").read_text(encoding="utf-8")
    catalog = docs.split("### AI chat apps", 1)[1].split("### Cloud personal agents", 1)
    assert "### Agents & harnesses" in catalog[0]
    assert "### Coding agents & developer tools" in catalog[0]
    # Count the actual rows independently of the links in the recipe cells.
    document = SyntaxTreeNode(MarkdownIt().enable("table").parse(catalog[0]))
    bodies = [node for node in document.walk() if node.type == "tbody"]
    assert [len(body.children) for body in bodies] == [4, 4, 10]
    local: list[str] = []
    for body in bodies:
        for row in body.children:
            client, _, recipe = row.children
            local.append(client.children[0].content)
            assert any(node.type == "link" for node in recipe.walk())
    aliases = {
        "Grok Build (formerly Cursor)": "Grok Build (Cursor)",
        "Visual Studio Code": "VS Code",
    }
    labels = [aliases.get(name, name) for name in local]
    cloud = set(
        re.findall(
            r"^#### (.+)$",
            catalog[1].split("## Client setup recipes", 1)[0],
            re.MULTILINE,
        )
    )
    assert cloud == {"Grok Bot", "OpenAI dots", "Muse", "Tasks in Gemini"}
    assert len(labels) == len(ADAPTERS) == 18
    assert Counter(labels) == Counter(adapter.name for adapter in ADAPTERS.values())
    assert Counter(_picker_clients()) == Counter(
        (key, app.name) for key, app in ADAPTERS.items()
    )
    assert not cloud.intersection(labels)
