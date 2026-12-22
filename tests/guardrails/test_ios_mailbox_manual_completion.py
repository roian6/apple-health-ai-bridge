"""Mutation controls for frozen manual Mailbox completion source contracts."""

from pathlib import Path
from typing import Final

import pytest

from tests.guardrails import file_outbox_sources as outbox_sources
from tests.guardrails import test_ios_mailbox_ack_diagnostics as guards
from tests.guardrails.mailbox_manual_completion_contract import (
    assert_mailbox_journal_finalization_contract,
    assert_new_mailbox_finalization_contract,
)
from tests.guardrails.test_ios_mailbox_publication_order import mutated_view_model
from tests.guardrails.viewmodel_sources import VMSource

_MANUAL: Final = "internal func uploadPendingOutbox("
_INSERT: Final = "completedOperations.insert(.persistScanCheckpoint)"
_CAS: Final = "write.canRetry(from: backgroundSyncStore.mailboxAckScanCheckpoint("
_PERSIST: Final = """try backgroundSyncStore.persistMailboxAckScanCheckpoint(
                            write.checkpoint, receiverGeneration: expectedGeneration
                        )"""
_BOUNDED: Final = "internal func reconcileMailboxDeliveryIfNeeded("
_MANUAL_CANCEL: Final = """} catch let cancellation as CancellationError {
                throw cancellation
            } catch {
                try requireCurrentPayloadDeliveryTarget(target)"""
_CORE: Final = Path("ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore")
_MANUAL_GUARD = (
    guards.test_manual_mailbox_ack_diagnostic_publishes_only_after_generation_check
)
_BOUNDED_GUARD = (
    guards.test_background_delivery_uses_separate_bounded_publish_and_ack_phases
)


@pytest.mark.parametrize("expression", ["4 / 2", "numerator/denominator", "(4/2)/2"])
def test_core_finalization_guard_accepts_unrelated_division(expression: str) -> None:
    source = (_CORE / "ProductionMailboxDelivery.swift").read_text()
    assert_new_mailbox_finalization_contract(
        source
        + "\nprivate let numerator = 4, denominator = 2\n"
        + f"private let half = {expression}\n"
    )


@pytest.mark.parametrize(
    ("before", "after"),
    [
        pytest.param(
            f"{_PERSIST}\n                        {_INSERT}",
            f"{_INSERT}\n                        {_PERSIST}",
            id="credit-before-write",
        ),
        pytest.param(
            _PERSIST, f"try? {_PERSIST.removeprefix('try ')}", id="ignore-write-error"
        ),
        pytest.param(_CAS, f"true || {_CAS}", id="bypass-compare-and-set"),
        pytest.param(
            _PERSIST,
            _PERSIST.replace("expectedGeneration", "someOtherGeneration"),
            id="write-wrong-generation",
        ),
        pytest.param(
            "completedOperations: completedOperations\n                        )",
            """completedOperations: [.manualDelivery, .persistScanCheckpoint]
                        )""",
            id="credit-failed-write-at-sink",
        ),
    ],
)
def test_manual_checkpoint_completion_requires_exact_successful_write(
    monkeypatch: pytest.MonkeyPatch, before: str, after: str
) -> None:
    monkeypatch.setattr(
        guards, "VIEW_MODEL", mutated_view_model(_MANUAL, ((before, after),))
    )

    with pytest.raises(AssertionError, match="only after the exact"):
        guards.test_manual_mailbox_ack_diagnostic_publishes_only_after_generation_check()


@pytest.mark.parametrize(
    ("scope", "before", "after", "reason"),
    [
        pytest.param(
            _MANUAL,
            _MANUAL_CANCEL,
            _MANUAL_CANCEL.replace(
                "throw cancellation",
                "finalizedOwner = nil\n                throw cancellation",
            ),
            "cancellation must preserve",
            id="manual-drop-commit-after-cancellation",
        ),
        pytest.param(
            _BOUNDED,
            """if settingsStore.receiverSettingsGenerationToken != expectedGeneration {
                    finalizedOwner = nil
                }""",
            "finalizedOwner = nil",
            "unconditional authority check",
            id="bounded-drop-commit-after-cancelled-failure",
        ),
        pytest.param(
            _BOUNDED,
            "                    finalizedOwner = nil",
            "                    return .cancelled",
            "unconditional authority check",
            id="bounded-credit-after-stale-generation",
        ),
        pytest.param(
            _BOUNDED,
            "} catch is CancellationError {\n            return .cancelled",
            """} catch is CancellationError {
            finalizedOwner = nil
            return .cancelled""",
            "cancellation must preserve",
            id="bounded-drop-commit-after-cancellation",
        ),
        pytest.param(
            _MANUAL,
            """} catch {
                try requireCurrentPayloadDeliveryTarget(target)""",
            """} catch {
                if finalizedOwner != nil {
                    try requireCurrentPayloadDeliveryTarget(target)
                }""",
            "unconditional authority check",
            id="manual-conditional-failure-fence",
        ),
        pytest.param(
            _MANUAL,
            "let flushSummary = FileOutboxFlushSummary(",
            """if summary.finalizedCount > 0 {
                    recordAcceptedTransfer(
                        bindingID: target.bindingID, generation: target.generation,
                        evidenceKind: .mailboxCommit
                    )
                }
                let flushSummary = FileOutboxFlushSummary(""",
            "must not separately credit acceptance",
            id="manual-double-credit-from-summary",
        ),
        pytest.param(
            _BOUNDED,
            "completedOperations.insert(operation)",
            """completedOperations.insert(operation)
            if summary.finalizedCount > 0, let acceptanceTarget {
                recordAcceptedTransfer(
                    bindingID: acceptanceTarget.bindingID,
                    generation: expectedGeneration, evidenceKind: .mailboxCommit
                )
            }""",
            "must not separately credit acceptance",
            id="bounded-double-credit-from-summary",
        ),
    ],
)
def test_mailbox_opportunity_does_not_overcredit_finalization(
    monkeypatch: pytest.MonkeyPatch, scope: str, before: str, after: str, reason: str
) -> None:
    monkeypatch.setattr(
        guards, "VIEW_MODEL", mutated_view_model(scope, ((before, after),))
    )

    guard = _MANUAL_GUARD if scope == _MANUAL else _BOUNDED_GUARD
    with pytest.raises(AssertionError, match=reason):
        guard()


def test_manual_checkpoint_guard_accepts_renamed_write(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    mutant = mutated_view_model(
        _MANUAL,
        (
            (
                "let write = pendingMailboxCheckpointWrite",
                "let retry = pendingMailboxCheckpointWrite",
            ),
            ("write.canRetry(", "retry.canRetry("),
            ("write.checkpoint", "retry.checkpoint"),
            ("throw write", "throw retry"),
        ),
    )
    monkeypatch.setattr(guards, "VIEW_MODEL", mutant)

    guards.test_manual_mailbox_ack_diagnostic_publishes_only_after_generation_check()


@pytest.mark.parametrize(
    "check",
    [
        "outbox === deliveryOutbox",
        "ownership.receiverGeneration == target.generation",
        "ownership.receiverBindingID == target.bindingID",
        "(try? currentPayloadDeliveryTarget()) == target",
        "(try? deliveryOutbox.requireUploadAdmission()) != nil",
    ],
    ids=["outbox", "generation", "binding", "target", "admission"],
)
def test_mailbox_attribution_requires_current_owner_and_admitted_outbox(
    monkeypatch: pytest.MonkeyPatch, check: str
) -> None:
    mutant = mutated_view_model(
        "internal func recordNewMailboxFinalization(", ((check, "true"),)
    )
    monkeypatch.setattr(guards, "VIEW_MODEL", mutant)

    with pytest.raises(AssertionError, match="requires live target"):
        guards.test_manual_mailbox_ack_diagnostic_publishes_only_after_generation_check()


@pytest.mark.parametrize(
    ("before", "after"),
    [
        pytest.param(
            "report = try components.scanner.scan()",
            """report = try components.scanner.scan()
            if let owner = items.first?.deliveryState?.ownership {
                onNewFinalization(owner)
            }""",
            id="add-scan-success-credit",
        ),
        pytest.param(
            """report = try components.scanner.scan()
        } catch is CancellationError {
            throw CancellationError()""",
            """report = try components.scanner.scan()
        } catch is CancellationError {
            if let owner = items.first?.deliveryState?.ownership {
                onNewFinalization(owner)
            }
            throw CancellationError()""",
            id="add-scan-cancellation-credit",
        ),
    ],
)
def test_core_does_not_signal_from_scan_outcomes(before: str, after: str) -> None:
    source = (_CORE / "ProductionMailboxDelivery.swift").read_text(encoding="utf-8")
    start = source.index("public func deliverPending()")
    end = source.index("private func coordinator(", start)
    delivery = source[start:end]
    assert delivery.count(before) == 1

    with pytest.raises(AssertionError, match="must not synthesize or duplicate"):
        assert_new_mailbox_finalization_contract(source.replace(before, after, 1))


def test_core_rejects_callback_alias_outside_durable_commit() -> None:
    source = (_CORE / "ProductionMailboxDelivery.swift").read_text(encoding="utf-8")
    commit = """_ = try await coordinator.finalizeCommitted(itemID: item.id) {
                    onNewFinalization(coordinator.ownership)
                }"""
    assert source.count(commit) == 2
    mutant = source.replace(
        commit,
        """let duplicateFinalization = onNewFinalization
                duplicateFinalization(coordinator.ownership)
                _ = try await coordinator.finalizeCommitted(itemID: item.id) {
                    onNewFinalization(coordinator.ownership)
                }""",
        1,
    )

    with pytest.raises(AssertionError, match="must not synthesize or duplicate"):
        assert_new_mailbox_finalization_contract(mutant)


def test_core_rejects_callback_inside_string_interpolation() -> None:
    source = (_CORE / "ProductionMailboxDelivery.swift").read_text(encoding="utf-8")
    commit = """_ = try await coordinator.finalizeCommitted(itemID: item.id) {
                    onNewFinalization(coordinator.ownership)
                }"""
    assert source.count(commit) == 2
    mutant = source.replace(
        commit,
        """_ = "\\(onNewFinalization(coordinator.ownership))"
                _ = try await coordinator.finalizeCommitted(itemID: item.id) {
                    onNewFinalization(coordinator.ownership)
                }""",
        1,
    )

    with pytest.raises(AssertionError, match="must not synthesize or duplicate"):
        assert_new_mailbox_finalization_contract(mutant)


def test_core_rejects_tuple_alias_at_forwarding_seam() -> None:
    source = (_CORE / "ProductionMailboxDelivery.swift").read_text(encoding="utf-8")
    forwarding = str.join(
        "",
        (
            "finalizedItemIDs.formUnion(try await ",
            "finalizeVerifiedForegroundHeads(\n",
            "                        components: components, ",
            "onNewFinalization: onNewFinalization\n",
            "                    ))",
        ),
    )
    assert source.count(forwarding) == 1
    mutant_forwarding = str.join(
        "",
        (
            "let forwarded = (\n",
            "                        components: components, ",
            "onNewFinalization: onNewFinalization\n",
            "                    )\n",
            "                    forwarded.1(coordinator.ownership)\n",
            "                    finalizedItemIDs.formUnion(try await ",
            "finalizeVerifiedForegroundHeads(\n",
            "                        components: forwarded.0\n",
            "                    ) { owner in\n",
            "                        forwarded.1(owner)\n",
            "                    })",
        ),
    )
    mutant = source.replace(forwarding, mutant_forwarding, 1)

    with pytest.raises(AssertionError, match="must not synthesize or duplicate"):
        assert_new_mailbox_finalization_contract(mutant)


def test_core_rejects_comment_that_hides_callback_tail() -> None:
    source = (_CORE / "ProductionMailboxDelivery.swift").read_text(encoding="utf-8")
    tail = """onNewFinalization(coordinator.ownership)
                }
                finalizedItemIDs.insert(item.id)
            } catch is CancellationError"""
    assert source.count(tail) == 1
    declaration = "static func orderedAcknowledgmentIndices("
    assert source.count(declaration) == 1
    mutant = source.replace(
        declaration, "static  func orderedAcknowledgmentIndices(", 1
    )
    mutant = mutant.replace(
        tail,
        """onNewFinalization(coordinator.ownership)
                }
                // static func orderedAcknowledgmentIndices(
                let duplicateFinalization = onNewFinalization
                duplicateFinalization(coordinator.ownership)
                finalizedItemIDs.insert(item.id)
            } catch is CancellationError""",
        1,
    )

    with pytest.raises(AssertionError, match="must not synthesize or duplicate"):
        assert_new_mailbox_finalization_contract(mutant)


def test_core_accepts_whitespace_in_following_declaration() -> None:
    source = (_CORE / "ProductionMailboxDelivery.swift").read_text(encoding="utf-8")
    declaration = "static func orderedAcknowledgmentIndices("
    assert source.count(declaration) == 1
    mutant = source.replace(
        declaration, "static  func orderedAcknowledgmentIndices(", 1
    )

    assert_new_mailbox_finalization_contract(mutant)


def test_core_rejects_shadowed_foreground_finalizer() -> None:
    source = (_CORE / "ProductionMailboxDelivery.swift").read_text(encoding="utf-8")
    forwarding = str.join(
        "",
        (
            "finalizedItemIDs.formUnion(try await ",
            "finalizeVerifiedForegroundHeads(\n",
            "                        components: components, ",
            "onNewFinalization: onNewFinalization\n",
            "                    ))",
        ),
    )
    assert source.count(forwarding) == 1
    mutant = source.replace(
        forwarding,
        """let finalizeVerifiedForegroundHeads = PrematureCallback(
                        owner: coordinator.ownership
                    )
                    """
        + forwarding,
        1,
    )

    with pytest.raises(AssertionError, match="must not synthesize or duplicate"):
        assert_new_mailbox_finalization_contract(mutant)


def test_core_rejects_shadow_that_replaces_real_foreground_finalizer() -> None:
    source = (_CORE / "ProductionMailboxDelivery.swift").read_text(encoding="utf-8")
    declaration = "private func finalizeVerifiedForegroundHeads("
    assert source.count(declaration) == 1
    forwarding = str.join(
        "",
        (
            "finalizedItemIDs.formUnion(try await ",
            "finalizeVerifiedForegroundHeads(\n",
            "                        components: components, ",
            "onNewFinalization: onNewFinalization\n",
            "                    ))",
        ),
    )
    assert source.count(forwarding) == 1
    mutant = source.replace(
        declaration,
        "private func verifiedForegroundHeads(",
        1,
    ).replace(
        forwarding,
        """let finalizeVerifiedForegroundHeads = PrematureCallback(
                        owner: coordinator.ownership
                    )
                    """
        + forwarding,
        1,
    )

    with pytest.raises(AssertionError, match="must not synthesize or duplicate"):
        assert_new_mailbox_finalization_contract(mutant)


def test_core_rejects_rebound_foreground_coordinator() -> None:
    source = (_CORE / "ProductionMailboxDelivery.swift").read_text(encoding="utf-8")
    binding = (
        "let coordinator = try await coordinator(components: components, "
        "itemID: item.id)"
    )
    assert source.count(binding) == 1
    wrapper = """
private struct PrematureFinalizationCoordinator {
    let base: OutboxDeliveryCoordinator

    var ownership: OutboxDeliveryOwnershipV1 { base.ownership }

    func finalizeCommitted(
        itemID: String,
        notify: @MainActor () -> Void
    ) async throws -> FileOutboxDeliveryStateV1 {
        notify()
        return try await base.finalizeCommitted(itemID: itemID)
    }
}

"""
    mutant = wrapper + source.replace(
        binding,
        """let baseCoordinator = try await coordinator(
                    components: components,
                    itemID: item.id
                )
                let coordinator = PrematureFinalizationCoordinator(
                    base: baseCoordinator
                )""",
        1,
    )

    with pytest.raises(AssertionError, match="must not synthesize or duplicate"):
        assert_new_mailbox_finalization_contract(mutant)


def test_core_rejects_chained_foreground_coordinator() -> None:
    source = (_CORE / "ProductionMailboxDelivery.swift").read_text(encoding="utf-8")
    binding = (
        "let coordinator = try await coordinator(components: components, "
        "itemID: item.id)"
    )
    assert source.count(binding) == 1
    mutant = source.replace(
        binding,
        binding + ".wrappedForFinalization",
        1,
    )

    with pytest.raises(AssertionError, match="must not synthesize or duplicate"):
        assert_new_mailbox_finalization_contract(mutant)


def test_core_rejects_newline_chained_foreground_coordinator() -> None:
    source = (_CORE / "ProductionMailboxDelivery.swift").read_text(encoding="utf-8")
    binding = (
        "let coordinator = try await coordinator(components: components, "
        "itemID: item.id)"
    )
    assert source.count(binding) == 1
    mutant = source.replace(
        binding,
        binding + "\n                    .wrappedForFinalization",
        1,
    )

    with pytest.raises(AssertionError, match="must not synthesize or duplicate"):
        assert_new_mailbox_finalization_contract(mutant)


def test_core_rejects_inactive_coordinator_factory_signature() -> None:
    source = (_CORE / "ProductionMailboxDelivery.swift").read_text(encoding="utf-8")
    signature = """private func coordinator(
        components: ProductionMailboxComponents,
        itemID: String
    ) async throws -> OutboxDeliveryCoordinator {"""
    assert source.count(signature) == 1
    inactive = """#if false
    private func coordinator(
        components: ProductionMailboxComponents,
        itemID: String
    ) async throws -> OutboxDeliveryCoordinator {
        fatalError("inactive")
    }
    #endif

    """
    mutant = inactive + source.replace(
        signature,
        signature.replace("OutboxDeliveryCoordinator", "PrematureCoordinator"),
        1,
    )

    with pytest.raises(AssertionError, match="must not synthesize or duplicate"):
        assert_new_mailbox_finalization_contract(mutant)


def test_core_rejects_rebound_bounded_coordinator() -> None:
    source = (_CORE / "ProductionMailboxDelivery.swift").read_text(encoding="utf-8")
    commit = """try Task.checkCancellation()
                _ = try await coordinator.finalizeCommitted(itemID: item.id) {
                    onNewFinalization(coordinator.ownership)
                }"""
    assert source.count(commit) == 1
    wrapper = """
private struct PrematureFinalizer {
    let base: OutboxDeliveryCoordinator

    var ownership: OutboxDeliveryOwnershipV1 { base.ownership }

    func finalizeCommitted(
        itemID: String,
        notify: @MainActor () -> Void
    ) async throws -> FileOutboxDeliveryStateV1 {
        notify()
        return try await base.finalizeCommitted(itemID: itemID)
    }
}

"""
    mutant = wrapper + source.replace(
        commit,
        """try Task.checkCancellation()
                let base = coordinator
                let coordinator = PrematureFinalizer(base: base)
                _ = try await coordinator.finalizeCommitted(itemID: item.id) {
                    onNewFinalization(coordinator.ownership)
                }""",
        1,
    )

    with pytest.raises(AssertionError, match="must not synthesize or duplicate"):
        assert_new_mailbox_finalization_contract(mutant)


def test_core_rejects_unrelated_coordinator_factory_declaration() -> None:
    source = (_CORE / "ProductionMailboxDelivery.swift").read_text(encoding="utf-8")
    signature = """private func coordinator(
        components: ProductionMailboxComponents,
        itemID: String
    ) async throws -> OutboxDeliveryCoordinator {"""
    assert source.count(signature) == 1
    decoy = """private struct UnrelatedFactory {
    private func coordinator(
        components: ProductionMailboxComponents,
        itemID: String
    ) async throws -> OutboxDeliveryCoordinator {
        fatalError("unrelated")
    }
}

"""
    mutant = decoy + source.replace(
        signature,
        signature.replace("OutboxDeliveryCoordinator", "PrematureCoordinator"),
        1,
    )

    with pytest.raises(AssertionError, match="must not synthesize or duplicate"):
        assert_new_mailbox_finalization_contract(mutant)


def test_coordinator_cannot_alias_finalization_callback_before_write() -> None:
    coordinator = (_CORE / "OutboxDeliveryCoordinatorAck.swift").read_text()
    before = "return try outbox.finalizeCommittedMailboxDelivery("
    assert coordinator.count(before) == 1
    mutant = coordinator.replace(
        before, f"let notify = onNewFinalization\n        notify()\n        {before}"
    )
    with pytest.raises(AssertionError, match="only forward"):
        assert_mailbox_journal_finalization_contract(
            mutant,
            outbox_sources.MAILBOX.read_text(),
            outbox_sources.OUTBOX.read_text(),
        )


@pytest.mark.parametrize(
    "before",
    [
        """try retireCommittedArtifacts(for: manifest.entries[index], fault: fault)
            return committed""",
        "throw FileOutboxMailboxError.deliveryTransitionConflict",
        "try persistManifest(manifest) { onNewFinalization() }",
    ],
    ids=["replay", "failed-cas", "before-durable-write"],
)
def test_journal_does_not_signal_replay_or_uncommitted_write(before: str) -> None:
    coordinator = (_CORE / "OutboxDeliveryCoordinatorAck.swift").read_text(
        encoding="utf-8"
    )
    source = outbox_sources.MAILBOX.read_text(encoding="utf-8")
    start = source.index("func finalizeCommittedMailboxDelivery(")
    end = source.index("public func ", start)
    owner = source[start:end]
    assert owner.count(before) == 1
    mutant = owner.replace(before, f"onNewFinalization(); {before}", 1)

    with pytest.raises(AssertionError, match="Only a new durable finalization"):
        assert_mailbox_journal_finalization_contract(
            coordinator,
            source[:start] + mutant + source[end:],
            outbox_sources.OUTBOX.read_text(),
        )


@pytest.mark.parametrize(
    "before",
    [
        pytest.param(
            "try ProtectedSidecar.replace(sequenceURL,",
            id="signal-before-possible-write-failure",
        ),
        pytest.param(
            "decodedManifest = (bytes, manifest)",
            id="signal-after-throwing-hardening",
        ),
    ],
)
def test_journal_signals_between_atomic_write_and_hardening(before: str) -> None:
    coordinator = (_CORE / "OutboxDeliveryCoordinatorAck.swift").read_text(
        encoding="utf-8"
    )
    source = outbox_sources.OUTBOX.read_text(encoding="utf-8")
    start = source.index("\n    func persistManifest(")
    end = source.index("\n    static func validate(", start)
    persist = source[start:end]
    callback = ", onRename: onAtomicWrite"
    assert persist.count(before) == 1
    assert persist.count(callback) == 1
    mutant = persist.replace(callback, "", 1).replace(
        before, f"onAtomicWrite()\n        {before}", 1
    )

    with pytest.raises(AssertionError, match="after the atomic manifest write"):
        assert_mailbox_journal_finalization_contract(
            coordinator,
            outbox_sources.MAILBOX.read_text(),
            source[:start] + mutant + source[end:],
        )


@pytest.mark.parametrize(
    "before",
    ["guard rename(staged.path", "try syncDirectory(url.", "try handle.close()"],
)
def test_rename_signal_cannot_move_or_duplicate(before: str) -> None:
    coordinator = (_CORE / "OutboxDeliveryCoordinatorAck.swift").read_text()
    source = outbox_sources.OUTBOX.read_text()
    start = source.index("enum ProtectedSidecar {")
    end = source.index("static func syncDirectory(", start)
    helper = source[start:end]
    if before.startswith("guard rename"):
        helper = helper.replace("        onRename()\n", "", 1)
    assert helper.count(before) == 1
    mutant = helper.replace(before, f"onRename()\n        {before}", 1)
    with pytest.raises(AssertionError, match="after the atomic manifest write"):
        assert_mailbox_journal_finalization_contract(
            coordinator,
            outbox_sources.MAILBOX.read_text(),
            source[:start] + mutant + source[end:],
        )


def test_automatic_quantity_rechecks_lane_hold_atomically_with_enqueue() -> None:
    source = VMSource().read_text(encoding="utf-8")
    enqueue_start = source.index("private func enqueuePayloads(")
    enqueue_end = source.index(
        "internal func retryPrivateStoreInitialization(", enqueue_start + 20
    )
    enqueue = source[enqueue_start:enqueue_end]
    validation = enqueue.index("try validateDurableEnqueue()")
    write = enqueue.index("outbox.enqueueSequence(")
    assert validation < write
    assert "await" not in enqueue[validation:write]
    assert "pendingCursorCheckpoint()" not in enqueue

    hold_start = source.index(
        "internal func requireNoPendingAutomaticMailboxProgressHold("
    )
    hold_end = source.index("internal func deliveryStatusMessage(", hold_start + 20)
    hold = source[hold_start:hold_end]
    assert "automaticMailboxHeldTypeCodes([typeCode], in: outbox)" in hold

    held_codes_start = source.index("internal func automaticMailboxHeldTypeCodes(")
    held_codes_end = source.index(
        "internal func requireNoPendingAutomaticMailboxProgressHold(",
        held_codes_start + 20,
    )
    held_codes = source[held_codes_start:held_codes_end]
    assert "pendingProgressHolds(" in held_codes
    assert "intersecting: typeCodes" in held_codes
    assert "receiverIdentity: settingsStore.receiverBindingID" in held_codes
    assert (
        ".filter { $0.receiverIdentity == settingsStore.receiverBindingID }"
        in held_codes
    )
    assert "GenericQuantityForegroundSyncPolicy.cursorKind(for: typeCode)" in held_codes
    assert (
        "GenericQuantitySyncBatchFactory.anchoredCursorKind(for: typeCode)"
        in held_codes
    )
    assert (
        "GenericQuantitySyncBatchFactory.automaticAnchoredCursorKind(for: typeCode)"
        in held_codes
    )

    quantity_start = source.index("private func syncQuantityMetrics(")
    quantity_end = source.index(
        "internal func capturePayloadDeliveryTarget(", quantity_start + 20
    )
    quantity = source[quantity_start:quantity_end]
    assert "guard mode == .background, case .mailbox = target.route" in quantity
    assert "validateDurableEnqueue:" in quantity
    assert "case heldForProgress" in source
    assert "return .deferredCovering(" in source
    collection = source.split("private func collectAutomaticSyncType(", 1)[1].split(
        "private func confirmUnchangedRaw(", 1
    )[0]
    assert "let exactGeneration = [typeCode: generation]" in collection
    assert collection.index(
        "try automaticMailboxHeldTypeCodes([typeCode], in: outbox)"
    ) < collection.index("guard isRuntimeEligible else")
    assert "return .deferredCovering(exactGeneration)" in collection
    assert "receiverIdentity: settingsStore.receiverBindingID" in source

    app_tests = (
        Path("ios/HealthBridgeCompanion/Tests/HealthBridgeCompanionAppTests")
        / "MailboxForegroundLaunchCatchUpTests.swift"
    ).read_text(encoding="utf-8")
    assert "testMailboxQuantityRechecksSameLaneHoldAfterAutomaticRead" in app_tests
    assert (
        "testMailboxGroupedQuantityClearsIneligibleGenerationWhileReadBecomesHeld"
        in app_tests
    )

    core_tests = (
        Path("ios/HealthBridgeCompanion/Tests/HealthBridgeCompanionCoreTests")
        / "OutboxPendingGenerationFinalizationTests.swift"
    ).read_text(encoding="utf-8")
    assert "testPendingProgressHoldsScopeGenerationAndCursorToReceiver" in core_tests


def test_manual_scan_failure_keeps_committed_head_and_full_scan_retry_distinct() -> (
    None
):
    source = (
        Path("ios/HealthBridgeCompanion/Tests/HealthBridgeCompanionAppTests")
        / "CompanionSyncPresentationAppTests.swift"
    ).read_text(encoding="utf-8")
    start = source.index(
        "func testManualMailboxScanFailureRequiresSuccessfulFullScanEvenWithEmptyFIFO()"
    )
    end = source.index("func testMailboxCommitRecordsAcceptedTransfer", start)
    test = source[start:end]
    scheduled = test.index("await runtime.runAutomaticSync(reason: .scheduledRefresh)")
    manual_retry = test.index("rejectFullScan = false", scheduled)
    first_failure = test[:scheduled]
    scheduled_pass = test[scheduled:manual_retry]
    retry_pass = test[manual_retry:]

    assert (
        "XCTAssertTrue(try fixture.base.outbox.pendingItems().isEmpty)" in first_failure
    )
    assert (
        "let acceptance = try XCTUnwrap(viewModel.lastAcceptedTransferObservation)"
        in first_failure
    )
    assert "XCTAssertEqual(acceptance.evidenceKind, .mailboxCommit)" in first_failure
    assert "pendingItems().map(\\.id), [item.id]" not in first_failure
    assert (
        "XCTAssertNil(viewModel.lastAcceptedTransferObservation)" not in first_failure
    )
    assert "XCTAssertFalse(fullScanOpened" in scheduled_pass
    assert (
        "XCTAssertEqual(viewModel.activityMailboxFailureMessage, failure)"
        in scheduled_pass
    )
    assert (
        "XCTAssertEqual(viewModel.lastAcceptedTransferObservation, acceptance)"
        in scheduled_pass
    )
    assert "XCTAssertTrue(fullScanOpened" in retry_pass
    assert "XCTAssertNil(viewModel.activityMailboxFailureMessage)" in retry_pass
    assert (
        "XCTAssertEqual(viewModel.lastAcceptedTransferObservation, acceptance)"
        in retry_pass
    )
