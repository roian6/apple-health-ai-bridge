# Changelog

## Unreleased

Changes on `main` may be ahead of the published versions listed below.

## Receiver/CLI 1.4.0

[Install or upgrade the Receiver](docs/receiver-v1.4.0.md) on your Mac or
Linux computer. This release works with [Health Bridge for AI 1.2.4](https://apps.apple.com/us/app/health-bridge-for-ai/id6786152806)
(build 64) on the App Store and keeps Batch Protocol `health_bridge.batch.v1`
(`1.0.0`). Existing users can keep their database and iPhone pairing.

- Run `health-bridge setup` to choose how your phone sends records, then
  use `doctor` to check receiving and `devices` to review paired phones.
  Scripts can use explicit flags and `--json` without an interactive terminal.
- Use `connect` and `disconnect` to manage local AI access separately from
  phone pairing. The [client guide](docs/clients.md) also explains why
  Claude Duet and Gemini Agent cannot use the local connection directly.
- After installing a new version, `update` can refresh saved settings.
  `uninstall` lets you remove managed setup while keeping records and phone keys.
- On Mac, `doctor` recognizes older custom Mailbox jobs without taking control
  of them. A temporary SQLite file disappearing during a check no longer
  causes a false alarm.
- PyPI Trusted Publishing is configured for a separate publication step.
  The [GitHub release](https://github.com/roian6/apple-health-ai-bridge/releases/tag/receiver-v1.4.0)
  includes the matching signed Mac helper required for Cloud sync (Beta).

## iOS Companion 1.2.4 (64)

- Direct sync status stays steady between uploads and shows partial progress
  when work remains. Settings loads optional sync timings in the background
  and stops pending diagnostic updates on reset or disconnect
  ([#244](https://github.com/roian6/apple-health-ai-bridge/pull/244),
  [#258](https://github.com/roian6/apple-health-ai-bridge/pull/258),
  [#272](https://github.com/roian6/apple-health-ai-bridge/pull/272)).
- Automatic Sync combines bursts of Apple Health notifications, waits before
  retrying inconclusive reads and resumes pending work after you unlock
  your iPhone
  ([#264](https://github.com/roian6/apple-health-ai-bridge/pull/264),
  [#275](https://github.com/roian6/apple-health-ai-bridge/pull/275)).
- Direct and Encrypted iCloud Mailbox use two priority tiers based on which
  categories have synced records to your Receiver. New changes can keep
  syncing even when a correction to a daily total has to wait
  ([#270](https://github.com/roian6/apple-health-ai-bridge/pull/270),
  [#276](https://github.com/roian6/apple-health-ai-bridge/pull/276)).
- Direct saves changes before handing them off for background upload. It
  groups them into fewer batches and keeps each until it verifies the Receiver’s
  receipt. Independent uploads can continue while another waits
  ([#245](https://github.com/roian6/apple-health-ai-bridge/pull/245),
  [#247](https://github.com/roian6/apple-health-ai-bridge/pull/247),
  [#263](https://github.com/roian6/apple-health-ai-bridge/pull/263)).
- The app limits Steps and Sleep batch sizes. It can check the upload queue
  without loading the full correction history and stores Sleep history
  more compactly without losing stage details or older records
  ([#248](https://github.com/roian6/apple-health-ai-bridge/pull/248),
  [#277](https://github.com/roian6/apple-health-ai-bridge/pull/277)).
- When Apple Health reports an addition and deletion for the same record
  together, the deletion takes precedence. Resetting private sync data
  preserves the order of changes
  ([#246](https://github.com/roian6/apple-health-ai-bridge/pull/246),
  [#249](https://github.com/roian6/apple-health-ai-bridge/pull/249)).

Keep your existing Receiver/CLI `1.3.0` installation and pairing. Batch
Protocol remains `health_bridge.batch.v1` (`1.0.0`).

## iOS Companion 1.2.3 (58)

- With Encrypted iCloud Mailbox, tap **Sync Now** again after the Receiver
  confirms a transfer. In the same app session, sync can continue to Workouts
  and later categories without restarting at Steps or Daily Activity.
  Contributed by [@ericcaiwx-star](https://github.com/ericcaiwx-star) in
  [#235](https://github.com/roian6/apple-health-ai-bridge/pull/235).
- Automatic Sync can work through the oldest pending changes even when a
  different HealthKit type wakes the app. It combines overlapping catch-up
  requests when you unlock your iPhone and limits how often it rechecks
  types that have gone quiet. Direct can start the first queued upload
  while collection continues, preserving upload order. Local diagnostics
  count sync events without recording health values
  ([#236](https://github.com/roian6/apple-health-ai-bridge/pull/236)).
- Find the **Setup Guide** under **Connect your receiver**. The app explains pairing
  and sync status in plain language and warns about queued uploads before
  you disconnect. It shows where to review Apple Health permissions, adds
  a **Missing Sleep?** checklist and explains what to do when Background
  App Refresh is off or restricted
  ([#238](https://github.com/roian6/apple-health-ai-bridge/pull/238)).

Keep your existing Receiver/CLI `1.3.0` installation and pairing. Batch
Protocol remains `health_bridge.batch.v1` (`1.0.0`).

## iOS Companion 1.2.2 (57) and Receiver/CLI 1.3.0

[iOS Companion 1.2.2 (build 57)](https://github.com/roian6/apple-health-ai-bridge/tree/ios-v1.2.2-build.57)
was released on the [App Store](https://apps.apple.com/us/app/health-bridge-for-ai/id6786152806)
on December 14, 2026 (KST). [Receiver/CLI 1.3.0](https://github.com/roian6/apple-health-ai-bridge/releases/tag/receiver-v1.3.0)
was published on December 13, 2026 (KST). Both use Batch Protocol
`health_bridge.batch.v1` (`1.0.0`).

- Direct connections now support a private HTTPS path prefix such as
  `/team/bridge`. Health checks, pairing, capability checks and uploads
  all use the configured path. Upgrade both components before using a prefix.
- The iPhone app rejects HTML login pages returned by a proxy during a
  Receiver health check.

If your Receiver already uses the root path, keep your URL and pairing.
Follow the [1.3.0 upgrade guide](https://github.com/roian6/apple-health-ai-bridge/blob/receiver-v1.3.0/docs/receiver-v1.3.0.md)
to back up the database and verify the release. The optional macOS Mailbox
Beta requires the matching 1.3.0 helper.

## Receiver/CLI 1.2.1 and iOS Companion 1.2.1 (56)

Receiver/CLI `1.2.1` and its matching signed macOS helper were published as
[`receiver-v1.2.1`](https://github.com/roian6/apple-health-ai-bridge/releases/tag/receiver-v1.2.1)
on December 6, 2026. iOS Companion `1.2.1` (build `56`) completed App Review and
became the App Store version on December 7, 2026. Batch Protocol remains
`health_bridge.batch.v1` (`1.0.0`).

- Replace helper-private Mailbox file access with bounded native publication IPC
  and require the matching signed helper before startup binds the listener.
- Preserve pairing and retained-delivery state across retryable publication and
  finalization failures.
- Keep independent automatic Direct work collectible while earlier transfers
  are pending.
- Keep queue refresh outside upload acceptance, recover lost Mailbox keys
  explicitly, and reuse authenticated Mailbox cancellation on retry.
- Reject invalid daily projection payloads and preserve standalone publication
  across concurrent finalization in iOS build `56`.

Keep the existing database, credentials, pairing, and route during upgrade.
Encrypted iCloud Mailbox users must replace the Receiver wheel and helper with
the matching `1.2.1` pair. Builds `54` and `55` remain signed source checkpoints
and were not released on the App Store; build `56` is the public distribution.
Follow the maintained [setup and upgrade guide](docs/setup.md).

## Receiver/CLI 1.2.0

Published as [receiver-v1.2.0](https://github.com/roian6/apple-health-ai-bridge/releases/tag/receiver-v1.2.0) on October 30, 2026. The coordinated installation default is Receiver/CLI 1.2.0 with iOS Companion 1.2.0 (build 51), keeping Batch Protocol `health_bridge.batch.v1` (1.0.0). Get the matching app through the [App Store](https://apps.apple.com/us/app/health-bridge-for-ai/id6786152806) or [TestFlight](https://testflight.apple.com/join/GF4dbSEV), and check its version and build before upgrading.

- Manual sync and retry can process pending work whether Automatic Sync is on or off. Accepted Sleep work finishes persistence and recovery before it is retired, so storage failures remain retryable.
- Nutrition delivery keeps mixed-batch order and receipt history, avoiding replay of older workout or sample values when nutrition support is enabled.
- UV raw observations use min/max/average aggregation instead of being summed. Migration `014_uv_raw_aggregation` updates existing raw UV rows that still use sum aggregation.

Before upgrading from Receiver/CLI 1.1.5, stop the Receiver and back up the database. Initialization applies migrations 012, 013, and 014; migration 012 may need extra disk space and can wait for database readers or writers. Older Receiver/CLI versions are not supported against a database after these migrations, so restore the pre-upgrade backup before downgrading. The Companion's newer queue format cannot be opened by older app builds; an older mixed nutrition queue with incomplete delivery history stays on hold, and you should contact support before resetting private sync state.

Follow the maintained [setup and upgrade guide](docs/setup.md) for authenticated capability routing and existing-user migration steps. Encrypted iCloud Mailbox remains an explicit opt-in, Mac-only Beta; its [helper guide](docs/icloud-mailbox-service.md) covers verification and replacement separately from service reconfiguration.

## Receiver/CLI 1.1.5

Published as [receiver-v1.1.5](https://github.com/roian6/apple-health-ai-bridge/releases/tag/receiver-v1.1.5),
this bounded maintenance release is based on Receiver/CLI 1.1.3. It repairs signed
macOS Mailbox ACK helper archive creation and installation and adds protected
candidate preparation, publication reconciliation, and recovery checks.

Receiver query behavior and database migrations remain as in 1.1.3. Compatible
iOS Companion 1.1.1 (50) and Batch Protocol health_bridge.batch.v1 (1.0.0) are
unchanged. See the [exact release notes](.github/release/notes-receiver-v1.1.5.md)
for scope and assets.

The retained receiver-v1.1.4 tag was never published and is unsupported.

## Historical releases

- [Receiver/CLI 1.2.1](https://github.com/roian6/apple-health-ai-bridge/releases/tag/receiver-v1.2.1)
- [Receiver/CLI 1.2.0](https://github.com/roian6/apple-health-ai-bridge/releases/tag/receiver-v1.2.0)
- [Receiver/CLI 1.1.3](.github/release/notes-receiver-v1.1.3.md)
- [Receiver/CLI 1.1.2](.github/release/notes-receiver-v1.1.2.md)
- [Receiver/CLI 1.1.1](.github/release/notes-receiver-v1.1.1.md)
- [Receiver/CLI 1.1.0](.github/release/notes-receiver-v1.1.0.md)
- [1.0.1](.github/release/notes-v1.0.1.md)
- [1.0.0](.github/release/notes-v1.0.0.md)
