# Receiver/CLI 1.3.0

Direct setup now supports a Receiver behind a private HTTPS path such as `/team/bridge`. QR codes, setup links and manual pairing all keep that path. If you already use the root path, keep your current URL and pairing.

## Highlights

- The invitation redemption URL and health check use the same host, port and path prefix as the batch endpoint. This fixes the split route reported in [#220](https://github.com/roian6/apple-health-ai-bridge/issues/220).
- Setup rejects a batch URL that includes a query or fragment. A prefixed URL must use HTTPS and end in `/v1/batches`.
- For a reverse proxy, route health, pairing, capabilities and uploads under the same prefix. Strip the prefix once at the proxy if the upstream listens at the root. Keep old routes available while older clients still need them.

## Compatibility

`release_scope=receiver`

| Component | Version |
| --- | --- |
| Receiver/CLI install pin | `@receiver-v1.3.0` |
| iOS Companion | `1.2.2 (57)` |
| Batch Protocol | `health_bridge.batch.v1 (1.0.0)` |

This release updates the Receiver and CLI only. At publication, the [App Store](https://apps.apple.com/us/app/health-bridge-for-ai/id6786152806) offers version 1.2.1. Companion 1.2.2 (57) is in internal TestFlight and has been submitted for App Store review. Keep using the root path until both the Receiver and the iPhone app support path prefixes.

## Install or upgrade

Start by [downloading and verifying the 1.3.0 release](https://github.com/roian6/apple-health-ai-bridge/blob/receiver-v1.3.0/docs/receiver-v1.3.0.md#verify-the-release). Before upgrading, let pending transfers finish, record your service configuration, stop the Receiver and make a verified private backup of the existing database. Keep your credentials, pairing and database path. Do not delete the iPhone app or generate a new invitation to upgrade.

- **[Direct](https://github.com/roian6/apple-health-ai-bridge/blob/receiver-v1.3.0/docs/receiver-v1.3.0.md#direct)** users can install the verified 1.3.0 wheel, initialize the same database and restart their existing Receiver. Direct does not need the Mac helper.
- **[Encrypted iCloud Mailbox](https://github.com/roian6/apple-health-ai-bridge/blob/receiver-v1.3.0/docs/receiver-v1.3.0.md#mailbox)** users need the 1.3.0 wheel and signed 1.3.0 helper together. If you use the Mailbox LaunchAgent, remove it with the current CLI before updating the wheel. Reconfiguring the service alone does not replace the helper.

Check the private health endpoint, then sync and verify receipt before retiring any previous route. If a check fails, preserve the queue and backup. Do not reset the connection or start an older service against a modified database without verifying compatibility first.

## Limits and privacy

Path support does not make a public endpoint private. Keep the Receiver on a trusted route and treat invitations as private. HealthKit access remains read-only. The CLI and MCP read from the local Receiver database.

<details>
<summary>Release assets and provenance</summary>

Verify all eight files before installation.

- `apple_health_ai_bridge-1.3.0-py3-none-any.whl`
- `apple_health_ai_bridge-1.3.0.tar.gz`
- `release-metadata.json`
- `receiver-build-provenance.intoto.jsonl`
- `HealthBridgeMailboxAckPublisher-1.3.0.zip`
- `HealthBridgeMailboxAckPublisher-1.3.0.manifest.json`
- `SHA256SUMS`
- `receiver-final-provenance.intoto.jsonl`

The [release verification commands](https://github.com/roian6/apple-health-ai-bridge/blob/receiver-v1.3.0/docs/receiver-v1.3.0.md#verify-the-release) check the signed tag, source, release metadata, checksums and both attestations. The checksums cover both Python packages, release metadata, build proof, helper archive and manifest. The final provenance covers the archive, manifest and checksums. On macOS, [verify the helper](https://github.com/roian6/apple-health-ai-bridge/blob/receiver-v1.3.0/docs/receiver-v1.3.0.md#verify-the-helper) for its Developer ID signature, notarization, stapled ticket and Gatekeeper result before installing it.

</details>
