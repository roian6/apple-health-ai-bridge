"""Mutation controls for the Mailbox Activity source guards (not Swift execution)."""

from typing import Final

import pytest

from tests.guardrails import test_ios_mailbox_ack_diagnostics as guards
from tests.guardrails.mailbox_diagnostic_visibility_guard import (
    assert_mailbox_summary_visibility,
)
from tests.guardrails.test_ios_mailbox_publication_order import mutated_view_model

_SUMMARY: Final = "func publishMailboxDeliverySummary("
_FAILURE_PUBLISHER: Final = "func publishMailboxDeliveryFailure("
_FORMATTER: Final = "static func failure("
_PROJECTION: Final = "var activityMailboxFailureMessage:"
_ASSIGNMENT: Final = "unresolved.isEmpty ? [.summary(message)] : unresolved"
_LITERAL: Final = r'"Mailbox ACK diagnostics failed: \(reason)."'
_SHADOW_PREFIX: Final = 'let reason = "phase=" + itemError.phase.diagnosticCode + ": "'


def _check_mutation(
    scope: str, edits: tuple[tuple[str, str], ...], rejection: str | None = None
) -> None:
    # Always start from the real view model, including after a passing control.
    mutant = mutated_view_model(scope, edits)
    with pytest.MonkeyPatch.context() as patch:
        patch.setattr(guards, "VIEW_MODEL", mutant)
        if rejection is None:
            guards.test_mailbox_failure_diagnostic_never_uses_arbitrary_error_text()
        else:
            with pytest.raises(AssertionError, match=rejection):
                guards.test_mailbox_failure_diagnostic_never_uses_arbitrary_error_text()


def test_summary_keeps_only_unresolved_failures_despite_comment_brace() -> None:
    reason = "must publish retained failures"
    for rhs in (
        "[.summary(message)]",
        "failures.isEmpty ? [.summary(message)] : failures",
        "unresolved.isEmpty ? [.summary(message)] : failures",
    ):
        _check_mutation(_SUMMARY, ((_ASSIGNMENT, rhs),), reason)

    source = guards.VIEW_MODEL.read_text(encoding="utf-8")
    start = source.index(_SUMMARY)
    end = source.index("private static func mailboxDeliveryMessage", start)
    summary = source[start:end] + "// }"
    assert_mailbox_summary_visibility(summary)
    assert _ASSIGNMENT in summary
    with pytest.raises(AssertionError, match=reason):
        assert_mailbox_summary_visibility(
            summary.replace(_ASSIGNMENT, "[.summary(message)]")
        )


def test_failure_publisher_requires_exact_scope_and_proven_recovery() -> None:
    for argument, suffix in (
        ("generation", ' + "-stale"'),
        ("operation", " ?? .manualDelivery"),
    ):
        before = f"{argument}: {argument}"
        _check_mutation(
            _FAILURE_PUBLISHER, ((before, before + suffix),), "exact diagnostic scope"
        )
    _check_mutation(
        _FAILURE_PUBLISHER,
        (("+ [diagnostic]", "+ [diagnostic].filter { _ in false }"),),
        "append the new diagnostic last",
    )
    recovery = "recoveredMailboxFailureIDs(earlier)"
    _check_mutation(
        _FAILURE_PUBLISHER,
        ((recovery, recovery + '.union(["item-a"])'),),
        "Revalidate earlier failures",
    )


def test_formatter_rejects_leaks_even_with_safe_decoys() -> None:
    reason = "complete sanitized literal"
    for suffix in (
        "String(reflecting: error)",
        '"synthetic-private-sentinel"',
        '(itemError?.itemID ?? "")',
    ):
        _check_mutation(_FORMATTER, ((_LITERAL, f"{_LITERAL} + {suffix}"),), reason)

    constructor = f"return Self(message: {_LITERAL}"
    active = f"{constructor} + String(reflecting: error),"
    for opening, closing in (("// ", ""), ("/* ", " */"), ('let _ = #"', '"#')):
        decoy = f"{opening}{constructor}, failureGeneration:{closing}"
        _check_mutation(
            _FORMATTER, ((f"{constructor},", f"{decoy}\n        {active}"),), reason
        )

    _check_mutation(
        _FORMATTER,
        (
            (_LITERAL, f"{_LITERAL} /* nested /* harmless */ comment */"),
            ("return Self(", "return /* diagnostic constructor */ Self("),
        ),
    )


def _formatter_with_item_return(
    message: str, *, item_setup: str = ""
) -> tuple[tuple[str, str], ...]:
    prelude = f"{item_setup}\n            " if item_setup else ""
    return (
        (
            f"return Self(message: {_LITERAL},",
            f"""if let itemError {{
            {prelude}return Self(message: {message}, failureGeneration: generation,
                        scope: scope, checkpointWrite: checkpointWrite,
                        itemOwnership: itemError.ownership)
        }}
        return Self(message: {_LITERAL},""",
        ),
    )


def test_item_and_fallback_returns_require_an_immutable_sanitized_reason() -> None:
    _check_mutation(
        _FORMATTER,
        _formatter_with_item_return(f"{_LITERAL} + itemError.itemID"),
        "complete sanitized literal",
    )
    item_message = r'"Mailbox item acknowledgment failed: \(reason)."'
    _check_mutation(_FORMATTER, _formatter_with_item_return(item_message))

    reason = "one immutable, sanitized reason binding"
    for setup in (
        f"{_SHADOW_PREFIX} + String(reflecting: error)",
        """let originalReason = reason
            let reason = originalReason + String(reflecting: error)""",
    ):
        _check_mutation(
            _FORMATTER, _formatter_with_item_return(_LITERAL, item_setup=setup), reason
        )
    reassignment = _formatter_with_item_return(
        _LITERAL, item_setup="reason += String(reflecting: error)"
    )
    _check_mutation(
        _FORMATTER,
        (("let reason = phase.map", "var reason = phase.map"), *reassignment),
        reason,
    )
    trivia = r"""/* let reason = untrusted /* nested reason */ */
            let _ = #"let reason = untrusted; \(reason)"#
            // reason += untrusted"""
    _check_mutation(
        _FORMATTER,
        (
            ("let reason = phase.map", "let /* approved reason */ reason = phase.map"),
            *_formatter_with_item_return(_LITERAL, item_setup=trivia),
        ),
    )


def test_direct_transport_cannot_project_mailbox_failures() -> None:
    condition = "usesMailboxTransport, "
    _check_mutation(
        _PROJECTION, ((condition, ""),), "current-generation Mailbox failure"
    )
    _check_mutation(_PROJECTION, ((condition, condition + "/* scope */ "),))
