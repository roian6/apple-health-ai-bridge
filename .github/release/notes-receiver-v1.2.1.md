# Apple Health AI Bridge Receiver/CLI 1.2.1

**Coordinated release.**

Receiver/CLI `1.2.1` and the matching signed macOS helper are published as
[`receiver-v1.2.1`](https://github.com/roian6/apple-health-ai-bridge/releases/tag/receiver-v1.2.1).
The compatible iOS Companion `1.2.1 (56)` is available on the
[App Store](https://apps.apple.com/us/app/health-bridge-for-ai/id6786152806).
Batch Protocol remains `health_bridge.batch.v1` (`1.0.0`).

The immutable Receiver release metadata records iOS build `52`, the source
setting frozen when the Receiver candidate was built. The public iOS build `56`
has its own signed source checkpoint and distribution qualification. That
historical metadata is preserved rather than rewritten.

## Highlights

- Replace Receiver access to helper-private Mailbox files with bounded,
  request-bound native publication IPC.
- Require matching Receiver and helper support before ACK, pairing, or Receiver
  capability publication; an older helper is rejected before the listener binds.
- Preserve committed pairing receipts across native publication failures and
  expose retryable service failures.
- Collect independent automatic Direct work while earlier transfers are pending,
  and preserve already-applied retained outbox journals.
- Keep database commit, receipt storage, ACK signing, and device cursor
  advancement with their existing owners. The helper remains the native file
  publisher.
- Reject invalid projection payloads and preserve standalone publication across
  concurrent finalization in iOS Companion build `56`.

## Compatibility

Compatible iOS Companion: `1.2.1 (56)`

Compatible Batch Protocol: `health_bridge.batch.v1 (1.0.0)`

## Install or upgrade

Keep the existing receiver database, device credentials, pairing, and route.
Stop the Receiver and create a verified owner-only database backup before
replacing an installed Receiver or helper. Encrypted iCloud Mailbox users must
install the wheel and signed helper from this same release as one matched pair.
Direct remains the default transport and does not require the helper.

For Direct, follow the maintained [setup and upgrade guide](../../docs/setup.md)
and install the verified release directly from its immutable tag:

```bash
uv tool install --force "git+https://github.com/roian6/apple-health-ai-bridge.git@receiver-v1.2.1"
```

Encrypted iCloud Mailbox users must instead follow the
[verified wheel and helper replacement procedure](../../docs/icloud-mailbox-service.md#replace-the-installed-helper)
for the matching `1.2.1` pair.

## Limits and privacy

- HealthKit access remains read-only.
- No telemetry, advertising, hidden cloud upload, or third-party AI calls were
  added.
- The project developer does not receive the user's receiver database, iCloud
  container, or transmitted health records.
- App Store availability does not change the requirement to verify the exact
  Receiver/helper release packet before installation.

## Release assets and provenance

The published release contains exactly these eight assets:

- `apple_health_ai_bridge-1.2.1-py3-none-any.whl`
- `apple_health_ai_bridge-1.2.1.tar.gz`
- `release-metadata.json`
- `receiver-build-provenance.intoto.jsonl`
- `HealthBridgeMailboxAckPublisher-1.2.1.zip`
- `HealthBridgeMailboxAckPublisher-1.2.1.manifest.json`
- `SHA256SUMS`
- `receiver-final-provenance.intoto.jsonl`

Verify the signed tag, checksums, attestations, helper signature, notarization,
stapled ticket, and Gatekeeper result before installation. See
[release operations](../../docs/release-operations.md) and the
[Mailbox helper guide](../../docs/icloud-mailbox-service.md).
