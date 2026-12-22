"""Read live companion sources, preserving cross-declaration guardrail windows."""

import re
from dataclasses import dataclass
from pathlib import Path
from typing import Final

from tests.guardrails.mailbox_publication_guard import SwiftLexer, swift_block_end

STEM: Final = "HealthBridgeCompanionViewModel"
BASE: Final = Path("ios/HealthBridgeCompanion/App") / f"{STEM}.swift"
_SUFFIXES: Final = (
    "",
    "Connection",
    "DirectSync",
    "Pairing",
    "Background",
    "AutomaticSync",
    "Health",
    "SleepStorage",
    "Quantities",
)
_IMPORTS: Final = """import Foundation
#if canImport(HealthKit)
import HealthKit
#endif
#if os(iOS)
import UIKit
#endif
import SwiftUI

"""
_EXTENSION: Final = f"extension {STEM} {{\n"
_HOOK: Final = """    #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
    var beforeDirectSchedulingSnapshot: (() -> Void)?
    #endif
"""
_IOS_HOOK: Final = f"    #if os(iOS)\n{_HOOK}    #endif\n"

# Original declaration order. Each boundary starts a run in the given file.
# Use the Swift spelling, including access, so a changed boundary fails closed.
_RUNS: Final = (
    ("", "import Foundation"),
    ("Background", "internal enum MailboxDeliveryOperation:"),
    ("", "internal struct ReceiverSyncProgressScope:"),
    ("Pairing", "@MainActor\nprivate final class TerminalBackgroundPayloadDrainResult"),
    ("", "enum DisconnectReceiverOutcome:"),
    ("DirectSync", "    private enum ManualSyncLane:"),
    ("Connection", "    internal enum ConnectionIssue {"),
    ("DirectSync", "    @MainActor\n    internal final class ManualSyncProcessor {"),
    ("", "    @Published var receiverURLString:"),
    ("Connection", "    var automaticSyncRegistrationLine:"),
    ("", "    @Published var healthPermissionsRequested:"),
    ("Connection", "    private var committedMailboxBindingID:"),
    ("", "    internal enum LegacySleepEvidence {"),
    ("Connection", "    struct ProcessingSnapshot {"),
    ("", "    internal func performDisconnectReceiverWhileHoldingRequestGate("),
    ("Connection", "    internal func checkReceiverHealth("),
    ("DirectSync", "    func performPrimaryAction("),
    ("Connection", "    func clearPendingOutbox("),
    ("Pairing", "    func bootstrap("),
    ("", "    internal func refreshMailboxKeyDiagnosticState("),
    ("Connection", "    internal func reloadCommittedReceiverSettings("),
    ("Pairing", "    internal func requireTrustedEmptyOutboxForConnectionTransition("),
    ("", "    internal func withTerminalTransitionRequestGate<Result>("),
    ("Pairing", "    internal enum ConnectionTransitionPurpose {"),
    (
        "DirectSync",
        "    internal func requireUnchangedConnectionGenerationDuringRecovery(",
    ),
    ("Background", "    internal func activateAutomaticSyncIfReady("),
    ("Pairing", "    func dismissPairingInputError("),
    ("", "    func requestBackgroundSyncEnabled("),
    ("Background", "    private func recordBackgroundSyncRegistrationIfAllowed("),
    ("", "    func setAutomaticSyncOwnerActive("),
    ("Background", "    func setAutomaticSyncActiveObserverCount("),
    ("", "    internal var unconfirmedObserverRecovery:"),
    ("Background", "\n    func retryObserverRecoveryMarker("),
    ("", _HOOK),
    ("Background", "\n    private func schedulePendingBackgroundOutboxUploadsNow("),
    ("AutomaticSync", "    internal func directHighWater("),
    ("", "    internal func noteBackgroundAutomaticSyncFailure(\n        stage:"),
    (
        "AutomaticSync",
        "    internal func noteBackgroundAutomaticSyncFailure(\n        _ failure:",
    ),
    ("Health", "    func requestHealthPermissions("),
    ("SleepStorage", "    private enum SleepPageProgress {"),
    ("Quantities", "    func syncSupportedQuantityMetrics("),
    ("SleepStorage", "    internal func retryPrivateStoreInitialization("),
    ("DirectSync", "    private func nextInlineDeadline("),
    ("Background", "    internal func recordNewMailboxFinalization("),
    ("SleepStorage", "    internal struct SleepOperationSnapshot {"),
    ("Background", "    private static var backgroundDateFormatter:"),
    ("", "    private func appendActivityLog("),
    ("Background", "    private static func backgroundRefreshDiagnosticSummary("),
    ("Health", "    private enum ErrorContext {"),
    ("Quantities", "    internal func utcCalendar("),
    ("Health", "    internal func describe(_ error:"),
    ("Pairing", "    private func describePairingFailure("),
    ("", "}\n"),
)


def vm_paths(base: Path = BASE) -> dict[str, Path]:
    paths = {suffix: base.with_name(f"{STEM}{suffix}.swift") for suffix in _SUFFIXES}
    assert set(base.parent.rglob(f"{STEM}*.swift")) == set(paths.values())
    assert all(path.is_file() for path in paths.values())
    return paths


def _unwrap(suffix: str, source: str) -> tuple[str, str]:
    """Remove the same scaffolding from raw and masked text to keep offsets aligned."""
    assert source.startswith(_IMPORTS)
    structure = SwiftLexer(source).views().structure
    if not suffix:
        assert source.count(_IOS_HOOK) == structure.count(_IOS_HOOK) == 1
        opening = structure.index(
            f"@MainActor\nfinal class {STEM}: ObservableObject {{"
        )
        assert (
            swift_block_end(structure, structure.index("{", opening)) == len(source) - 2
        )
        return source.replace(_IOS_HOOK, _HOOK), structure.replace(_IOS_HOOK, _HOOK)
    assert structure.count(_EXTENSION) == 1
    start = structure.index(_EXTENSION)
    if suffix not in ("Background", "Pairing"):
        assert start == len(_IMPORTS)
    assert source.endswith("}\n")
    end = start + len(_EXTENSION)
    assert swift_block_end(structure, end - 2) == len(source) - 2
    return (
        source[len(_IMPORTS) : start] + source[end:-2],
        structure[len(_IMPORTS) : start] + structure[end:-2],
    )


def _boundary(source: str, structure: str, anchor: str) -> int:
    if anchor == "}\n":
        assert source.endswith(anchor)
        return len(source) - len(anchor)
    hits = list(re.finditer("^" + re.escape(anchor), structure, re.MULTILINE))
    assert len(hits) == 1, anchor
    start = hits[0].start()
    if anchor in (
        "    internal enum LegacySleepEvidence {",
        "    private func nextInlineDeadline(",
    ):
        # Keep the two leading comment lines with their declaration.
        for _ in range(2):
            start = source.rindex("\n", 0, start - 1) + 1
            assert source.startswith("    //", start)
    return start


def _runs(suffix: str, source: str) -> dict[str, str]:
    body, structure = _unwrap(suffix, source)
    anchors = [anchor for owner, anchor in _RUNS if owner == suffix]
    offsets = [_boundary(body, structure, anchor) for anchor in anchors]
    assert offsets[0] == 0
    pieces = {
        anchor: body[start:end]
        for anchor, start, end in zip(
            anchors, offsets, [*offsets[1:], len(body)], strict=True
        )
    }
    assert "".join(pieces.values()) == body
    return pieces


@dataclass(frozen=True)
class VMSource:
    base: Path = BASE

    def read_text(self, encoding: str = "utf-8") -> str:
        runs = {
            owner: _runs(owner, path.read_text(encoding=encoding))
            for owner, path in vm_paths(self.base).items()
        }
        return "".join(runs[owner][anchor] for owner, anchor in _RUNS)


def declaration_bounds(source: str, signature: str) -> tuple[int, int]:
    """Return raw offsets, ignoring braces in comments, strings and defaults."""
    structure = SwiftLexer(source).views().structure
    assert structure.count(signature) == 1, signature
    start = structure.index(signature)
    depth = 0
    for token in re.finditer(r"[(){}]", structure[start:]):
        if token[0] == "(":
            depth += 1
        elif token[0] == ")":
            depth -= 1
        elif token[0] == "{" and depth == 0:
            return start, swift_block_end(structure, start + token.start()) + 1
    msg = f"Missing declaration body for {signature}"
    raise AssertionError(msg)
