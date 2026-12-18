from pathlib import Path

ROOT = Path("ios/HealthBridgeCompanion")
CORE = ROOT / "Sources" / "HealthBridgeCompanionCore"

PRODUCT_FILES = (
    "DeliveryProtocolV1AckAuthentication.swift",
    "MailboxAckModels.swift",
    "MailboxAckFileReader.swift",
    "MailboxAckOutboxLookup.swift",
    "MailboxAckScanner.swift",
    "MailboxAckWindowReader.swift",
    "MailboxAckWindowSupport.swift",
    "MailboxAckClassifier.swift",
    "MailboxAckDeletion.swift",
)


def test_ack_authentication_precedes_outbox_lookup_and_scanner_is_nonterminal() -> None:
    scanner = (CORE / "MailboxAckScanner.swift").read_text(encoding="utf-8")
    authentication = scanner.index("DeliveryProtocolV1.authenticateAck")
    lookup = scanner.index("lookup.lookup")
    assert authentication < lookup

    product = "\n".join((CORE / name).read_text() for name in PRODUCT_FILES)
    for required in (
        "maximumScanFiles = 10_000",
        "maximumScanBytes: Int64 = 2 * 1024 * 1024 * 1024",
        "MailboxLayoutV1.maximumMetadataBytes",
        "O_NOFOLLOW",
        "openat(",
        "fstatat(",
        "fstat(",
        "st_nlink == 1",
        "unlinkat(",
        "MailboxLocatorV1.revalidate",
        "receiverSigningKeyID",
        "receiverBindingID",
        "payloadSHA256",
        "mailboxBoundItemsForAckScanning",
        "duplicateIdentical",
        "durableFinalizationRequired",
    ):
        assert required in product
    for forbidden in (
        "markUploaded(",
        "pendingItems(",
        "acknowledgeCursorCheckpoint(",
        "clearPending(",
        "UserDefaults",
        "os_log",
        "Logger(",
    ):
        assert forbidden not in product


def test_exact_fifo_head_ack_path_avoids_directory_enumeration() -> None:
    scanner = (CORE / "MailboxAckScanner.swift").read_text(encoding="utf-8")
    exact_start = scanner.index("func scanExact(")
    exact_end = scanner.index("func candidateWindow(", exact_start)
    exact = scanner[exact_start:exact_end]

    assert "MailboxAckFileReader.read(" in exact
    assert "requiredEnvelopeID: envelopeID" in exact
    assert "MailboxAckFileReader.enumerate(" not in exact
    assert "MailboxAckFileReader.enumerateWindow(" not in exact
    assert "getdirentriesattr(" not in exact
    assert "getattrlistbulk(" not in exact
