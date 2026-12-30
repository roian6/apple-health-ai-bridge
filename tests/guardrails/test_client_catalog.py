import base64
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
CATEGORIES = {
    "AI chat apps": ["ChatGPT Desktop", "Claude Desktop", "LM Studio", "Cherry Studio"],
    "Coding agents & developer tools": [
        "Claude Code",
        "Codex CLI",
        "Visual Studio Code",
        "GitHub Copilot CLI",
        "Grok Build",
        "OpenCode",
        "Antigravity CLI",
        "Warp",
        "Amp",
        "Factory Droid",
    ],
    "Agents & harnesses": ["OpenClaw", "Hermes Agent", "Goose", "Pi"],
    "Cloud personal agents": [
        "Claude Duet",
        "OpenAI dots",
        "Gemini Agent",
        "Grok Bot",
        "Muse",
    ],
}
CLOUD = CATEGORIES["Cloud personal agents"]
DUET = "https://claude.com/product/claude-duet"
GEMINI = "https://gemini.google/overview/agent/"


class CatalogMark(TypedDict):
    file: str
    product: str
    packagedSHA256: str
    originalSHA256: str


class Provenance(TypedDict):
    updatedDate: str
    assets: list[CatalogMark]


def catalog_marks() -> list[CatalogMark]:
    source = (ASSETS / "provenance.json").read_bytes()
    return TypeAdapter(Provenance).validate_json(source)["assets"]


def test_catalog_marks_match_recorded_bytes() -> None:
    for mark in catalog_marks():
        path = ASSETS / mark["file"]
        digest = hashlib.sha256(path.read_bytes()).hexdigest()
        assert digest == mark["packagedSHA256"], path


def test_cloud_product_sources_and_original_duet_artwork() -> None:
    provenance = TypeAdapter(Provenance).validate_json(
        (ASSETS / "provenance.json").read_bytes()
    )
    assert provenance["updatedDate"] >= "2026-12-27"
    duet = next(
        mark for mark in provenance["assets"] if mark["product"] == "Claude Duet"
    )
    icon = (ASSETS / duet["file"]).read_text(encoding="utf-8")
    png = icon.split('href="data:image/png;base64,', 1)[1].split('"', 1)[0]
    assert (
        hashlib.sha256(base64.b64decode(png, validate=True)).hexdigest()
        == duet["originalSHA256"]
    )
    clients = (ROOT / "docs/clients.md").read_text(encoding="utf-8")
    duet_section = clients.split("#### Claude Duet\n", 1)[1].split("#### ", 1)[0]
    gemini_section = clients.split("#### Gemini Agent\n", 1)[1].split("#### ", 1)[0]
    assert f"({DUET})" in duet_section
    assert (
        "(https://support.claude.com/en/articles/17631495-get-started-with-claude-duet)"
        in duet_section
    )
    assert f"({GEMINI})" in gemini_section
    assert "(https://support.google.com/gemini/answer/17209137)" in gemini_section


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
    catalog = readme.split("## Choose your AI\n", 1)[1].split("\n## ", 1)[0]
    visible, local, cloud = catalog.split("<details>")
    featured = [
        "ChatGPT Desktop",
        "Claude Desktop",
        "Claude Code",
        "Codex CLI",
        "OpenClaw",
        "Hermes Agent",
        "Visual Studio Code",
        "LM Studio",
    ]
    remaining = [
        name
        for group in list(CATEGORIES.values())[:-1]
        for name in group
        if name not in featured
    ]
    for block, title, clients_in_block in (
        (local, "More local clients", remaining),
        (cloud, "Cloud personal agents", CLOUD),
    ):
        assert block.count("</details>") == 1
        assert block.rstrip().endswith("</details>")
        summary, body = block.strip().split("</summary>")
        prefix = f"<summary>{title} ("
        assert summary.startswith(prefix)
        assert summary.endswith(")")
        names = summary[len(prefix) : -1].removesuffix(", ...").split(", ")
        assert all(name in clients_in_block for name in names)
        assert "<table" in body
    for section, expected in ((visible, featured), (local, remaining), (cloud, CLOUD)):
        assert [
            link.text.strip() for link in html_links(section) if link.images
        ] == expected
        rows = list(re.finditer(r"<tr>(.*?)</tr>", section, re.DOTALL))
        assert len(rows) == (len(expected) + 1) // 2
        for index, row in enumerate(rows):
            cells = re.finditer(r'<td\b(?:[^>]*\bcolspan="(\d+)")?[^>]*>', row[1])
            single_client = index * 2 + 1 == len(expected)
            assert [int(cell[1] or 1) for cell in cells] == (
                [2] if single_client else [1, 1]
            )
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

    for title, bookmark in (
        ("Grok Build", "cursor"),
        ("Gemini Agent", "tasks-in-gemini"),
    ):
        anchor = f'<a id="{bookmark}"></a>'
        assert clients.count(anchor) == 1
        assert re.search(rf"^#{{3,4}} {title}\n\s*{anchor}", clients, re.MULTILINE)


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
    directory = docs.split("### Manual configuration and checks", 1)[1].split(
        "## Client setup recipes", 1
    )[0]
    assert re.findall(r"^### (.+)$", directory, re.MULTILINE) == list(CATEGORIES)
    # Count the actual rows independently of the links in the recipe cells.
    document = SyntaxTreeNode(MarkdownIt().enable("table").parse(catalog[0]))
    bodies = [node for node in document.walk() if node.type == "tbody"]
    assert [len(body.children) for body in bodies] == [4, 10, 4]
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
    visible = [name.removesuffix(" (formerly Cursor)") for name in local]
    assert visible == [
        name for group in list(CATEGORIES.values())[:-1] for name in group
    ]
    assert re.findall(r"^#### (.+)$", directory, re.MULTILINE) == CLOUD
    assert len(labels) == len(ADAPTERS) == 18
    assert Counter(labels) == Counter(adapter.name for adapter in ADAPTERS.values())
    assert Counter(_picker_clients()) == Counter(
        (key, app.name) for key, app in ADAPTERS.items()
    )
    assert set(CLOUD).isdisjoint(labels)
