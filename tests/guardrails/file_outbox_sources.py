"""Use the owning file for ordered regions and all files for module-wide checks."""

from pathlib import Path

CORE = (
    Path(__file__).resolve().parents[2]
    / "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore"
)
OUTBOX = CORE / "FileOutbox.swift"
DIRECT = CORE / "FileOutboxDirect.swift"
JOURNAL = CORE / "FileOutboxJournal.swift"
MAILBOX = CORE / "FileOutboxMailbox.swift"
PAIRING = CORE / "FileOutboxPairing.swift"
PROGRESS = CORE / "FileOutboxProgress.swift"
SETTINGS = CORE / "FileOutboxSettings.swift"
TYPES = CORE / "FileOutboxTypes.swift"

SHARED = (OUTBOX, DIRECT, JOURNAL, MAILBOX, TYPES)
SHIPPING_ONLY = (PAIRING, PROGRESS, SETTINGS)


def all_sources() -> str:
    paths = sorted(CORE.glob("FileOutbox*.swift"))
    assert paths == sorted((*SHARED, *SHIPPING_ONLY))
    return "\n".join(path.read_text(encoding="utf-8") for path in paths)
