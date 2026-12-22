## Summary

-

## Related issue

- Closes # for a resolution or Refs # for a follow-up. Link the accepted design issue for sensitive or breaking changes.
- Leave blank only for small maintenance or documentation changes that do not need an issue.

## Privacy Boundary

- [ ] No real HealthKit values, exports, screenshots with sensitive data, receiver DBs, or logs are included.
- [ ] No tokens, token hashes, pairing URLs, setup-page contents, deep links, sync cursor values, or local outbox payloads are included.
- [ ] HealthKit access remains read-only by default.
- [ ] No telemetry, analytics, advertising hooks, hidden cloud upload, or third-party AI calls were added.
- [ ] Any “Data Not Collected” posture still has a documented developer-no-access boundary for the user's receiver, iCloud container, and transmitted records.
- [ ] Any permission, authentication, pairing, deletion, queue/cursor, network, privacy-copy, or App Review impact was discussed in the linked issue.

## Tests

- Local `scripts/run-checks.sh` profile and results:
- Regression test before and after the fix, or why it doesn't apply:
- Skipped or blocked checks and reasons:
- Hosted CI results, if available:

## Release note

- State the user-visible change or write “None”. Add `release-note` after maintainer triage for user-visible changes.

For release-facing changes, use the [release notes template](https://github.com/roian6/apple-health-ai-bridge/blob/main/.github/release/release-notes-template.md) and state exact component compatibility. Leave historical notes unchanged.

## Breaking change

- Compatibility: confirm backward compatibility or describe the breaking change and link the accepted design issue.

## Notes

Mention App Store/privacy-copy implications, migration requirements, screenshots, or intentionally deferred follow-up work. Screenshots must use synthetic or redacted data.
