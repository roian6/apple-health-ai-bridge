from pathlib import Path

ROOT = Path("ios/HealthBridgeCompanion")
CORE = ROOT / "Sources" / "HealthBridgeCompanionCore"

PRODUCT_FILES = (
    "OutboxDeliveryModels.swift",
    "OutboxDeliveryFinalizers.swift",
    "OutboxDeliveryCoordinator.swift",
    "OutboxDeliveryCoordinatorAck.swift",
)


def test_coordinator_has_no_encoder_parallel_database_network_or_logging() -> None:
    source = "\n".join(
        (CORE / name).read_text(encoding="utf-8") for name in PRODUCT_FILES
    )
    assert "HealthBridgeBatchEncoder" not in source
    assert "SQLite" not in source
    assert "URLSession" not in source
    assert "print(" not in source
