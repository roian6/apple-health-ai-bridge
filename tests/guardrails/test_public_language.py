import json
import re
import tomllib
from pathlib import Path
from typing import cast
from urllib.parse import quote

from health_bridge import __version__
from tests.guardrails.html_links import html_links
from tests.guardrails.viewmodel_sources import vm_paths

APP_STORE = "https://apps.apple.com/us/app/health-bridge-for-ai/id6786152806"

FORBIDDEN_PHRASES = (
    "medical advice",
    "diagnosis",
    "treatment",
    "health-risk",
    "recovery-score",
    "readiness score",
)

FILES_TO_SCAN = (
    Path("AGENTS.md"),
    Path("README.md"),
    Path("docs/reference/batch-v1.md"),
    Path("docs/reference/sqlite-v1.md"),
    Path("docs/architecture.md"),
    Path(".github/release/criteria.md"),
    Path(".github/release/app-review-notes-template.md"),
    Path(".github/CONTRIBUTING.md"),
    Path("fixtures/health_bridge_batch_v1.synthetic.json"),
    Path("fixtures/health_bridge_batch_v1.synthetic.ndjson"),
    Path("src/health_bridge/cli.py"),
    Path("src/health_bridge/cli_mcp.py"),
    Path("src/health_bridge/cli_query.py"),
    Path("src/health_bridge/mcp/server.py"),
    Path("src/health_bridge/mcp/tools.py"),
)
MARKDOWN_PATHS = tuple(Path.cwd().glob("*.md")) + tuple(
    path for root in (Path("docs"), Path(".github")) for path in root.rglob("*.md")
)
MARKDOWN_LINK_PATTERN = re.compile(r"\[[^\]]*\]\(([^)]+)\)")


def test_public_surfaces_avoid_forbidden_claim_phrases() -> None:
    # Given / When
    matches = [
        f"{path}:{phrase}"
        for path in FILES_TO_SCAN
        for phrase in FORBIDDEN_PHRASES
        if phrase in path.read_text(encoding="utf-8").lower()
    ]

    # Then
    assert matches == []


def test_foreground_sync_exposes_cancel_without_deleting_durable_queue() -> None:
    view_model = vm_paths()["Connection"].read_text(encoding="utf-8")
    content_view = Path(
        "ios/HealthBridgeCompanion/App/ContentView.swift",
    ).read_text(encoding="utf-8")

    assert "func cancelCurrentForegroundAction() async" in view_model
    assert "activeTasks.forEach { $0.cancel() }" in view_model
    assert "Any already queued uploads remain" in view_model
    assert 'title: "Cancel"' in content_view


def test_quickstart_does_not_expose_raw_sql_tool() -> None:
    # Given
    readme_text = Path("README.md").read_text(encoding="utf-8")
    architecture_text = Path("docs/architecture.md").read_text(encoding="utf-8")

    # When
    quickstart_text = f"{readme_text}\n{architecture_text}"

    # Then
    assert "query_health_sql" not in quickstart_text


def test_repository_has_no_unpublished_node_wrapper_surface() -> None:
    removed_paths = (
        "package.json",
        "package-lock.json",
        "tsconfig.json",
        "src-node",
        "test-node",
    )
    for relative_path in removed_paths:
        assert not (Path.cwd() / relative_path).exists()

    public_instructions = (
        Path("README.md"),
        Path("AGENTS.md"),
        *Path("docs").rglob("*.md"),
        Path(".github/release/criteria.md"),
    )
    for path in public_instructions:
        assert "npm" not in path.read_text(encoding="utf-8").lower()


def test_public_support_privacy_and_security_routes_are_explicit() -> None:
    # Given
    readme = Path("README.md").read_text()
    security = Path(".github/SECURITY.md").read_text()
    issue_config = Path(".github/ISSUE_TEMPLATE/config.yml")

    # Then
    for url in (
        "https://healthbridge.chanhyo.dev/",
        "https://healthbridge.chanhyo.dev/privacy",
        "https://healthbridge.chanhyo.dev/support",
    ):
        assert url in readme
    assert re.search(r"<h1\b[^>]*>\s*Apple Health AI Bridge\s*</h1>", readme)
    assert "not affiliated with, endorsed by, or sponsored by Apple Inc." in readme
    assert (
        "https://github.com/roian6/apple-health-ai-bridge/security/advisories/new"
        in security
    )
    assert "healthbridge@chanhyo.dev" in security
    assert issue_config.is_file()
    config_text = issue_config.read_text()
    assert "blank_issues_enabled: false" in config_text
    assert (
        "github.com/roian6/apple-health-ai-bridge/security/advisories/new"
        in config_text
    )
    assert "healthbridge.chanhyo.dev/support" in config_text
    assert "healthbridge.chanhyo.dev/privacy" in security


def test_public_install_and_status_links() -> None:
    readme = Path("README.md").read_text(encoding="utf-8")
    setup_links = MARKDOWN_LINK_PATTERN.findall(Path("docs/setup.md").read_text())
    assert APP_STORE in MARKDOWN_LINK_PATTERN.findall(readme)
    assert APP_STORE in setup_links
    assert "https://testflight.apple.com/join/GF4dbSEV" in setup_links
    artwork = "https://developer.apple.com/assets/elements/badges/download-on-the-app-store.svg"
    assert any(
        image.get("src") == artwork
        for link in html_links(readme)
        if link.href == APP_STORE
        for image in link.images
    )

    documents = "\n".join(
        Path(document).read_text(encoding="utf-8")
        for document in ("README.md", ".github/CONTRIBUTING.md")
    )
    repository = "roian6/apple-health-ai-bridge"
    scorecard = f"https://api.scorecard.dev/projects/github.com/{repository}/"
    encoded_scorecard = quote(scorecard, safe="")
    expected_links = (
        (
            f"https://github.com/{repository}/releases",
            f"https://img.shields.io/github/v/release/{repository}?filter=receiver-v%2A",
        ),
        (
            f"https://github.com/{repository}/actions/workflows/python.yml",
            f"https://img.shields.io/github/actions/workflow/status/{repository}/python.yml?branch=main",
        ),
        (
            f"https://github.com/{repository}/actions/workflows/ios.yml",
            f"https://img.shields.io/github/actions/workflow/status/{repository}/ios.yml?branch=main",
        ),
        ("LICENSE", f"https://img.shields.io/github/license/{repository}?"),
        (
            f"https://glama.ai/mcp/servers/{repository}",
            f"https://glama.ai/mcp/servers/{repository}/badges/score.svg",
        ),
        (
            scorecard,
            f"https://img.shields.io/badge/dynamic/json?url={encoded_scorecard}&query=%24.score&label=OpenSSF%20Scorecard&suffix=%2F10&",
        ),
    )
    links = html_links(documents)
    for target, endpoint in expected_links:
        assert any(
            (image.get("src") or "").startswith(endpoint)
            for link in links
            if link.href == target
            for image in link.images
        ), target


def test_package_metadata_connects_distribution_to_public_surfaces() -> None:
    with Path("pyproject.toml").open("rb") as handle:
        pyproject = cast("dict[str, object]", tomllib.load(handle))
    project = cast("dict[str, object]", pyproject["project"])

    assert project["name"] == "apple-health-ai-bridge"
    description = str(project["description"]).lower()
    for term in (
        "open-source",
        "receiver",
        "read-only cli/mcp",
        "apple health ai bridge",
    ):
        assert term in description
    assert project["scripts"] == {"health-bridge": "health_bridge.cli:run"}
    assert set(cast("list[str]", project["keywords"])) == {
        "ai-agents",
        "apple-health",
        "healthkit",
        "local-first",
        "mcp",
    }
    assert project["urls"] == {
        "Homepage": "https://healthbridge.chanhyo.dev/",
        "Documentation": (
            "https://github.com/roian6/apple-health-ai-bridge/tree/main/docs"
        ),
        "Source": "https://github.com/roian6/apple-health-ai-bridge",
        "Issues": "https://github.com/roian6/apple-health-ai-bridge/issues",
        "Releases": "https://github.com/roian6/apple-health-ai-bridge/releases",
    }
    server = Path("src/health_bridge/mcp/server.py").read_text(encoding="utf-8")
    assert '"serverInfo": {"name": "health-bridge"' in server


def test_guided_installation_precedes_manual_routes() -> None:
    setup = Path("docs/setup.md").read_text(encoding="utf-8")
    prerequisites, install = setup.split("## Install the receiver\n", 1)
    assert "Node.js 22" in prerequisites
    assert "(reference/cli.md#flag-based-setup)" in prerequisites
    standard, full = install.split("## Verify the Receiver release\n", 1)
    assert "(#guided-setup)" in standard
    assert 'export PATH="$HOME/.local/bin:$PATH"' in standard
    assert "Cloud sync (Beta)" in standard
    assert "signed helper" in standard
    assert (
        "(icloud-mailbox-service.md#install-and-verify-the-signed-helper)" in standard
    )
    assert "same Apple Account" in standard
    assert "iCloud Drive" in standard
    assert "<summary>Verify and install a signed GitHub release</summary>" in standard
    requirements = full.split("### Verify the signed tag", 1)[0]
    for tool in (
        "Python 3.11",
        "uv",
        "Bash",
        "Git",
        "SSH",
        "shasum",
        "gh attestation verify",
        "jq",
        "Xcode",
        "xcrun stapler",
    ):
        assert tool in requirements
    steps = (
        "### Verify the signed tag",
        "Release proof verified.",
        "### Install the verified wheel",
        'uv tool install "./apple_health_ai_bridge-',
        "command -v health-bridge && health-bridge --version",
        "</details>",
        "## Guided setup",
        "## Manage a guided installation",
        "## Upgrade the Receiver",
        "## Route A:",
        "## Route B:",
        "## Route C:",
        "## Set up Direct with flags",
    )
    positions = [full.index(step) for step in steps]
    assert positions == sorted(positions)


def test_guided_quickstart_checks_features_and_offers_a_direct_code() -> None:
    readme = Path("README.md").read_text(encoding="utf-8")
    clients = Path("docs/clients.md").read_text(encoding="utf-8")
    assert not re.search(r"(?<!\d)\d+\.\d+\.\d+\b", readme)
    assert not re.search(
        r"\b(?:\d+|eighteen)\b[\s*]+(?:(?:supported|local|stdio|AI) )*clients\b",
        readme + clients,
        re.IGNORECASE,
    )
    hero = readme.split("</div>", 1)[0]
    assert [link.text.strip() for link in html_links(hero) if link.text.strip()] == [
        "What it unlocks",
        "Install",
        "Site",
        "Discord",
    ]
    quickstart, rest = readme.split("## Get started", 1)[1].split(
        "## Choose your AI", 1
    )
    assert (
        "Direct and Home Wi-Fi background receivers"
        in rest.split("## Manage your setup", 1)[1]
    )
    steps, fallback = quickstart.split("<details>")
    assert re.findall(r"^(\d+)\. ", steps, re.MULTILINE) == ["1", "2", "3"]
    assert "(docs/setup.md#install-the-receiver)" in steps.split("\n2. ", 1)[0]
    assert re.findall(
        r"^   ```bash\n   health-bridge (.+)\n   ```$", steps, re.MULTILINE
    ) == ["setup", "connect"]
    pairing_step = steps.split("\n2. ", 1)[1].split("\n3. ", 1)[0]
    assert "`health-bridge doctor`" in pairing_step
    assert "Last transfer confirmed" in pairing_step
    assert "(docs/setup.md#ask-your-first-question)" in steps
    assert "(docs/reference/cli.md#flag-based-setup)" in fallback
    setup = Path("docs/setup.md").read_text(encoding="utf-8")
    for guide in (fallback, setup.split("## Guided setup", 1)[0]):
        check = guide.split("`health-bridge --help`", 1)[1]
        for requirement in ("`doctor`", "`connect`", "docs/"):
            assert requirement in check
    guided = setup.split("## Guided setup", 1)[1].split(
        "## Manage a guided installation", 1
    )[0]
    for guide in (quickstart, guided):
        pairing = guide.split("health-bridge setup", 1)[1].lower()
        for step in (
            "iphone camera",
            "ssh",
            "use a code instead",
            "server address",
            "invitation code",
        ):
            assert step in pairing


def test_quickstart_and_catalog_fragments_resolve() -> None:
    for source in (Path("README.md"), Path("docs/setup.md"), Path("docs/clients.md")):
        text = source.read_text(encoding="utf-8")
        targets = [match[1] for match in MARKDOWN_LINK_PATTERN.finditer(text)]
        targets.extend(link.href for link in html_links(text))
        for target in targets:
            path, _, fragment = target.partition("#")
            if not fragment or "://" in path:
                continue
            destination = (
                (source.parent / path).read_text(encoding="utf-8") if path else text
            )
            headings = re.finditer(r"^#{1,6} (.+)$", destination, re.MULTILINE)
            anchors = {
                re.sub(r"[^\w -]", "", heading[1].lower()).replace(" ", "-")
                for heading in headings
            }
            anchors.update(re.findall(r'<a id="([^"]+)">', destination))
            assert fragment in anchors, (source, target)


def test_mailbox_guidance_distinguishes_helper_and_service_ownership() -> None:
    mailbox = Path("docs/icloud-mailbox-service.md").read_text(encoding="utf-8")
    overview = mailbox.split("## How Mailbox works", 1)[1].split(
        "## Release availability", 1
    )[0]
    assert "signed macOS ACK helper is **required for Cloud sync (Beta)**" in overview
    assert "needs neither the helper nor the Mailbox service" in overview
    upgrade = mailbox.split("## Replace the installed helper", 1)[1]
    preflight, replacement = upgrade.split("uv tool install --force", 1)
    assert "health-bridge update" not in preflight
    assert preflight.index(
        "health-bridge mailbox service status --json"
    ) < preflight.index("launchctl bootout")
    assert "installed_inactive" in preflight
    assert (
        replacement.index("health-bridge mailbox helper status --json")
        < replacement.index("health-bridge update --json")
        < replacement.index("health-bridge update --apply")
    )
    uninstall = mailbox.split("## Uninstall", 1)[1]
    guided, manual = uninstall.split("Mailbox service only (manual installations only)")
    assert "health-bridge uninstall --json" in guided
    assert "#replace-the-installed-helper" in manual
    assert "health-bridge mailbox service uninstall --json" in manual


def test_onboarding_connects_a_private_receiver_to_an_existing_store() -> None:
    readme = Path("README.md").read_text(encoding="utf-8")
    setup_guide = Path("docs/setup.md").read_text(encoding="utf-8")
    agent_guide = Path("docs/agent-assisted-setup.md").read_text(encoding="utf-8")
    pairing = Path("docs/pairing.md").read_text(encoding="utf-8")
    self_build = Path("docs/self-build.md").read_text(encoding="utf-8")
    onboarding_copy = f"{readme}\n{setup_guide}\n{agent_guide}\n{pairing}\n{self_build}"

    assert re.search(r"\b(?:Mac|macOS) or Linux computer\b", readme)
    assert "SHA256SUMS" in setup_guide
    assert (
        "Keep using the root path until both installed components support a prefix"
        in setup_guide
    )
    assert "Native Windows receivers are unsupported" in setup_guide
    assert "Numeric LAN IPs are supported" in setup_guide
    assert "scutil --get LocalHostName" in setup_guide
    assert "Local Network permission alert may fail" in setup_guide
    assert "Allow LAN access" in setup_guide
    assert "your-private-host.example" not in onboarding_copy
    assert "<phone-reachable-private-host>" not in onboarding_copy
    assert "The project does not issue this URL" in setup_guide
    assert "Already use Tailscale" in setup_guide
    assert "Agent-assisted private HTTPS ingress" in setup_guide
    assert "local-network-only route" in setup_guide
    assert "Do not expose port 8765 directly to the public internet" in setup_guide
    assert "If no suitable private route exists" in setup_guide
    for safety_copy in (setup_guide, agent_guide):
        assert "must not create a provider account" in safety_copy
        assert "activate a paid plan" in safety_copy
        assert "incur charges" in safety_copy
        assert "explicit approval for each" in safety_copy
    assert setup_guide.index("Local-network-only fallback") < setup_guide.index(
        "## Set up Direct with flags"
    )
    assert "--receiver-host 0.0.0.0" in setup_guide
    assert "--receiver-port 8765" in setup_guide

    for guide, setup_step, pairing_step in (
        (agent_guide, "run the matching setup command", "open the private setup page"),
        (
            pairing,
            "run the route-specific `health-bridge setup` command",
            "open the setup-generated pairing page",
        ),
        (self_build, "run exactly one setup command", "setup-generated HTML"),
    ):
        assert "Routes A and B use HTTPS" in guide
        assert "Route C deliberately uses HTTP only on the same trusted LAN" in guide
        service = guide.index("approved service manager")
        local = guide.index("printed local health URL")
        phone = guide.index(
            "Open that exact phone-facing `/health` URL on the physical iPhone"
        )
        assert (
            guide.index(setup_step)
            < service
            < local
            < phone
            < guide.index(pairing_step)
        )

    assert "(docs/setup.md)" in readme
    assert "private HTTPS route" in readme
    ordered_steps = (
        "health-bridge setup --json",
        "health-bridge receiver start",
        "receiver_health_url",
        "## Pair the iPhone",
    )
    positions = [setup_guide.index(step) for step in ordered_steps]
    assert positions == sorted(positions)

    _check_existing_store_descriptor(setup_guide)


def _check_existing_store_descriptor(setup: str) -> None:
    entries = list(re.finditer(r"```json\s*\n(.*?)\n```", setup, re.DOTALL))
    assert len(entries) == 1
    entry = entries[0]
    descriptor = cast("dict[str, object]", json.loads(entry[1]))
    assert str(descriptor["command"]).endswith("health-bridge")
    assert descriptor["args"] == [
        "mcp",
        "start",
        "--db",
        "/absolute/path/to/health.sqlite",
    ]
    client_setup, first_question = setup[: entry.start()], setup[entry.end() :]
    assert "command -v health-bridge" in client_setup
    assert "already paired" in client_setup
    assert "get_bridge_status" in first_question
    assert "list_synced_metrics" in first_question


def test_current_component_identities_are_explicit() -> None:
    pyproject = Path("pyproject.toml").read_text()
    package_init = Path("src/health_bridge/__init__.py").read_text()
    xcode_project = Path(
        "ios/HealthBridgeCompanion/HealthBridgeCompanion.xcodeproj/project.pbxproj"
    ).read_text()
    content_view = Path("ios/HealthBridgeCompanion/App/ContentView.swift").read_text()
    server_manifest = Path("server.json").read_text()
    security = Path(".github/SECURITY.md").read_text()

    assert f'version = "{__version__}"' in pyproject
    assert f'__version__: Final = "{__version__}"' in package_init
    assert f'"version": "{__version__}"' in server_manifest
    versions = cast(
        "dict[str, dict[str, str]]",
        json.loads(Path("component-versions.json").read_text()),
    )
    ios = versions["ios_companion"]
    assert xcode_project.count(f"MARKETING_VERSION = {ios['marketing_version']};") == 2
    assert xcode_project.count(f"CURRENT_PROJECT_VERSION = {ios['build']};") == 2
    for value in (ios["marketing_version"], ios["build"]):
        assert f'?? "{value}"' in content_view
    assert "pre-1.0" not in security


def test_public_markdown_relative_links_resolve() -> None:
    broken: list[str] = []
    for source in MARKDOWN_PATHS:
        text = source.read_text(encoding="utf-8")
        for match in MARKDOWN_LINK_PATTERN.finditer(text):
            raw_target = match.group(1)
            target = raw_target.strip().split(maxsplit=1)[0].strip("<>")
            if (
                not target
                or target.startswith("#")
                or re.match(r"^[a-z][a-z0-9+.-]*:", target, re.IGNORECASE)
            ):
                continue
            path_text = target.split("#", maxsplit=1)[0]
            resolved = (
                Path.cwd() / path_text.lstrip("/")
                if path_text.startswith("/")
                else source.parent / path_text
            )
            if not resolved.exists():
                broken.append(f"{source}:{target}")

    assert broken == []
