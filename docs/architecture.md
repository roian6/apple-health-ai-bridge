# Architecture and trust boundaries

Apple Health AI Bridge is a local bridge between HealthKit and agent-readable tools. It is not a hosted health service.

## Data path

```text
iPhone HealthKit
  -> iOS companion
  -> user-owned receiver
  -> local SQLite database
  -> read-only CLI / MCP
  -> Hermes, OpenClaw, or another local agent
```

The companion asks HealthKit for read permission only. The receiver accepts authenticated batches from paired devices and stores normalized records in SQLite. The CLI and MCP server expose fixed, bounded read-only queries over that store.

## Components

| Component | Role |
| --- | --- |
| iOS companion | Reads allowed HealthKit records, protects receiver credentials in Keychain, queues failed uploads, and sends foreground or automatic batches. |
| Receiver | Runs on user-owned infrastructure, validates device credentials, ingests batches, and writes SQLite rows. |
| SQLite store | Keeps sources, type codes, time windows, sync runs, tombstones, and redacted cursor metadata. |
| Setup CLI | Creates the private store and pairing page, prepares the receiver, emits a client-neutral stdio MCP descriptor, and optionally runs installed client adapters. |
| MCP server | Exposes fixed read-only health observation tools. It does not provide raw SQL access. |

## Unified HealthKit scope

The product has one read scope: every implemented HealthKit type available on the current iOS runtime. The same set drives the native authorization request, foreground sync, observer registration, scheduled background refresh, and launch catch-up.

The code uses different **sync strategies**, not product tiers:

- steps use a dedicated anchored lane;
- workouts use a dedicated anchored lane;
- sleep uses a correction-aware anchored lane;
- supported quantity types use the generic anchored quantity lane.

Those implementation paths do not create “basic” and “additional” user scopes. Apple’s authorization sheet remains the only per-type allow/deny interface.

A type can produce records only when the companion implements its reader and payload mapping, the current runtime can construct the HealthKit object type, and the user grants read access. Unsupported, unavailable, denied, or absent data remains unknown rather than being fabricated.

`Sync Now` attempts the complete runtime-supported set and may perform historical catch-up. Automatic paths prioritize recent changes and use bounded fallback windows where no cursor exists. iOS controls whether and when background execution occurs, so automatic delivery is eventually complete rather than guaranteed to be immediate. Force-quitting the iOS app may suspend background delivery until the user opens it again.

Daily activity aggregates remain an internal derived projection. They use HealthKit statistics for completed local-day totals such as steps, distance, energy, exercise time, stand time, flights, and basal energy. In-progress local-day statistics are not published as daily totals; current-day raw, source-attributed samples remain separate. These aggregates are not a second user-selectable sync scope.

## Pairing and authorization boundary

Pairing invitations are temporary and single-use. Redemption produces a device credential stored in the iOS Keychain and hashed by the receiver.

The current receiver is a **single-user store**. Every active paired device credential authorizes writes to that whole store; the device mapping supports lifecycle and revocation but is not a multi-tenant data-isolation boundary. A hosted relay, shared receiver database, or mutually untrusted devices would require a new principal and namespace design before release.

## Delivery and recovery

Uploads enter a private ordered outbox. Direct is the default transport. Encrypted iCloud Mailbox is an explicit opt-in, Mac-only Beta, and a Direct failure never causes an automatic transport fallback.

Automatic Direct sync combines independent quantity changes and groups empty coverage observations into separate batch v1 files. Each file preserves the original observation windows and carries a private ledger of the progress it can commit. A successful HTTP response commits the group. Incomplete coverage stays pending until a later read provides evidence.

The app sends ready files during a bounded execution window. When work remains, it can request a network-connected background processing opportunity and schedule up to three independent file uploads with iOS. Updates to the same type or cursor wait for earlier work, including raw Steps before daily totals. Sleep transitions, Workouts, deletions and Nutrition keep their own delivery boundaries. Older queued files retain their original order. Actual delivery time depends on iOS execution opportunities and receiver availability.

The version 3 Direct ledger binds checkpoints to the ordered payload digests. Released single-type queues remain readable. Preview builds that wrote version 2 must finish all uploads and save acknowledged progress before upgrading. The app holds those preview queues because it cannot verify their original checkpoints. Before downgrading from version 3, use the current app to drain the queue and finalize every acknowledged checkpoint. An empty upload queue alone does not confirm that checkpoint recovery has finished.

For mailbox delivery, the app applies application-layer encryption and a sender signature before publishing to the user's iCloud container. The user-owned receiver decrypts and commits accepted batches before publishing an encrypted, receiver-signed ACK. The app advances committed progress only after validating a committed ACK. Failed or interrupted deliveries remain queued and retry in order on their selected transport.

Cursorless automatic reads may send a bounded recent window but do not silently consume the wider foreground backfill. Status surfaces expose cursor metadata and sync outcomes without exposing opaque cursor values.

### Sleep corrections

Sleep sessions are derived from child HealthKit samples, so the companion keeps a private, backup-excluded manifest and transition journal. It advances the opaque HealthKit sleep anchor only after the exact correction or deletion payload has been accepted by the receiver.

Each installation uses a separate sleep source key and a Keychain-backed ordered reset epoch. The receiver rejects older reset epochs and ignores an already-authoritative equal epoch, preventing delayed baselines from replacing newer state. Empty baselines never delete prior data until a non-empty authoritative baseline for that epoch arrives.

During a user-confirmed private-state reset, deletion occurs only after upload admission is closed, active transfers are drained, the connection generation is revalidated, and the durable clear intent is persisted. Launch recovery finishes an interrupted clear before automatic sync resumes.

## Agent boundary

MCP tools expose:

- redacted bridge status;
- supported and synced metric catalogs;
- bounded time-series observations;
- workouts, sleep summaries, and daily summaries;
- source provenance and missing-data caveats.

They do not expose raw SQL, pairing material, bearer tokens, token hashes, opaque cursor values, or clinical recommendations.

## Deployment boundary

- Continuous sync away from home requires a stable phone-reachable private HTTPS route to the user-owned receiver.
- Tailscale Serve is documented for people who already use Tailscale; an agent-assisted private HTTPS ingress is the provider-neutral alternative.
- The Direct transport is the default. Within Direct setup, LAN-only access is a deliberate local-only routing fallback rather than the primary away-from-home path.
- For private HTTPS routes, keep the receiver on loopback behind the proxy or tunnel. Route C deliberately uses a non-loopback LAN bind and must never be port-forwarded. Do not expose port `8765` or the pairing page directly to the public internet.
- Plain LAN HTTP exposes health payloads and the device credential to that network while in transit.
- SQLite is protected by owner-only filesystem permissions, not by an application-level database encryption layer.
- The project includes no telemetry, advertising, hosted relay, hidden cloud upload, or third-party AI call by default.
- The developer does not operate or have access to the user's receiver or iCloud container. The App Privacy “Data Not Collected” posture depends on preserving that boundary.

## Operational limits

`health-bridge setup` prepares the receiver command and private pairing material but does not silently install or enable an operating-system service. Users who explicitly select Encrypted iCloud Mailbox (Beta) may separately install its optional per-user macOS LaunchAgent. Hosted infrastructure remains outside the current scope.
