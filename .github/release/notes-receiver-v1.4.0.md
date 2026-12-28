# Receiver/CLI 1.4.0

Run `health-bridge setup` on your computer to choose a connection and pair your iPhone. You can check that records arrived before deciding whether to give a local AI app access.

## Highlights

- **Check receiving.** Run `health-bridge doctor` to check the Receiver and recent transfers. Use `health-bridge devices` to review paired phones. If Direct setup paused before verification, the CLI now tells you how to finish.
- **Choose who gets access.** Use `health-bridge connect` to review a local app’s settings and `health-bridge disconnect` to remove an unchanged entry. The updated client guide explains the limits of cloud services including Claude Duet and Gemini Agent.
- **Keep your data.** After installing a new version, `health-bridge update` can refresh saved settings. `health-bridge uninstall` removes managed setup while keeping your records and phone keys.
- **Use a terminal or a script.** Guided screens require Node.js 22 or newer. Explicit flags and `--json` let scripts work without prompts or Node.js.
- **Avoid false alarms.** On a Mac, `doctor` can identify an older custom Mailbox job without changing it. Database checks now handle temporary SQLite files that disappear during normal use.

## Compatibility

`release_scope=receiver`

| Component | Version |
| --- | --- |
| Receiver/CLI install pin | `@receiver-v1.4.0` |
| iOS Companion | `1.2.4 (64)` |
| Batch Protocol | `health_bridge.batch.v1 (1.0.0)` |

This Receiver works with Health Bridge for AI 1.2.4 on the [App Store](https://apps.apple.com/us/app/health-bridge-for-ai/id6786152806). No TestFlight update or new pairing is required.

## Install or upgrade

[Verify the release](https://github.com/roian6/apple-health-ai-bridge/blob/receiver-v1.4.0/docs/receiver-v1.4.0.md#verify-the-release) before installing. PyPI Trusted Publishing is configured to upload the same verified Python packages separately. Use the GitHub downloads below for this guide.

Upgrading? Let pending transfers finish. Record your settings, stop receiving and verify a private backup. Keep the same database, credentials and pairing.

- **[Direct](https://github.com/roian6/apple-health-ai-bridge/blob/receiver-v1.4.0/docs/receiver-v1.4.0.md#upgrade-an-existing-receiver)** · Install the verified wheel. Refresh guided settings or initialize the existing database, then restart your Receiver.
- **[Cloud sync (Beta)](https://github.com/roian6/apple-health-ai-bridge/blob/receiver-v1.4.0/docs/receiver-v1.4.0.md#upgrade-an-existing-receiver)** · On Mac, [verify the helper](https://github.com/roian6/apple-health-ai-bridge/blob/receiver-v1.4.0/docs/receiver-v1.4.0.md#verify-the-helper) before stopping the service. Replace the wheel and helper together. Restarting the service alone leaves the old helper in place.

Restoring the pre-upgrade backup removes transfers confirmed since that backup. The phone may no longer have them queued. Before rolling back, stop receiving and save a private copy of the upgraded database. Restore the verified backup before running the older version.

## Limits and privacy

HealthKit access stays read-only. Keep pairing details private. A connected AI app can read synced records and may send results to its provider. Review its privacy settings before connecting.

<details>
<summary>Release assets and provenance</summary>

- `apple_health_ai_bridge-1.4.0-py3-none-any.whl`
- `apple_health_ai_bridge-1.4.0.tar.gz`
- `release-metadata.json`
- `receiver-build-provenance.intoto.jsonl`
- `HealthBridgeMailboxAckPublisher-1.4.0.zip`
- `HealthBridgeMailboxAckPublisher-1.4.0.manifest.json`
- `SHA256SUMS`
- `receiver-final-provenance.intoto.jsonl`

The verification guide checks the signed tag and both GitHub attestations. The build attestation covers the Python packages and metadata. The checksums also cover the build attestation, helper ZIP and manifest. The final attestation covers the ZIP, manifest and checksums.

</details>
