import re
from pathlib import Path

from tests.guardrails.mailbox_diagnostic_visibility_guard import (
    assert_mailbox_failure_message,
    assert_mailbox_failure_projection,
    assert_mailbox_summary_visibility,
)
from tests.guardrails.mailbox_manual_completion_contract import (
    assert_bounded_mailbox_checkpoint_completion,
    assert_live_mailbox_finalization_attribution,
    assert_mailbox_journal_finalization_contract,
    assert_manual_mailbox_checkpoint_completion,
    assert_new_mailbox_finalization_contract,
    assert_single_mailbox_finalization_observation,
)
from tests.guardrails.mailbox_publication_effect_contract import (
    MailboxLane,
    swift_tokens,
)
from tests.guardrails.mailbox_publication_guard import (
    CONNECTION_FENCE,
    TARGET_FENCE,
    SwiftLexer,
    assert_failed_mailbox_publication,
    assert_successful_mailbox_publication,
)

VIEW_MODEL = Path("ios/HealthBridgeCompanion/App/HealthBridgeCompanionViewModel.swift")
APP = Path("ios/HealthBridgeCompanion/App/HealthBridgeCompanionApp.swift")
AUTOMATIC_SYNC_RUNTIME = Path(
    "ios/HealthBridgeCompanion/App/AutomaticSyncRuntime.swift"
)
BACKGROUND_SYNC = Path(
    "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/BackgroundSync.swift"
)


def _region(source: str, start: str, end: str) -> str:
    begin = source.index(start)
    return source[begin : source.index(end, begin + len(start))]


def _assert_scene_launch_forwarding(app: str) -> None:
    startup = app[app.index(".task {") : app.index(".onChange(of: scenePhase)")]
    active_start = app.index("if newPhase == .active")
    foreground = app[active_start : app.index("} else {", active_start)]

    assert startup.index("await applicationRuntime.bootstrap()") < startup.index(
        "applicationRuntime.runForegroundCatchUpIfNeeded()"
    )
    assert foreground.index("await applicationRuntime.bootstrap()") < foreground.index(
        "applicationRuntime.runForegroundCatchUpIfNeeded()"
    )
    active_guard = "guard !Task.isCancelled, scenePhase == .active else { return }"
    assert all(active_guard in block for block in (startup, foreground))
    for block in (startup, foreground):
        assert (
            block.index("await applicationRuntime.bootstrap()")
            < block.index(active_guard)
            < block.index("applicationRuntime.runForegroundCatchUpIfNeeded()")
        )
    assert "await viewModel.bootstrap()" in _region(
        app, "func bootstrap() async", "func runForegroundCatchUpIfNeeded()"
    )
    assert "automaticSyncRuntime.runForegroundCatchUpIfNeeded()" in _region(
        app, "func runForegroundCatchUpIfNeeded()", "func noteSceneLeftActive()"
    )
    app_initializer = _region(app, "    init(", "func prepareForBackgroundLaunch()")
    assert (
        "viewModel.installAutomaticSyncRuntime(automaticSyncRuntime)" in app_initializer
    )


def _assert_foreground_runtime_admission(runtime: str) -> None:
    generic_start = runtime.index("func runForegroundCatchUpIfNeeded()")
    generic = runtime[
        generic_start : runtime.index("func noteSceneLeftActive()", generic_start)
    ]
    assert "usesMailboxTransport" not in generic
    assert "runForegroundMailboxReconciliationIfNeeded" not in generic
    assert "guard !opportunityWasConsumed else { return }" in generic
    admission = re.search(
        str.join(
            "",
            (
                r"guard viewModel\.automaticSyncShouldRunForegroundCatchUp\(\s*",
                r"opportunityWasConsumed: opportunityWasConsumed\s*\),\s*",
                r"foregroundCatchUpTask == nil else \{\s*return\s*\}",
            ),
        ),
        generic,
    )
    assert admission is not None
    assert re.fullmatch(
        str.join(
            "",
            (
                r"func runForegroundCatchUpIfNeeded\(\) \{\s*",
                r"let opportunityWasConsumed = foregroundOpportunityConsumed\s*",
                r"guard !opportunityWasConsumed else \{ return \}\s*",
                r"reconcileRegistrations\(\)\s*",
            ),
        ),
        generic[: admission.start()],
    )
    consume = generic.index("foregroundOpportunityConsumed = true")
    owner = generic.index("foregroundCatchUpTask = Task { @MainActor [weak self] in")
    assert admission.end() < consume < owner
    assert not generic[admission.end() : consume].strip()
    assert generic[consume:owner].strip() == "foregroundOpportunityConsumed = true"
    assert generic.count("foregroundOpportunityConsumed = true") == 1
    assert "engine.requestRun(reason: .launchCatchUp)" in generic
    assert re.fullmatch(
        str.join(
            "",
            (
                r"foregroundCatchUpTask = Task \{ @MainActor \[weak self\] in\s*",
                r"guard let self else \{ return \}\s*",
                r"self\.viewModel\.publishAutomaticSyncForegroundCatchUpStarted\(",
                r"\)\s*",
                r"try\? await self\.engine\.requestRun\(reason: \.launchCatchUp\)",
                r"\s*",
                r"self\.foregroundCatchUpTask = nil\s*\}\s*\}\s*",
            ),
        ),
        generic[owner:],
    )


def _assert_bootstrap_readiness(source: str, runtime: str) -> None:
    prerequisites = _region(
        source,
        "func automaticSyncShouldRunForegroundCatchUp(",
        "func installAutomaticSyncRuntime(",
    )
    assert re.fullmatch(
        str.join(
            "",
            (
                r"func automaticSyncShouldRunForegroundCatchUp\(\s*",
                r"opportunityWasConsumed: Bool\s*\) -> Bool \{\s*",
                r"let prerequisitesAreReady = !Task\.isCancelled\s*",
                r"&& terminalPayloadActionAdmissionIsOpen\s*&& automaticSyncReady",
                r"\s*",
                r"&& backgroundSyncEnabled\s*&& canSendConnectionTest\s*",
                r"guard prerequisitesAreReady else \{ return false \}\s*",
                r"return AutomaticSyncTriggerPolicy\.admitsForegroundLaunchReconci",
                r"liation\(\s*",
                r"prerequisitesAreReady: true,\s*",
                r"opportunityWasConsumed: opportunityWasConsumed\s*\)\s*\}\s*",
            ),
        ),
        prerequisites,
    )
    bootstrap = _region(
        source,
        "private func performBootstrap()",
        "private func recoverPendingOutboxClearIfNeeded()",
    )
    assert bootstrap.index("bootstrapCompleted = true") < bootstrap.index(
        "activateAutomaticSyncIfReady()"
    )
    activate_forwarding = _region(
        source, "private func activateAutomaticSyncIfReady(", "private func "
    )
    assert (
        "automaticSyncRuntime?.activateIfReady(scheduleOutbox: scheduleOutbox)"
        in activate_forwarding
    )
    activation = _region(runtime, "func activateIfReady(", "func stopAdmission()")
    ready_guard = "guard viewModel.automaticSyncRuntimeIsReady else { return }"
    assert activation.index(ready_guard) < activation.index(
        "runForegroundCatchUpIfNeeded()"
    )
    assert "guard !hasActivatedReadyWork else { return }" in activation


def _assert_shared_engine_ack_backpressure(
    source: str, runtime: str, background_sync: str
) -> None:
    engine = _region(
        runtime, "private lazy var engine = AutomaticSyncEngine(", "    init(viewModel:"
    )
    assert "return await viewModel.processAutomaticSyncType(" in engine
    assert "let diagnostic = await viewModel.performAutomaticSyncOpportunity(" in engine
    assert "self?.beginOwner(cancelOwner: cancelOwner)" in engine
    opportunity = _region(
        source,
        "func performAutomaticSyncOpportunity(",
        "private func ownBackgroundRefreshOpportunity(",
    )
    assert "return await ownBackgroundRefreshOpportunity(" in opportunity
    assert "reason: opportunity.reason" in opportunity
    work = _region(
        source,
        "private func performBackgroundRefreshWork(",
        "private func noteAutomaticSyncQueryStarted(",
    )
    before_payload = work.index(
        "await reconcileMailboxDeliveryIfNeeded(at: .beforePayloadGeneration)"
    )
    process_pending = work.index(
        "processedAllPending = try await processPendingTypes()"
    )
    after_enqueue = work.index(
        "await reconcileMailboxDeliveryIfNeeded(at: .afterDurableEnqueue)"
    )
    assert before_payload < process_pending < after_enqueue
    assert (
        "try requireCurrentConnectionGeneration(expectedGeneration)"
        in work[before_payload:process_pending]
    )
    steps = _region(
        source,
        "private func processAutomaticStepRepresentations(",
        "private func automaticStepReadFailureResult(",
    )
    raw_read = steps.index(
        "let raw = await performRecentStepCounts(executionMode: .automatic)"
    )
    assert (
        steps.index("let flushed = try await flushAutomaticPendingOutbox()") < raw_read
    )
    automatic_flush = _region(
        source,
        "private func flushAutomaticPendingOutbox(",
        "private func flushPendingOutbox(",
    )
    assert (
        "guard settingsStore.activeTransport == .directHTTP else {" in automatic_flush
    )
    assert automatic_flush.index(
        "return await flushPendingOutbox(executionMode: .automatic)"
    ) < (
        automatic_flush.index("return try await runWithExclusiveDirectOutboxTransfer(")
    )
    assert "await self.flushPendingOutbox(executionMode: .automatic)" in automatic_flush
    assert "viewModel.flushPendingOutbox(executionMode: .foreground)" in source
    assert re.search(
        str.join(
            "",
            (
                r"guard flushed, !statusIsError, trustedPendingOutboxCount\(\) == ",
                r"0 else \{\s*",
                r"return \.blocked\s*\}",
            ),
        ),
        steps[:raw_read],
    )
    daily_read = steps.index("let daily = await performDailyActivityAggregates(")
    assert re.search(
        str.join(
            "",
            (
                r"case \.queued\(_, let canProjectBehindRaw\):\s*",
                r"if mailbox \{ return \.payloadEnqueued \}\s*",
                r"guard automaticDirectPendingTypes != nil else ",
                r"\{ return \.blocked \}\s*",
                r"if !canProjectBehindRaw \|\| !canStartDirectRead \{\s*",
                r"automaticDirectRawStepsGeneration = pendingGeneration\s*",
                r"return deferAutomaticDirectTypes\(pendingGenerationRetirements\)",
                r"\s*\}",
            ),
        ),
        steps[raw_read:daily_read],
    )
    pending_result = _region(
        background_sync, "switch result.disposition {", "try Task.checkCancellation()"
    )
    assert re.search(r"case \.payloadEnqueued:\s*break", pending_result)
    assert re.search(r"case \.blocked:\s*return false", pending_result)


def _assert_retained_mailbox_reconciliation(source: str) -> None:
    mailbox_entry_start = source.index(
        "func runForegroundMailboxReconciliationIfNeeded()"
    )
    mailbox_entry_end = source.index("func noteSceneLeftActive()", mailbox_entry_start)
    helper_start = source.index("private func reconcileForegroundMailboxDelivery(")
    helper_end = source.index(
        "private func reconcileMailboxDeliveryIfNeeded(", helper_start
    )

    mailbox_entry = source[mailbox_entry_start:mailbox_entry_end]
    helper = source[helper_start:helper_end]

    assert "!Task.isCancelled" in mailbox_entry
    assert "settingsStore.activeTransport == .mailbox" in mailbox_entry
    assert "!foregroundMailboxOpportunityConsumed" in mailbox_entry
    assert "foregroundMailboxOpportunityConsumed = true" in mailbox_entry
    assert "reconcileForegroundMailboxDelivery(" in mailbox_entry
    assert "runBackgroundRefreshSync" not in mailbox_entry
    assert "syncRecentStepCounts" not in mailbox_entry
    assert "requestHealthPermissions" not in mailbox_entry

    bounded_phase = helper.index("reconcileMailboxDeliveryIfNeeded(")
    assert "deliverPending()" not in helper
    assert "runBackgroundRefreshSync" not in helper
    assert "syncRecentStepCounts" not in helper
    assert "requestHealthPermissions" not in helper
    assert "preparePrivateStorageForUploadAdmission" not in helper
    assert "publishPendingFIFOHeadWithOwnership()" not in helper
    assert "reconcilePendingFIFOHeadAcknowledgment(" not in helper

    cancellation_catch = helper.index("catch is CancellationError {")
    failure_catch = helper.index("} catch {", cancellation_catch)
    success = helper[:cancellation_catch]
    assert "await " in helper[:bounded_phase]
    assert_successful_mailbox_publication(
        success,
        CONNECTION_FENCE,
        "at: .beforePayloadGeneration",
        MailboxLane.FOREGROUND,
        publication_required=False,
    )
    assert helper[cancellation_catch:failure_catch].split("{", 1)[1].strip() == "return"
    failure = helper[failure_catch:]
    assert_failed_mailbox_publication(failure, CONNECTION_FENCE, stale_return="")
    assert re.search(
        r"\bbackgroundSyncStatus\s*=\s*publishMailboxDeliveryFailure\(\s*error\b",
        failure,
    )

    cancellation_start = source.index(
        "private func cancelAndAwaitForegroundPayloadTasks()"
    )
    cancellation_end = source.index(
        "private func drainTerminalBackgroundPayloadCancellation()", cancellation_start
    )
    cancellation = source[cancellation_start:cancellation_end]
    assert cancellation.index("catchUpTask?.cancel()") < cancellation.index(
        "await catchUpTask?.value"
    )


def test_mailbox_startup_and_foreground_use_shared_launch_catch_up() -> None:
    app = APP.read_text(encoding="utf-8")
    source = VIEW_MODEL.read_text(encoding="utf-8")
    runtime = AUTOMATIC_SYNC_RUNTIME.read_text(encoding="utf-8")
    background_sync = BACKGROUND_SYNC.read_text(encoding="utf-8")
    _assert_scene_launch_forwarding(app)
    _assert_foreground_runtime_admission(runtime)
    _assert_bootstrap_readiness(source, runtime)
    _assert_shared_engine_ack_backpressure(source, runtime, background_sync)
    _assert_retained_mailbox_reconciliation(source)


def test_foreground_mailbox_phase_is_admitted_once_per_active_scene() -> None:
    app = APP.read_text(encoding="utf-8")
    nonactive_start = app.index("} else {", app.index("if newPhase == .active"))
    nonactive_scene = app[
        nonactive_start : app.index(".backgroundTask(", nonactive_start)
    ]
    assert "applicationRuntime.noteSceneLeftActive()" in nonactive_scene
    assert "if newPhase == .background" in nonactive_scene

    source = VIEW_MODEL.read_text(encoding="utf-8")
    entry_start = source.index("func runForegroundMailboxReconciliationIfNeeded()")
    entry_end = source.index("func noteSceneLeftActive()", entry_start)
    entry = source[entry_start:entry_end]
    reset_start = entry_end
    reset_end = source.index(
        "private func reconcileForegroundMailboxDelivery(", reset_start
    )
    reset = source[reset_start:reset_end]

    assert "foregroundMailboxSceneIsActive = true" in entry
    assert "automaticSyncEnablePrerequisitesReady" in entry
    assert "backgroundSyncRequestedEnabled" in entry
    assert "canSendConnectionTest" not in entry
    assert "!foregroundMailboxOpportunityConsumed" in entry
    assert entry.index("foregroundMailboxOpportunityConsumed = true") < entry.index(
        "foregroundCatchUpTask = Task"
    )
    assert "foregroundMailboxSceneIsActive = false" in reset
    assert "foregroundMailboxOpportunityConsumed = false" in reset


def _assert_scoped_mailbox_summary(
    success: str, message: str, *, scheduler: bool = False
) -> None:
    success = SwiftLexer(success).views().structure
    calls = list(re.finditer(r"\bpublishMailboxDeliverySummary\s*\(", success))
    unchanged_ids = "".join(
        (
            rf"\s*{re.escape(message)}\s*,",
            r"\s*finalizedItemIDs:\s*summary\.finalizedItemIDs\s*,",
        )
    )
    assert calls, "Expected a Mailbox summary publication"
    for call in calls:
        args = success[call.end() :]
        ids = re.match(unchanged_ids, args)
        assert ids, (
            "Mailbox summary publication must carry the exact finalized item IDs"
        )
        if scheduler:
            operations = r"\[\s*\.publishFIFOHead\s*\]"
            hoist = re.search(
                rf"\blet\s+(\w+)\s*:\s*Set<MailboxDeliveryOperation>\s*=\s*await\s+MainActor\.run\s*\{{\s*{operations}\s*\}}",
                success[: call.start()],
            )
            if hoist and len(re.findall(rf"\b{hoist[1]}\b", success)) == 2:
                operations = rf"(?:{operations}|{hoist[1]})"
            assert re.match(
                rf"\s*completedOperations:\s*{operations}\s*\)", args[ids.end() :]
            ), "Mailbox summary must credit the exact completed operations"


def test_manual_mailbox_ack_diagnostic_publishes_only_after_generation_check() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    target_start = source.index("private func capturePayloadDeliveryTarget()")
    target_end = source.index("private struct PayloadDelivery {", target_start)
    target_helpers = source[target_start:target_end]
    capture = target_helpers[
        : target_helpers.index("private func requireCurrentPayloadDeliveryTarget(")
    ]
    validation = target_helpers[
        target_helpers.index("private func requireCurrentPayloadDeliveryTarget(") :
    ]
    assert "let generation = settingsStore.receiverSettingsGenerationToken" in capture
    capture_tokens = swift_tokens(SwiftLexer(capture).views().structure)
    assert (
        swift_tokens(
            "try Task.checkCancellation()\nreturn try currentPayloadDeliveryTarget()"
        )
        in capture_tokens
    )
    guard_and_result = swift_tokens("""
        guard connectionTerminalBarrier.allowsPostResponseMutation(
            capturedGeneration: generation,
            currentGeneration: settingsStore.receiverSettingsGenerationToken
        ), settingsStore.receiverBindingID == bindingID else {
            throw CancellationError()
        }
        return PayloadDeliveryTarget(
            route: route, generation: generation, bindingID: bindingID
        )
    """)
    assert guard_and_result in capture_tokens
    assert (
        "record.localScope.generation == settingsStore.receiverSettingsGeneration"
        in capture
    )
    assert "record.localScope.bindingID == bindingID" in capture
    assert "identity.opaqueBinding == bindingID" in capture
    assert "try requireCurrentConnectionGeneration(target.generation)" in validation
    assert "try capturePayloadDeliveryTarget() == target" in validation

    helper_start = source.index("private func uploadPendingOutbox(")
    helper_end = source.index(
        "private func makeProductionMailboxDelivery()", helper_start
    )
    helper = source[helper_start:helper_end]
    mailbox_start = helper.index("if target.route == .mailbox")
    assert re.search(
        r"\blet\s+expectedGeneration\s*=\s*target\.generation\s+try\s+requireCurrentPayloadDeliveryTarget\s*\(",
        SwiftLexer(helper[:mailbox_start]).views().structure,
    ), "Manual publication must use the captured generation"
    mailbox_end = helper.index(
        "guard case .directHTTP(let url) = target.route", mailbox_start
    )
    mailbox = helper[mailbox_start:mailbox_end]

    cancellation_catch = mailbox.index("catch let cancellation as CancellationError {")
    failure_catch = mailbox.index("} catch {", cancellation_catch)
    success = mailbox[:cancellation_catch]
    assert_successful_mailbox_publication(
        success, TARGET_FENCE, ".deliverPending", MailboxLane.MANUAL
    )
    assert "mailboxDeliveryDiagnosticLine: summary.ackDiagnosticLine" in success
    _assert_scoped_mailbox_summary(
        success, "flushSummary.mailboxDeliveryDiagnosticLine"
    )
    assert_manual_mailbox_checkpoint_completion(success)
    assert swift_tokens(
        mailbox[cancellation_catch:failure_catch].split("{", 1)[1]
    ) == swift_tokens("throw cancellation"), (
        "Manual Mailbox cancellation must preserve the durable commit evidence"
    )
    failure = mailbox[failure_catch:]
    assert_failed_mailbox_publication(failure, TARGET_FENCE)
    assert re.fullmatch(
        rf"""
        \s*\}}\s*catch\s*\{{\s*{TARGET_FENCE}\s*
        \s*publishMailboxDeliveryFailure\(
            \s*error\s*,\s*generation:\s*expectedGeneration\s*,\s*
            operation:\s*\.manualDelivery\s*\)
        \s*throw\s+error\s*\}}\s*\}}\s*
        """,
        failure,
        re.VERBOSE,
    ), "Manual Mailbox failure must not replace evidence or credit acceptance"
    assert_single_mailbox_finalization_observation(success, mailbox)
    assert_live_mailbox_finalization_attribution(source)


def test_background_mailbox_failure_checks_generation_before_publication() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    helper_start = source.index(
        "private func schedulePendingBackgroundOutboxUploadsNow("
    )
    helper_end = source.index("#endif", helper_start)
    helper = source[helper_start:helper_end]
    mailbox_start = helper.index("if settingsStore.activeTransport == .mailbox")
    mailbox_end = helper.index("let committedReceiverURLString", mailbox_start)
    mailbox = helper[mailbox_start:mailbox_end]

    assert "publishPendingFIFOHeadWithOwnership()" in mailbox
    assert "deliverPending()" not in mailbox
    cancellation_catch = mailbox.index("catch is CancellationError {")
    failure_catch = mailbox.index("} catch {", cancellation_catch)
    success = mailbox[:cancellation_catch]
    publish = success.index(".publishPendingFIFOHeadWithOwnership()")
    assert success.index("try await") < publish
    assert_successful_mailbox_publication(
        success,
        CONNECTION_FENCE,
        ".publishPendingFIFOHeadWithOwnership()",
        MailboxLane.SCHEDULER,
    )
    assert "backgroundSyncStatus = Self.mailboxBackgroundDeliveryMessage(" in success
    _assert_scoped_mailbox_summary(success, "summary.diagnosticLine", scheduler=True)
    assert (
        mailbox[cancellation_catch:failure_catch].split("{", 1)[1].strip() == "return"
    )
    failure = mailbox[failure_catch:]
    assert_failed_mailbox_publication(failure, CONNECTION_FENCE, stale_return="")
    diagnostic_prefix = r"\bpublishMailboxDeliveryFailure\s*\(\s*error\s*,\s*"
    diagnostic_suffix = (
        r"generation:\s*expectedGeneration\s*,\s*operation:\s*\.publishFIFOHead\s*\)"
    )
    assert re.search(
        f"{diagnostic_prefix}{diagnostic_suffix}",
        SwiftLexer(failure).views().structure,
    ), "Expected a scoped scheduler failure diagnostic"
    assert (
        'backgroundSyncStatus = "Encrypted iCloud mailbox delivery failed:' in failure
    )


def test_mailbox_failure_diagnostic_never_uses_arbitrary_error_text() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    assignments = [
        line.strip()
        for line in source.splitlines()
        if re.search(r"\bmailboxDeliveryDiagnosticLines\s*=(?!=)", line)
    ]

    failure_publisher = _region(
        source,
        "func publishMailboxDeliveryFailure(",
        "private func publishMailboxDeliverySummary(",
    )
    publisher = SwiftLexer(failure_publisher).views().structure
    failure_factory = r"MailboxDeliveryDiagnosticLine\.failure\(\s*for:\s*error\b"
    scope_inputs = r"\s*,\s*generation:\s*generation\s*,\s*operation:\s*operation\s*\)"
    assert re.search(
        r"\blet diagnostic\s*=\s*" + failure_factory + scope_inputs, publisher
    ), "Use the exact diagnostic scope"
    scope_filter = r"\.filter\s*\{\s*\$0\.scope\s*!=\s*diagnostic\.scope\s*\}"
    earlier_assignment = r"\blet earlier\s*=\s*currentMailboxDeliveryFailures\s*"
    assert re.search(
        earlier_assignment + scope_filter + r"\s+let recovered\s*=",
        publisher,
    ), "Replace the same scope without dropping unrelated current failures"
    writes = list(
        re.finditer(r"\bmailboxDeliveryDiagnosticLines\s*=(?!=)\s*", publisher)
    )
    assert len(writes) == 1
    assert re.search(
        r"\blet recovered\s*=\s*recoveredMailboxFailureIDs\(\s*earlier\s*\)\s*\Z",
        publisher[: writes[0].start()],
    ), "Revalidate earlier failures before publishing"
    assert re.fullmatch(
        r"""
        earlier\s*\.filter\s*\{
            \s*if\s+case\s+\.item\(let\s+itemID\)\s*=\s*\$0\.scope\s*\{
                \s*return\s+!recovered\.contains\(itemID\)\s*
            \}
            \s*if\s+case\s+\.operation\(let\s+op\)\s*=\s*\$0\.scope\s*\{
                \s*return\s+!completedOperations\.contains\(op\)\s*
            \}
            \s*return\s+true\s*
        \}\s*\+\s*\[diagnostic\]
        \s+return\s+diagnostic\.message\s*\}\s*
        """,
        publisher[writes[0].end() :],
        re.VERBOSE,
    ), "Drop only resolved items or operations; append the new diagnostic last"
    proof = _region(
        source, "func recoveredMailboxFailureIDs(", "func mailboxCheckpointWrite("
    )
    assert "ownership.receiverBindingID == bindingID" in proof
    assert "ownership.receiverGeneration == generation" in proof
    assert "expected[itemID] = ownership" in proof
    assert "outbox.recoveredMailboxFinalizationIDs(matching: expected)) ?? []" in proof

    summary = _region(
        source, "func publishMailboxDeliverySummary(", "func mailboxDeliveryMessage("
    )
    assert_mailbox_summary_visibility(summary)
    current_failures = _region(
        source,
        "var currentMailboxDeliveryFailures:",
        "private var hasPendingManualMailboxRetry:",
    )
    assert "let generation = settingsStore.receiverSettingsGenerationToken" in (
        current_failures
    )
    tokenized = swift_tokens(SwiftLexer(current_failures).views().structure)
    expected = swift_tokens("""
        let generation = settingsStore.receiverSettingsGenerationToken
        return mailboxDeliveryDiagnosticLines.filter {
            $0.failureGeneration == generation
        }
    }
    """)
    assert tokenized.partition("{")[2].strip() == expected, (
        "Return only the current generation's diagnostics"
    )
    formatter = _region(
        source,
        "static func failure(",
        "private struct ReceiverSyncProgressScope",
    )
    assert "itemOwnership: itemError?.ownership" in formatter
    for raw_error in ("describe(", "localizedDescription", "String(describing:"):
        assert raw_error not in formatter
        assert all(raw_error not in line for line in assignments)
    assert_mailbox_failure_message(formatter)
    projection = _region(
        source, "var activityMailboxFailureMessage:", "var activityStatusDetail:"
    )
    assert_mailbox_failure_projection(projection)


def test_delivery_phase_wrappers_preserve_ack_processing_order() -> None:
    core = Path("ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore")
    source = (core / "ProductionMailboxDelivery.swift").read_text(encoding="utf-8")
    delivery_start = source.index("public func deliverPending()")
    delivery_end = source.index("private func coordinator(", delivery_start)
    delivery = source[delivery_start:delivery_end]
    assert_new_mailbox_finalization_contract(source)
    assert_mailbox_journal_finalization_contract(
        (core / "OutboxDeliveryCoordinatorAck.swift").read_text(encoding="utf-8"),
        (core / "FileOutbox.swift").read_text(encoding="utf-8"),
    )

    # A retained verified head can finalize before provider ACK scanning.
    # Check fresh ACK processing separately from that replay path.
    provider_ack_start = delivery.index("let ackLane: URL")
    assert delivery.index(".initialAdvance") < provider_ack_start
    provider_ack_processing = delivery[provider_ack_start:]

    phases = [
        ".locateAckLane",
        ".hydrateAck",
        ".scanAck",
        ".mapAckItem",
        ".consumeAck",
        ".remainingCount",
    ]
    offsets = [provider_ack_processing.index(phase) for phase in phases]

    assert offsets == sorted(offsets)


def test_background_delivery_uses_separate_bounded_publish_and_ack_phases() -> None:
    source = VIEW_MODEL.read_text(encoding="utf-8")
    helper = _region(
        source,
        "private func reconcileMailboxDeliveryIfNeeded(",
        "func performAutomaticSyncOpportunity(",
    )

    assert "publishPendingFIFOHeadWithOwnership()" in helper
    assert "reconcilePendingFIFOHeadAcknowledgment(" in helper
    assert "deliverPending()" not in helper
    assert "Task {" not in helper
    acknowledgment = helper.index("reconcilePendingFIFOHeadAcknowledgment(")
    cancellation_catch = helper.index("catch is CancellationError {", acknowledgment)
    success = helper[:cancellation_catch]
    assert_successful_mailbox_publication(
        success,
        CONNECTION_FENCE,
        "reconcilePendingFIFOHeadAcknowledgment(",
        MailboxLane.BOUNDED,
    )
    failure_catch = helper.index("} catch {", cancellation_catch)
    assert swift_tokens(
        helper[cancellation_catch:failure_catch].split("{", 1)[1]
    ) == swift_tokens("return .cancelled"), (
        "Bounded Mailbox cancellation must preserve the durable commit evidence"
    )
    stale_fence = "".join(
        (
            rf"do\s*\{{\s*{CONNECTION_FENCE}\s*\}}\s*catch\s*\{{\s*",
            r"if\s+settingsStore\.receiverSettingsGenerationToken\s*!=\s*expectedGeneration\s*\{\s*",
            r"finalizedOwner\s*=\s*nil\s*\}\s*return\s+\.cancelled\s*\}",
        )
    )
    assert_failed_mailbox_publication(helper[failure_catch:], stale_fence)
    assert_single_mailbox_finalization_observation(success, helper)
    assert_live_mailbox_finalization_attribution(source)
    assert_bounded_mailbox_checkpoint_completion(success)

    delivery = Path(
        "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/ProductionMailboxDelivery.swift"
    ).read_text(encoding="utf-8")
    publish_start = delivery.index("public func publishPendingFIFOHead()")
    publish_end = delivery.index(
        "public func reconcilePendingFIFOHeadAcknowledgment(", publish_start
    )
    publish = delivery[publish_start:publish_end]
    assert "items.first" in publish
    assert "hydrate" not in publish.lower()
    assert ".scan(" not in publish

    acknowledge_end = delivery.index("public func deliverPending()", publish_end)
    acknowledge = delivery[publish_end:acknowledge_end]
    assert "maximumAcknowledgmentFiles" in acknowledge
    assert "acknowledgmentIndexForPendingFIFOHead" in acknowledge
    assert "for item in items" not in acknowledge
    scanner = Path(
        "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/MailboxAckScanner.swift"
    ).read_text(encoding="utf-8")
    window_start = scanner.index("func candidateWindow(")
    window_end = scanner.index("func scan(window:", window_start)
    window = scanner[window_start:window_end]
    assert "MailboxAckFileReader.enumerateWindow(" in window
    assert "MailboxAckFileReader.enumerate(" not in window
    assert "maximumNames: Self.maximumScanFiles" not in window
    assert "nextCheckpoint: enumeration.nextCheckpoint" in window

    reader = Path(
        "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/MailboxAckWindowReader.swift"
    ).read_text(encoding="utf-8")
    bounded_start = reader.index("static func enumerateWindow(")
    bounded = reader[bounded_start:]
    assert "getdirentriesattr(" in bounded
    assert "getattrlistbulk(" in bounded
    assert "var count = UInt32(maximumEntries)" in bounded
    assert "case ENOTSUP, ENOSYS:" in bounded
    assert "checkpoint.state != state" in bounded
    assert "readdir(" not in bounded
    assert "telldir(" not in bounded


def test_background_ack_prefers_exact_head_before_bounded_fallback() -> None:
    delivery = Path(
        "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/ProductionMailboxDelivery.swift"
    ).read_text(encoding="utf-8")
    start = delivery.index("public func reconcilePendingFIFOHeadAcknowledgment(")
    acknowledge = delivery[
        start : delivery.index("public func deliverPending()", start)
    ]

    preference = acknowledge.index("preferDirectAcknowledgment(")
    direct = acknowledge.index("direct:", preference)
    exact_scan = acknowledge.index("scanExact(", direct)
    bounded_fallback = acknowledge.index("boundedFallback:", exact_scan)
    candidate_window = acknowledge.index("candidateWindow(", bounded_fallback)
    assert preference < direct < exact_scan < bounded_fallback < candidate_window
    assert "candidateWindow(" not in acknowledge[direct:bounded_fallback]
    assert (
        "candidateFileNames: [pendingFIFOHeadEnvelopeID.hexV1"
        in acknowledge[direct:bounded_fallback]
    )
    exact_result = acknowledge.index("usedExactCandidate: true", exact_scan)
    exact_delete_barrier = acknowledge.index(
        "!acknowledgment.usedExactCandidate", bounded_fallback
    )
    delete = acknowledge.index("deleteAcknowledgment(", exact_delete_barrier)
    assert exact_result < bounded_fallback < exact_delete_barrier < delete

    hydration = Path(
        "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/MailboxAckHydration.swift"
    ).read_text(encoding="utf-8")
    candidates_start = hydration.index("private static func candidateURLs(")
    candidates = hydration[candidates_start:]
    provided = candidates.index("if let candidateFileNames")
    fallback = candidates.index("} else {", provided)
    enumeration = candidates.index("MailboxAckFileReader.enumerate(", fallback)
    assert "MailboxAckFileReader.enumerate(" not in candidates[provided:fallback]
    assert provided < fallback < enumeration
    assert "identityFailureDisposition(" in candidates
    assert "explicitCandidate: candidateFileNames != nil" in candidates
    assert "case (.unavailable, true):" in hydration
    assert "case (.replaced, _), (.unavailable, false):" in hydration

    hydration_tests = Path(
        "ios/HealthBridgeCompanion/Tests/HealthBridgeCompanionCoreTests/MailboxAckHydrationTests.swift"
    ).read_text(encoding="utf-8")
    assert "testDirectAcknowledgmentHitDoesNotInvokeBoundedFallback" in hydration_tests
    assert (
        "testAbsentOrUnusableDirectAcknowledgmentFallsBackInSameOpportunity"
        in hydration_tests
    )
    assert (
        "testExplicitMissingCandidateIsSkippedWithoutWeakeningReplacementSafety"
        in hydration_tests
    )


def test_foreground_ack_priority_is_committed_only_and_merges_accounting() -> None:
    delivery = Path(
        "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/ProductionMailboxDelivery.swift"
    ).read_text(encoding="utf-8")
    public_start = delivery.index("public func reconcilePendingFIFOHeadAcknowledgment(")
    internal_start = delivery.index(
        "\n    @MainActor\n    func reconcilePendingFIFOHeadAcknowledgment(",
        public_start,
    )
    public_reconciliation = delivery[public_start:internal_start]
    assert "policy: .background" in public_reconciliation
    internal_end = delivery.index("public func deliverPending()", internal_start)
    reconciliation = delivery[internal_start:internal_end]
    assert "if policy == .background" in reconciliation
    assert "exactIndex != nil || policy == .foregroundCommittedOnly" in reconciliation
    assert reconciliation.count("guard policy == .background else { break }") == 2
    assert (
        "policy == .foregroundCommittedOnly || !acknowledgment.usedExactCandidate"
        in reconciliation
    )

    foreground_start = delivery.index(
        "func deliverPending(\n        onNewFinalization:"
    )
    foreground_end = delivery.index(
        "private func finalizeVerifiedForegroundHeads(", foreground_start
    )
    foreground = delivery[foreground_start:foreground_end]
    priority = foreground.index("reconcilePendingFIFOHeadAcknowledgment(")
    nutrition = foreground.index("refreshNutritionSupport()")
    assert priority < nutrition
    assert "policy: .foregroundCommittedOnly" in foreground[priority:nutrition]
    assert "prioritizedHead.terminalCount" not in foreground
    for field in (
        "hydration",
        "scannedFinalCount",
        "scannedByteCount",
        "ignoredTemporaryCount",
        "quarantine",
        "ackCleanupFailureCount",
    ):
        assert f"prioritizedHead.{field}" in foreground


def test_foreground_priority_uses_head_snapshot_without_global_reconciliation() -> None:
    core = Path("ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore")
    outbox = (core / "FileOutbox.swift").read_text(encoding="utf-8")
    snapshot_start = outbox.index("func pendingFIFOHeadSnapshot(")
    snapshot_end = outbox.index("public func pendingItems()", snapshot_start)
    snapshot = outbox[snapshot_start:snapshot_end]
    assert "loadManifest()" in snapshot
    for forbidden in (
        "reconciledManifest()",
        "payloadFileURLs()",
        "validateEnvelopeArtifacts",
        "recoverNutritionSplits",
        "recoverEnqueueTransactionsIfNeeded",
    ):
        assert forbidden not in snapshot

    delivery = (core / "ProductionMailboxDelivery.swift").read_text(encoding="utf-8")
    reconciliation_start = delivery.index(
        "func reconcilePendingFIFOHeadAcknowledgment("
    )
    reconciliation_end = delivery.index(
        "public func deliverPending()", reconciliation_start
    )
    reconciliation = delivery[reconciliation_start:reconciliation_end]
    assert "pendingFIFOHeadSnapshot(" in reconciliation
    assert "fifoHeadSnapshot:" in reconciliation
    assert "pendingAcknowledgmentItems(" not in reconciliation


def test_fifo_head_snapshot_uses_metadata_only_logical_nutrition_head() -> None:
    core = Path("ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore")
    outbox = (core / "FileOutbox.swift").read_text(encoding="utf-8")
    physical_start = outbox.index("private func pendingFIFOHeadIndices(")
    logical_start = outbox.index(
        "private func logicalNutritionPendingFIFOHeadIndices(", physical_start
    )
    physical = outbox[physical_start:logical_start]
    assert "return try logicalNutritionPendingFIFOHeadIndices(" in physical

    logical_end = outbox.index("private func pendingFIFOHeadIndex(", logical_start)
    logical = outbox[logical_start:logical_end]
    assert "splits.allSatisfy" not in logical
    assert "return ordered" in logical
    for required in (
        "manifest.nutritionSplits",
        "supportedID",
        "remainderID",
        "supportedAccepted",
        "remainderAccepted",
        "supportedPayload == nil",
        "remainderPayload == nil",
        "retiringParent",
        "mailboxBinding",
        "deliveryState",
        ".committedFinalized",
    ):
        assert required in logical
    for forbidden in (
        "reconciledManifest()",
        "recoverNutritionSplits",
        "recoverEnqueueTransactionsIfNeeded",
        "prepareNutrition",
        "payloadFileURLs",
        "Data(contentsOf:",
        "validateFIFOHeadArtifacts",
    ):
        assert forbidden not in logical

    snapshot_start = outbox.index("func pendingFIFOHeadSnapshot(")
    snapshot_end = outbox.index("public func pendingItems()", snapshot_start)
    snapshot = outbox[snapshot_start:snapshot_end]
    assert "validateFIFOHeadArtifacts(entry)" in snapshot

    finalization_start = outbox.index("func finalizeCommittedMailboxDelivery(")
    finalization_end = outbox.index(
        "public func mailboxBoundItemsForAckScanning()", finalization_start
    )
    finalization = outbox[finalization_start:finalization_end]
    assert "recordNutritionChildAcceptance(" in finalization
    assert "recovery: fifoHeadSnapshot == nil ? .immediate : .deferred" in finalization
    acceptance_start = outbox.index("private func recordNutritionChildAcceptance(")
    acceptance_end = outbox.index(
        "private func recoverNutritionSplits()", acceptance_start
    )
    acceptance = outbox[acceptance_start:acceptance_end]
    assert "recovery: FileOutboxFinalizationRecovery" in acceptance
    assert "case .deferred:" in acceptance

    replay_tests = Path(
        "ios/HealthBridgeCompanion/Tests/HealthBridgeCompanionCoreTests/ProductionMailboxDeliveryReplayTests.swift"
    ).read_text(encoding="utf-8")
    assert (
        "testForegroundPrioritySelectsLogicalNutritionChildBeforeCorruptLaterSplitRecovery"
        in replay_tests
    )
    assert (
        "testForegroundPriorityFinalizesExactHeadBeforeLaterIncompleteNutritionSplitRecovery"
        in replay_tests
    )


def test_foreground_priority_advances_published_exact_head() -> None:
    delivery = Path(
        "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/ProductionMailboxDelivery.swift"
    ).read_text(encoding="utf-8")
    start = delivery.index("func reconcilePendingFIFOHeadAcknowledgment(")
    end = delivery.index("let ackLane: URL", start)
    reconciliation = delivery[start:end]
    assert "if phase == .published, policy == .background" in reconciliation
    foreground = delivery[start : delivery.index("var finalizedItemIDs", start)]
    classification = foreground.index("event.classification == .committed")
    observation = foreground.index(
        "coordinator.advance(itemID: item.id)", classification
    )
    assert classification < observation
    assert (
        "event.classification == .duplicateIdentical"
        in foreground[classification:observation]
    )
    assert "try Task.checkCancellation()" in foreground[classification:observation]
    assert re.search(
        str.join(
            "",
            (
                r"guard settingsStore\.receiverSettingsGenerationToken\s*",
                r"== coordinator\.ownership\.receiverGeneration else \{\s*",
                r"throw CancellationError\(\)\s*\}",
            ),
        ),
        foreground[classification:observation],
    )
    waiting_after_observation = foreground.index(
        "guard phase == .providerObserved else", observation
    )
    assert "return backgroundSummary(" in foreground[waiting_after_observation:]
    assert "throw CancellationError()" not in foreground[waiting_after_observation:]
    replay_tests = Path(
        "ios/HealthBridgeCompanion/Tests/HealthBridgeCompanionCoreTests/ProductionMailboxDeliveryReplayTests.swift"
    ).read_text(encoding="utf-8")
    assert "testForegroundPriorityAdvancesPublishedHeadBeforeExactAck" in replay_tests
    assert (
        "testForegroundPriorityObservesPublishedSnapshotBeforeLaterSplitRecoveryFault"
        in replay_tests
    )
    assert (
        "testForegroundPriorityRejectsGenerationChangeBeforePublishedObservation"
        in replay_tests
    )
    assert (
        "testForegroundPriorityProviderLagWaitsAndContinuesOrdinaryDelivery"
        in replay_tests
    )

    coordinator = Path(
        "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/OutboxDeliveryCoordinator.swift"
    ).read_text(encoding="utf-8")
    observe_start = coordinator.index("private func observe(")
    observe_end = coordinator.index("private func resume(", observe_start)
    observe = coordinator[observe_start:observe_end]
    assert "pendingItem(itemID: itemID)" in observe
    assert "transport.observeEnvelope(item: item)" in observe
    assert "transport.observeEnvelope(itemID:" not in observe


def test_post_commit_snapshot_uses_logical_membership() -> None:
    outbox = Path(
        "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/FileOutbox.swift"
    ).read_text(encoding="utf-8")
    validation_start = outbox.index("private func validatedFIFOHeadSnapshot(")
    validation_end = outbox.index(
        "private func validateFIFOHeadArtifacts(", validation_start
    )
    validation = outbox[validation_start:validation_end]
    committed_start = validation.index(
        "if entry.deliveryState?.phase == .committedFinalized"
    )
    committed_end = validation.index("} else {", committed_start)
    committed = validation[committed_start:committed_end]
    assert "!eligible.contains(index)" in committed
    assert "sequence > snapshot.sequence" not in committed
    assert "guard eligible.first == index" in validation[committed_end:]
    for identity_check in (
        "entry.receiverIdentity == snapshot.item.receiverIdentity",
        "entry.mailboxBinding == snapshot.item.mailboxBinding",
        "entry.deliveryState?.ownership == snapshot.item.deliveryState?.ownership",
    ):
        assert identity_check in validation

    replay_tests = Path(
        "ios/HealthBridgeCompanion/Tests/HealthBridgeCompanionCoreTests/ProductionMailboxDeliveryReplayTests.swift"
    ).read_text(encoding="utf-8")
    test_start = replay_tests.index(
        "func testCommittedRemainderSnapshotAllowsPhysicallyEarlierNextLogicalHead()"
    )
    test_end = replay_tests.index("\n    func ", test_start)
    regression = replay_tests[test_start:test_end]
    assert "fixture.stage(supported, through: .providerObserved)" in regression
    assert "fixture.publishAck(for: supported)" in regression
    assert "policy: .foregroundCommittedOnly" in regression
    assert "recordDirectReceiverAcceptance" not in regression
    assert "XCTAssertLessThan(parentSequence, ordinarySequence)" in regression
    assert "XCTAssertLessThan(ordinarySequence, remainderSequence)" in regression


def test_foreground_priority_deduplicates_mapped_exact_scan_diagnostics() -> None:
    delivery = Path(
        "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/ProductionMailboxDelivery.swift"
    ).read_text(encoding="utf-8")
    foreground_start = delivery.index(
        "func deliverPending(\n        onNewFinalization:"
    )
    foreground_end = delivery.index(
        "private func finalizeVerifiedForegroundHeads(", foreground_start
    )
    foreground = delivery[foreground_start:foreground_end]
    mapping = foreground.index("mappedEvents")
    dedupe = foreground.index("broadMappedPriorityItemIDs")
    priority_count = foreground.index("prioritizedHead.scannedFinalCount", dedupe)
    assert mapping < dedupe < priority_count
    assert "prioritizedHead.scannedByteCount" in foreground[dedupe:]


def test_foreground_priority_defers_split_recovery() -> None:
    core = Path("ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore")
    outbox = (core / "FileOutbox.swift").read_text(encoding="utf-8")
    public_start = outbox.index("public func acknowledgeFinalizationRecord(")
    cursor_start = outbox.index(
        "public func acknowledgeCursorCheckpoint(", public_start
    )
    acknowledgment = outbox[public_start:cursor_start]
    persist = acknowledgment.index("persistEnqueueTransactions(transactions)")
    recovery = acknowledgment.index("recoverNutritionSplits()", persist)
    assert persist < recovery
    assert "recovery: .immediate" in acknowledgment
    assert "case .deferred:" in acknowledgment[persist:recovery]

    finalizer = (core / "OutboxDeliveryFinalizers.swift").read_text(encoding="utf-8")
    start = finalizer.index("public final class OutboxDeliveryCursorFinalizer")
    public_init = finalizer.index("public init(", start)
    snapshot_init = finalizer.index("\n    init(\n", public_init)
    is_finalized = finalizer.index("public func isFinalized(", snapshot_init)
    assert "finalizationRecovery = .immediate" in finalizer[public_init:snapshot_init]
    assert (
        "finalizationRecovery = .deferred" not in finalizer[public_init:snapshot_init]
    )
    assert (
        "fifoHeadSnapshot: FileOutboxFIFOHeadSnapshot"
        in finalizer[snapshot_init:is_finalized]
    )
    assert "finalizationRecovery = .deferred" in finalizer[snapshot_init:is_finalized]
    end = finalizer.index("private func finalizeCursor(", start)
    cursor_finalizer = finalizer[start:end]
    assert "acknowledgeFinalizationRecord(" in cursor_finalizer
    assert "record, recovery: finalizationRecovery" in cursor_finalizer

    delivery = (core / "ProductionMailboxDelivery.swift").read_text(encoding="utf-8")
    foreground_start = delivery.index(
        "func deliverPending(\n        onNewFinalization:"
    )
    foreground_end = delivery.index(
        "private func finalizeVerifiedForegroundHeads(", foreground_start
    )
    foreground = delivery[foreground_start:foreground_end]
    assert foreground.index(
        "reconcilePendingFIFOHeadAcknowledgment("
    ) < foreground.index("refreshNutritionSupport()")


def test_foreground_priority_dedupes_hydration_with_scan_intersection() -> None:
    delivery = Path(
        "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/ProductionMailboxDelivery.swift"
    ).read_text(encoding="utf-8")
    foreground_start = delivery.index(
        "func deliverPending(\n        onNewFinalization:"
    )
    foreground_end = delivery.index(
        "private func finalizeVerifiedForegroundHeads(", foreground_start
    )
    foreground = delivery[foreground_start:foreground_end]
    dedupe = foreground.index("broadMappedPriorityItemIDs")
    aggregation = foreground.index("aggregateForegroundDiagnostics(", dedupe)
    assert "prioritizedHead.hydration" not in foreground[:dedupe]
    assert (
        "includePrioritized: broadMappedPriorityItemIDs.isEmpty"
        in foreground[aggregation:]
    )
    helper_start = delivery.index("static func aggregateForegroundDiagnostics(")
    helper_end = delivery.index(
        "static func orderedAcknowledgmentIndices(", helper_start
    )
    helper = delivery[helper_start:helper_end]
    for field in (
        "eligibleCandidateCount",
        "requestedDownloadCount",
        "remainingUnavailableCount",
        "skippedUnverifiableIdentityCount",
        "scannedFinalCount",
        "scannedByteCount",
    ):
        assert field in helper
    hydration_tests = Path(
        "ios/HealthBridgeCompanion/Tests/HealthBridgeCompanionCoreTests/MailboxAckHydrationTests.swift"
    ).read_text(encoding="utf-8")
    test_start = hydration_tests.index(
        "testForegroundDiagnosticAggregationDeduplicatesSameItemAndSumsDisjointItems"
    )
    test_end = hydration_tests.index("func testExplicitMissingCandidate", test_start)
    aggregation_test = hydration_tests[test_start:test_end]
    assert "includePrioritized: false" in aggregation_test
    assert "includePrioritized: true" in aggregation_test


def test_background_phase_diagnostics_are_lane_specific_and_secret_free() -> None:
    delivery = Path(
        "ios/HealthBridgeCompanion/Sources/HealthBridgeCompanionCore/ProductionMailboxDelivery.swift"
    ).read_text(encoding="utf-8")
    start = delivery.index("public struct ProductionMailboxBackgroundDeliverySummary")
    end = delivery.index("public final class ProductionMailboxDelivery", start)
    summary = delivery[start:end]

    assert "phase=" in summary
    assert "lane=" in summary
    assert "inspected=" in summary
    for forbidden in (
        "envelopeID",
        "cursorValue",
        "receiverID",
        "deviceID",
        "bindingID",
        "fileName",
        "token",
        "payload",
    ):
        assert forbidden not in summary


def test_background_ack_checkpoint_is_restartable_and_generation_bound() -> None:
    source = BACKGROUND_SYNC.read_text(encoding="utf-8")
    load_start = source.index("public func mailboxAckScanCheckpoint(")
    persist_start = source.index("public func persistMailboxAckScanCheckpoint(")
    load = source[load_start:persist_start]
    persist_end = source.index(
        "public func markPendingObserverTypeCodes(", persist_start
    )
    persist = source[persist_start:persist_end]

    assert "mailboxAckScanCheckpointGeneration" in load
    assert "== receiverGeneration" in load
    checkpoint_write = persist.index(
        "userDefaults.set(checkpoint, forKey: Key.mailboxAckScanCheckpoint)"
    )
    generation_write = persist.index("forKey: Key.mailboxAckScanCheckpointGeneration")
    durable_write = persist.index("userDefaults.synchronize()")
    assert checkpoint_write < generation_write < durable_write
