from pathlib import Path


def test_security_support_and_ownership_routes_are_current() -> None:
    security = Path(".github/SECURITY.md").read_text(encoding="utf-8")
    support = Path(".github/SUPPORT.md").read_text(encoding="utf-8")
    codeowners = Path(".github/CODEOWNERS").read_text(encoding="utf-8")

    assert "developer-preview" not in security
    assert (
        "https://github.com/roian6/apple-health-ai-bridge/releases/latest" in security
    )
    assert "TestFlight is a separate beta channel" in security
    assert "security/advisories/new" in security
    assert "healthbridge@chanhyo.dev" in security

    for marker in (
        "Private security reports",
        "Setup and product support",
        "Reproducible bugs",
        "Feature proposals",
        "healthbridge.chanhyo.dev/support",
        "security/advisories/new",
    ):
        assert marker in support

    for marker in (
        "* @roian6",
        "/ios/ @roian6",
        "/src/ @roian6",
        "/docs/ @roian6",
        "/.github/ @roian6",
    ):
        assert marker in codeowners
