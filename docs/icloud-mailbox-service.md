# Encrypted iCloud Mailbox service (Beta)

On a Mac, choose **Cloud sync (Beta)** in `health-bridge setup` to receive
records through iCloud Drive without a phone-facing URL. Use the same Apple
Account on your Mac and iPhone. Keep the Mac signed in and awake while
pairing. Direct remains the default. The CLI never switches to Mailbox after
a failed Direct connection.

## Guided setup on a Mac

1. [Download and verify the release and signed Mac helper](#install-and-verify-the-signed-helper).
   If you already installed the receiver, match the release to `health-bridge --version`.
2. If you haven't installed the receiver, [install the verified wheel](#install-the-verified-wheel-and-helper).
   Run `health-bridge setup` in an interactive terminal with Node.js 22 or
   newer. Select **Cloud sync (Beta)**. If asked, enter the folder containing
   the original verified helper zip and manifest. Review the helper
   installation and automatic startup at sign-in separately.
3. Scan the QR code with iPhone Camera. Tap the banner to open
   **Health Bridge for AI**, then tap **Connect**. After pairing, tap
   **Allow Health Access**, choose what to share and tap **Sync Now**.
   Native Mailbox has no Direct manual-code fallback.
4. Run `health-bridge doctor` and check `health-bridge mailbox service status`.
   The Mac can receive records before the iPhone sees an acknowledgment.
   Check **Last transfer confirmed** on the phone. If pairing is pending,
   [retry the same request](#native-url-free-pairing-with-matched-builds).
5. Use `health-bridge devices` to review paired phones. When you're ready
   to grant a local AI client read access, run `health-bridge connect` on
   this Mac. [Review provider access](clients.md) before saving.

The manual helper, service and pairing commands below also work without Node.
For an existing installation, follow [Upgrade or reconfigure](#upgrade-or-reconfigure)
instead of creating a new pairing.

## How Mailbox works

Before iCloud transfer, the app applies application-layer
encryption and a sender signature to the unchanged batch bytes. The user-owned
receiver decrypts and commits accepted batches, then publishes encrypted,
receiver-signed ACKs. The app advances committed progress only after validating
a committed ACK.

The mailbox service keeps that local receiver running for the Mac user who
selected the Beta. It runs the supported `health-bridge receiver start` command
as an optional per-user macOS LaunchAgent. The receiver remains the only owner
of mailbox discovery, import, database writes, and acknowledgements.

The signed macOS ACK helper is **required for Cloud sync (Beta)**, even
when you run the Mailbox receiver in a terminal. Direct, including
Tailscale and Home Wi-Fi, needs neither the helper nor the Mailbox service.

The iCloud container and receiver are owned and operated by the user. The
project developer does not have access to either endpoint or the transmitted
HealthKit records. App Store Connect may remain “Data Not Collected” only while
that developer-no-access boundary remains true.

## Release availability

The [latest Receiver/CLI release](https://github.com/roian6/apple-health-ai-bridge/releases/latest)
contains the IPC publication boundary and its matching signed, notarized helper.
Use all eight files from the same release. For Cloud sync, complete the
[portable proof checks](#verify-published-release-provenance) and
[helper verification on macOS](#verify-the-helper-on-macos) before installing
the helper or stopping an existing service.

Receiver/CLI `1.2.0` and its helper use the legacy file handoff and are not an
IPC-qualified pair. Do not mix wheels and helpers from different releases,
substitute code from `main`, or treat a version number or helper `ready` status
as release qualification.

## Install and verify the signed helper

Choose one signed `receiver-v<VERSION>` tag. Replace `<VERSION>` below with
the numeric part of that tag. Follow the release's verification instructions
and keep all eight files together in a private local directory. Health Bridge
does not silently download them:

- `apple_health_ai_bridge-<VERSION>-py3-none-any.whl`;
- `apple_health_ai_bridge-<VERSION>.tar.gz`;
- `HealthBridgeMailboxAckPublisher-<VERSION>.zip`;
- `HealthBridgeMailboxAckPublisher-<VERSION>.manifest.json`;
- `release-metadata.json`;
- `receiver-build-provenance.intoto.jsonl`;
- `SHA256SUMS`;
- `receiver-final-provenance.intoto.jsonl`.

Do not extract the helper zip yourself. For Mailbox, verify the exact release
asset set and native proofs below before installing the helper.

The expected final result is `{"code": "ready"}`. Structural `verify` is
available on non-macOS hosts for synthetic or downloaded packets. Installation
and removal are macOS-only. On macOS, installation additionally checks the
strict/deep code signature, bundle identity and version/build, required iCloud
and sandbox entitlements, Developer ID publisher and Team ID, a non-device-limited
provisioning profile, secure timestamp, hardened runtime, and fail-closed
Gatekeeper acceptance without exposing raw signing or profile output.

The installer accepts one bounded zip root and rejects traversal, absolute
paths, links, special files, duplicate names, extra roots, and size/count limit
violations. It uses a private sibling staging generation and one no-clobber
directory rename at `~/Library/Application Support/HealthBridge/helpers`, so the
helper app, manifest, and ownership record become visible together. It never
overwrites a foreign or drifted app.

Helper status uses fixed, path-free codes:

| Code | Meaning |
| --- | --- |
| `ready` | The exact owned generation and platform signature checks pass. |
| `not_installed` | No helper generation is installed. |
| `foreign_helper` | The fixed location is partial or has no matching ownership record. |
| `helper_drift` | Owned metadata, app bytes, identity, permissions, or signature changed. |
| `unsupported_host` | Installed-helper inspection is unavailable on this host. |

## Verify published release provenance

These checks work on Linux and macOS. Direct users
return to [Select the verified wheel](setup.md#select-the-verified-wheel) after
checking the proofs and checksums. Only Mailbox requires macOS helper checks.

For Receiver/CLI `1.1.3` and later, verify the two required provenance assets:
`receiver-build-provenance.intoto.jsonl` and
`receiver-final-provenance.intoto.jsonl`. This policy does not change the six
immutable assets of the historical `1.1.2` release.
The new files contain the original GitHub Actions Sigstore bundles, including
signed in-toto/SLSA statements. No separate signature format is needed.

Metadata schema `health_bridge.release.v5` binds the build proof to
`release.yml@refs/heads/main`. Historical v4 packets bind it to
`release.yml@refs/heads/release`. Both bind the final proof to
`publish-release.yml@refs/tags/receiver-v<version>`. Both source and signer digests
must equal the independently verified signed tag's exact commit, not a later
branch HEAD.

The publisher's candidate source receipt binds `source_commit`, `source_tree`,
`source_tag`, and `tag_object` to that identity; candidate artifact verification
also pins its original run and attempt. Before running the commands below,
confirm that `release-metadata.json` declares schema v4 or v5 and that its `git` tag,
tag object, commit, and tree match the verified signed tag and helper manifest.
Stop on any mismatch. These commands verify published artifact proofs; they do
not replace source eligibility, native helper qualification, or candidate
receipt checks. See [release operations](release-operations.md).

Follow [Verify the signed tag](setup.md#verify-the-signed-tag) to obtain the
expected commit and compare its tree with the metadata and helper manifest.
Do not choose the expected commit solely from the downloaded
metadata. From the asset directory, set `tag` to the verified `receiver-v<version>` and
`commit` to its verified 40-character target SHA, then run:

```bash
(
  set -euo pipefail
  trap 'verification_status=$?
    if [ "$verification_status" -eq 0 ]; then
      printf "%s\n" "Release proof verified."
    else
      printf "%s\n" "Release proof FAILED." >&2
    fi
    exit "$verification_status"' EXIT
  if [ -z "${tag:-}" ]; then
    printf "%s\n" "Set the verified receiver tag." >&2
    exit 1
  fi
  if [ -z "${commit:-}" ]; then
    printf "%s\n" "Set the independently verified tag target commit." >&2
    exit 1
  fi
  version="${tag#receiver-v}"
  repository="roian6/apple-health-ai-bridge"
  case "$(jq -er '.schema_id' release-metadata.json)" in
    health_bridge.release.v5) build_ref=refs/heads/main ;;
    health_bridge.release.v4) build_ref=refs/heads/release ;;
    *) exit 1 ;;
  esac
  verify_subject() {
    gh attestation verify "$1" --repo "$repository" \
      --bundle "$2" \
      --signer-workflow "$repository/.github/workflows/$3" \
      --source-ref "$4" --source-digest "$commit" \
      --signer-digest "$commit" --deny-self-hosted-runners \
      --predicate-type https://slsa.dev/provenance/v1
  }
  for subject in \
    "apple_health_ai_bridge-${version}-py3-none-any.whl" \
    "apple_health_ai_bridge-${version}.tar.gz" \
    release-metadata.json; do
    verify_subject "$subject" receiver-build-provenance.intoto.jsonl release.yml \
      "$build_ref"
  done
  for subject in \
    "HealthBridgeMailboxAckPublisher-${version}.zip" \
    "HealthBridgeMailboxAckPublisher-${version}.manifest.json" \
    SHA256SUMS; do
    verify_subject "$subject" receiver-final-provenance.intoto.jsonl publish-release.yml \
      "refs/tags/$tag"
  done
  shasum -a 256 -c SHA256SUMS
)
```

`SHA256SUMS` covers the wheel, sdist, metadata, build-provenance bundle, helper
zip, and helper manifest. It must contain exactly those six unique names, with
neither itself nor the final bundle included. The final bundle independently
authenticates the helper and checksum subjects, avoiding a checksum cycle.
The release workflow additionally enforces exact filenames, sizes, signed
subject sets, and remote bytes; see the [release criteria](../.github/release/criteria.md).
Use a current [GitHub CLI](https://cli.github.com/manual/gh_attestation_verify)
supporting these verification flags. Native proof failure is a release blocker.
These attestations identify the workflow and source; they do not replace the
helper's macOS signing, notarization, and Gatekeeper checks.

Stop unless the command succeeds and prints `Release proof verified.`
For Direct or Home Wi-Fi, [return to wheel selection](setup.md#select-the-verified-wheel)
in the same Bash session. For Mailbox, continue below.

## Verify the helper on macOS

Run this check for both first-time Mailbox installations and upgrades. Direct
users can skip it. Complete the [eight-asset verification](#verify-published-release-provenance)
first. On a Mac with Xcode and `xcrun stapler`, stay in the verified `assets`
directory in the same Bash session. Use the `tag` and `commit` from
[Verify the signed tag](setup.md#verify-the-signed-tag).

The verifier comes from that exact commit in `../source`. It runs with the
matching wheel in an isolated Python environment and installs the new helper
in a temporary home for signature, provisioning, notarization and Gatekeeper
checks. It leaves the installed CLI, helper and service in place.

```bash
: "${tag:?Set the verified receiver tag}"
version="${tag#receiver-v}"
(
  set -euo pipefail
  : "${commit:?Set the verified tag target commit}"
  wheel="./apple_health_ai_bridge-${version}-py3-none-any.whl"
  helper="./HealthBridgeMailboxAckPublisher-${version}"
  test -f "$wheel"
  test -f "$helper.zip"
  test -f "$helper.manifest.json"
  git -C ../source cat-file blob "${commit}:scripts/verify_helper_distribution.py" |
    uv run --no-project --isolated --python 3.11 --with "$wheel" python -I - \
      --archive "$helper.zip" --manifest "$helper.manifest.json"
)
```

**Stop unless the command succeeds and prints `helper distribution verified`.**
On failure, leave the CLI, helper and service unchanged. On success, keep the
files unchanged and continue in the same shell with the appropriate steps.

- For a new installation, [install the wheel and helper](#install-the-verified-wheel-and-helper).
- For an existing installation, skip the first-time steps and
  [replace the installed helper](#replace-the-installed-helper).

## Install the verified wheel and helper

For a first installation only, require `helper distribution verified` from the
[macOS helper check](#verify-the-helper-on-macos) before installing the helper.
Use the same `version` set by that check. Stop if any command fails.

If Homebrew or uv already installed the matching receiver, skip the wheel
install and continue to guided or manual setup below. Otherwise, install
the verified wheel from the current asset directory and check the version.

```bash
: "${version:?Run the macOS helper check first}"
uv tool install "./apple_health_ai_bridge-${version}-py3-none-any.whl" &&
  command -v health-bridge && health-bridge --version
```

**Guided setup.** Return to [guided setup on a Mac](#guided-setup-on-a-mac).
Let the CLI check the selected release folder and request confirmation.
Skip the manual installation and pairing commands below.

**Manual setup.** To install the helper yourself, continue in the same shell.

```bash
: "${version:?Run the macOS helper check first}"
health-bridge mailbox helper verify \
  --archive "./HealthBridgeMailboxAckPublisher-${version}.zip" \
  --manifest "./HealthBridgeMailboxAckPublisher-${version}.manifest.json" \
  --json &&
  health-bridge mailbox helper install \
    --archive "./HealthBridgeMailboxAckPublisher-${version}.zip" \
    --manifest "./HealthBridgeMailboxAckPublisher-${version}.manifest.json" \
    --json &&
  health-bridge mailbox helper status --json
```

Require `{"code": "ready"}` before pairing.

Native URL-free pairing requires a qualified compatible Companion and matching
Receiver/CLI and helper artifacts. Check the release's compatibility and native
qualification before using that path. The owned, ready helper must implement
publication IPC v1, including completion and cancellation publication.
No iPhone wire-format change is required by the IPC transport.

## Native URL-free pairing with matched builds

For a manually managed receiver, use the following commands to create a
private pairing page. Skip this step if guided setup created the invitation.

```bash
: "${HEALTH_BRIDGE_DB:?Set the private local receiver database path}"
: "${HEALTH_BRIDGE_SETUP_PAGE:?Set the private local setup page path}"
: "${HEALTH_BRIDGE_MAILBOX_ROOT:?Set the existing HealthBridgeMailbox/v1 path}"
: "${HEALTH_BRIDGE_ICLOUD_CONTAINER_IDENTIFIER:?Set the matched builds' authorized container identifier}"
health-bridge mailbox helper status --json
health-bridge init --db "$HEALTH_BRIDGE_DB"
health-bridge receiver create-pairing \
  --db "$HEALTH_BRIDGE_DB" \
  --label iPhone \
  --transport icloud-mailbox \
  --mailbox-root "$HEALTH_BRIDGE_MAILBOX_ROOT" \
  --icloud-container-identifier "$HEALTH_BRIDGE_ICLOUD_CONTAINER_IDENTIFIER" \
  --format setup-page \
  --setup-page "$HEALTH_BRIDGE_SETUP_PAGE"
```

Use an existing iCloud container authorized by the matched Mac receiver/helper
and iPhone companion builds. The Mac's existing container `Documents` directory
must be available, and both devices must use the same Apple account for iCloud
Documents. Set `HEALTH_BRIDGE_ICLOUD_CONTAINER_IDENTIFIER` to the exact shared
container identifier from those builds. Set `HEALTH_BRIDGE_MAILBOX_ROOT` to
`$HOME/Library/Mobile Documents/<container identifier with dots replaced by
tilde>/Documents/HealthBridgeMailbox/v1`. The receiver creates the final
`HealthBridgeMailbox/v1` directories under that existing `Documents`
directory. Do not substitute an arbitrary or default container. The private
database and HTML setup page belong in owner-only local directories, not in the
iCloud mailbox.

On supported Macs, every selected Mailbox `receiver create-pairing`, with or without
`--receiver-url`, and every Mailbox `receiver start` runs a helper-owned storage
self-test. Create preflights before transport setup or invitation mutation;
start preflights before key/connection-store creation or server bind. Direct
bypasses this helper check. URL-free create performs one discovery and one
self-test, not a separate pairing-capability probe.

The Receiver sends bounded requests through anonymous stdin/stdout pipes to the
verified helper. Only the helper derives, stages, probes and cleans its private
storage; the Receiver does not access that container or fall back to file
handoff. The Receiver still needs access to its configured provider mailbox.
The helper self-test does not resolve the provider and proves neither provider
availability nor completed publication, cloud upload or iPhone receipt.

The helper accepts one publication at a time. A concurrent call can fail
retryably while that publication is active; the worker retains its request and
retries on a later cycle. The CLI does not wait behind another publication. If
a create-pairing preflight fails during that work, it has not created an
invitation; retry the command after the active publication finishes. This is
not a reason to reset an existing pairing or grant broader filesystem access.

`helper_container_access_denied` means the helper returned a valid request-bound
`storage_access_denied` result for its own private IO. It is not a TCC diagnosis.
Provider denial, unsafe storage, process-launch failure, timeout and malformed
responses remain publication failures, not helper-container permission claims.

Pairing registration can be committed before the helper publishes its
completion. If publication then fails, the receiver reports degraded health
with HTTP 503 and retries the retained request. After resolving the access
failure, restart the receiver process responsible for that setup. For a
foreground receiver, stop and start the same `receiver start` command. For the
LaunchAgent, use `health-bridge mailbox service restart --json`, then confirm
`running_healthy` with `health-bridge mailbox service status --json`. Once the
receiver is running again, use **Retry Pairing** in the companion to retrieve
the completion for the existing request. Don't delete the database or create a
new pairing just because publication failed.

The helper status command must report `{"code": "ready"}`. Readiness verifies
the installed generation and platform checks, not IPC support. New discovery
requires exit 0 and the exact ASCII line
`publication-ipc-v1:ack,pairing,receiver_capabilities,storage_probe` followed by
a newline. Discovery alone does not touch storage. Each operation negotiates
again; support is not cached across helper replacement.

| Receiver / helper | Compatibility |
| --- | --- |
| New / new | Framed IPC and helper-owned private storage; requires native qualification. |
| New / old trusted helper | Explicit `native_helper_upgrade_required`, before invitation mutation or server bind; no legacy fallback or Receiver container IO. |
| Old / new | Native helper retains legacy file/cancellation entrypoints; old Receiver still requires its former container access. This does not provide the repaired boundary. |
| Old / old | Legacy file handoff and its former access requirement. |
| New / missing, foreign or drifted helper | Existing readiness refusal before IPC; no automatic repair. |

Upgrade Receiver and helper together using [Replace the installed helper](#replace-the-installed-helper).
Do not grant Terminal broader access as a substitute for the coordinated update.
Foreground and LaunchAgent publication must each be qualified with the matching
signed artifacts; local tests do not establish production or phone success.

The pairing command writes a private, temporary single-use setup page.
Native setup pages do not offer the HTTP server/manual-code
fallback. Treat the page, QR code, and setup link as private invitation
material. Don't place them in chat, logs, Git, or a web server, and delete the
local page after pairing.

Before scanning the page, run one receiver worker and leave it running, or use
an already running mailbox service. For a foreground worker, use the same DB,
mailbox root, and container:

```bash
health-bridge receiver start \
  --db "$HEALTH_BRIDGE_DB" \
  --mailbox-root "$HEALTH_BRIDGE_MAILBOX_ROOT" \
  --icloud-container-identifier "$HEALTH_BRIDGE_ICLOUD_CONTAINER_IDENTIFIER"
```

The foreground command stays active while the receiver serves locally and
checks the mailbox. Do not start a second foreground receiver if the existing
service is running. Open the private page on a trusted screen. Scan the QR
code with iPhone Camera, tap the banner to open Health Bridge for AI and tap
**Connect**. After pairing, tap **Allow Health Access**, choose the types to
share and tap **Sync Now**. Check the imported metrics locally.

```bash
health-bridge query synced-metrics --db "$HEALTH_BRIDGE_DB"
```

A new invitation expires after 20 minutes. If the receiver has already
committed that exact request but the companion missed its completion, use the
companion's Retry Pairing flow. The receiver can return the identical committed
completion for that exact request after invitation expiry. Expiry does not let
an uncommitted request enroll later.

Cancellation is signed and confirmation-dependent. If request publication may
have started, the companion keeps its pending authority until it receives and
verifies the receiver's signed cancellation confirmation. If the Mac or iCloud
is unavailable, cancellation can remain pending. The app's local pending-state
cleanup does not remove the provider's pairing files; this flow has no automatic
bootstrap-file cleanup. iCloud mailbox delivery and confirmation are
best-effort and may be delayed by iCloud and iOS scheduling.

## URL-based setup alternative

For compatible builds that use a receiver URL, flag-based
`health-bridge setup` requires `--receiver-url`. Use the following alternative
only for that workflow.

```bash
: "${HEALTH_BRIDGE_RECEIVER_URL:?Set the exact phone-reachable /v1/batches URL}"
: "${HEALTH_BRIDGE_DB:?Set the private local receiver database path}"
: "${HEALTH_BRIDGE_SETUP_PAGE:?Set the private local setup page path}"
: "${HEALTH_BRIDGE_MAILBOX_ROOT:?Set the existing HealthBridgeMailbox/v1 path}"
: "${HEALTH_BRIDGE_ICLOUD_CONTAINER_IDENTIFIER:?Set the authorized container identifier}"
health-bridge setup \
  --receiver-url "$HEALTH_BRIDGE_RECEIVER_URL" \
  --db "$HEALTH_BRIDGE_DB" \
  --setup-page "$HEALTH_BRIDGE_SETUP_PAGE" \
  --transport icloud-mailbox \
  --mailbox-root "$HEALTH_BRIDGE_MAILBOX_ROOT" \
  --icloud-container-identifier "$HEALTH_BRIDGE_ICLOUD_CONTAINER_IDENTIFIER"
```

The URL must be the configured private route for `/v1/batches` and reachable
from the phone. Direct remains the default transport, and a Direct failure
does not select mailbox delivery automatically.

## Before installing the service

Complete mailbox setup first. You need these existing paths:

- the absolute path to the `health-bridge` executable;
- the private receiver SQLite database;
- the selected iCloud container's `HealthBridgeMailbox/v1` directory.

The executable, database, mailbox directory, and their parent directories must
not use symlink traversal or group/world-writable permissions. The database and
mailbox must belong to the current user. Validation fails closed without
repairing or replacing unsafe paths.

Validate the inputs without installing or starting anything:

```bash
health-bridge mailbox service validate \
  --executable /absolute/path/to/health-bridge \
  --db "$HEALTH_BRIDGE_DB" \
  --mailbox-root "$HEALTH_BRIDGE_MAILBOX_ROOT" \
  --icloud-container-identifier "$HEALTH_BRIDGE_ICLOUD_CONTAINER_IDENTIFIER" \
  --json
```

A valid result is `{"code": "valid"}`. Structural validation is available on
non-macOS hosts, but all lifecycle operations are macOS-only.

## Install and operate

Installation is always explicit. On the Mac user account that owns the receiver
data, run the same arguments with `install`:

```bash
health-bridge mailbox service install \
  --executable /absolute/path/to/health-bridge \
  --db "$HEALTH_BRIDGE_DB" \
  --mailbox-root "$HEALTH_BRIDGE_MAILBOX_ROOT" \
  --icloud-container-identifier "$HEALTH_BRIDGE_ICLOUD_CONTAINER_IDENTIFIER" \
  --json
```

The installed plist contains only a stable public service label, the absolute
executable and private service-config paths, and bounded launch policy. Database
paths, mailbox paths, container identifiers, bearer tokens, pairing links, and
health values are not written to the plist or status output.

`install` is create-only and idempotent for an identical owned generation. It
does not rewrite an existing service when executable paths or generated service
artifacts change. If first-install publication or bootstrap fails, files created
by that attempt are retired from their active names with an exclusive rename and
scrubbed through their retained file descriptors. The same install can be
retried. Empty owner-only recovery markers and directories may remain.

## Upgrade or reconfigure

For a [verified Receiver upgrade](setup.md#upgrade-the-receiver), follow
[Replace the installed helper](#replace-the-installed-helper). If you chose
Cloud sync in guided setup, keep the original LaunchAgent files in place.
After you update the receiver and its matching helper, `health-bridge update`
uses the saved configuration to refresh the service and client paths. It does
not download a wheel or replace the helper. If you already replaced the service
manually, guided setup cannot verify that generation. Leave it in place and
review its configuration as a manually managed service.

For a manually managed installation, service reconfiguration and helper
replacement are separate operations. To change an existing service's
executable path, receiver path,
mailbox selection, or generated service-artifact version without replacing the
helper, use the service `upgrade` command:

```bash
health-bridge mailbox service upgrade \
  --executable /absolute/path/to/new/health-bridge \
  --db "$HEALTH_BRIDGE_DB" \
  --mailbox-root "$HEALTH_BRIDGE_MAILBOX_ROOT" \
  --icloud-container-identifier "$HEALTH_BRIDGE_ICLOUD_CONTAINER_IDENTIFIER" \
  --json
```

Upgrade first verifies the currently installed plist, configuration, and
ownership record against their stored generation. It never replaces a foreign
or drifted manifest. If the previous LaunchAgent is loaded, upgrade requires a successful
bootout, replaces only the owned service artifacts through no-clobber,
directory-bound publication, and bootstraps the new generation. Replaced active
names are moved to private recovery names rather than deleted. A failed bootstrap
restores the previous artifact bytes and
attempts to reactivate the previous LaunchAgent. `upgraded` reports a changed generation.
`already_current` reports an idempotent request. The fixed
`upgrade_recovery_required` error means automatic rollback or reactivation did
not complete and the owned service state needs operator inspection.

The service `upgrade` command changes only the LaunchAgent and its service
configuration. It does not install or replace the signed helper. Installing a
different helper generation over an occupied helper location returns
`{"code": "foreign_helper"}` and leaves that generation untouched. The
`helper install` command is create-only, except that reinstalling the exact
already-owned release is idempotent.

## Replace the installed helper

Keep the existing service or foreground Receiver running until the
[macOS helper check](#verify-the-helper-on-macos) succeeds and prints
`helper distribution verified`. Continue in the same shell and asset directory.

Record the exact executable, database, mailbox and container values.
Stop receiving before updating the CLI. Use only the instructions for your
installation.

**Guided Cloud sync**. Use the existing CLI to check the service. This
also works with earlier releases that lack the top-level `update` command.

```bash
health-bridge mailbox service status --json
```

Confirm that this is the guided service for the recorded installation.
Expect `running_healthy` (exit 0) or `installed_inactive` (exit 1). Stop if ownership
or identity is uncertain or you see any other status. Check the registration
in your current login session with
`launchctl print "gui/$(id -u)/dev.healthbridge.companion"`.
An inactive service can still be registered. If registered, verify that
the program and service configuration paths match your installation, then
unload it without removing any files.

```bash
launchctl bootout "gui/$(id -u)/dev.healthbridge.companion"
```

Skip bootout only if launchctl confirms the service is already unloaded.
Confirm it is unloaded and service status reports `installed_inactive`.
Stay signed in throughout the upgrade so login does not reload the old
service. Do not run `mailbox service
uninstall`, `install` or `upgrade` for a guided installation. Recreating the
files, even with the same settings, breaks the saved ownership check.

**Manually managed service**. Stop the service and remove its configuration
with the current CLI. Keep your recorded settings for reinstallation.

```bash
health-bridge mailbox service uninstall --json
```

**Foreground receiver**. Stop it in its terminal.

With the Receiver stopped, confirm that no process is using the database at
`$HEALTH_BRIDGE_DB`. Before updating the CLI or running `health-bridge init`,
use your established SQLite backup procedure to create and verify an owner-only
backup of that database, including any SQLite sidecar files that remain. Do not
copy a live database. If you cannot verify the backup, stop here and leave the
Receiver stopped. Keep the verified pre-upgrade backup for rollback; a copy
made after schema migration is not a pre-upgrade backup.

Update the Receiver/CLI before checking the helper. For Homebrew, upgrade
the formula and confirm that `health-bridge --version` matches the verified
release. For uv, install the verified wheel from the asset directory.

```bash
: "${version:?Set the verified matching release version}"
uv tool install --force "./apple_health_ai_bridge-${version}-py3-none-any.whl"
```

Only after that update succeeds, verify the new helper assets with the updated
CLI. Verification rejects a helper whose release version differs from the
installed CLI:

```bash
health-bridge mailbox helper verify \
  --archive "./HealthBridgeMailboxAckPublisher-${version}.zip" \
  --manifest "./HealthBridgeMailboxAckPublisher-${version}.manifest.json" \
  --json
```

After verification succeeds, confirm the current helper is ready, retire that
exact owned helper generation to quarantine, and install the verified helper
from the same Receiver/CLI release:

```bash
health-bridge mailbox helper status --json
health-bridge mailbox helper uninstall --json
health-bridge mailbox helper install \
  --archive "./HealthBridgeMailboxAckPublisher-${version}.zip" \
  --manifest "./HealthBridgeMailboxAckPublisher-${version}.manifest.json" \
  --json
health-bridge mailbox helper status --json
```

No helper `upgrade` command exists. Wait for helper status to report
`{"code": "ready"}`. Keep receiving stopped while you complete the
[Receiver/CLI upgrade](setup.md#upgrade-the-receiver).

**Guided Cloud sync**. Preview the changes with the new CLI. Check the old
and new executable paths and the service and client settings. If anything
looks unfamiliar, leave the receiver stopped.

```bash
health-bridge update --json
```

After review, apply the changes. The command upgrades the existing database
if necessary and keeps the service unloaded.

```bash
health-bridge update --apply
```

Continue only after the update succeeds. If the receiver was running before
the upgrade and you want to resume, start it explicitly and verify its status.
Skip the manual installation steps below.

```bash
health-bridge mailbox service restart --json
health-bridge mailbox service status --json
```

**Manually managed service or foreground receiver**. Initialize the existing
database. Use the same `HEALTH_BRIDGE_DB` path you backed up before upgrading.

```bash
health-bridge init --db "$HEALTH_BRIDGE_DB"
```

If initialization fails, leave the Receiver stopped. Once it succeeds, restart
the original foreground command or reinstall the manually managed service
with the recorded values and the new executable.

```bash
health-bridge mailbox service install \
  --executable /absolute/path/to/health-bridge \
  --db "$HEALTH_BRIDGE_DB" \
  --mailbox-root "$HEALTH_BRIDGE_MAILBOX_ROOT" \
  --icloud-container-identifier "$HEALTH_BRIDGE_ICLOUD_CONTAINER_IDENTIFIER" \
  --json
health-bridge mailbox service status --json
```

For an owned service, require `running_healthy`. An IPC-qualified release must
also pass IPC discovery and the helper-owned self-test at startup. The stock
1.2.0 release uses the legacy handoff and does not perform those IPC checks.

Service uninstall stops the loaded LaunchAgent and removes only its verified
owned service artifacts. It does not remove the receiver database, mailbox,
encryption keys, pairing state, or HealthKit data. Helper uninstall requires the
installed generation to pass its ownership and platform checks, then atomically
moves it to a private `.helpers-retired-*` quarantine. If service uninstall
reports manifest drift, helper status is not `ready`, or helper uninstall
fails, stop there. Do not delete, extract over, or manually move either
generation.

Helper replacement is not one atomic transaction with the service. A failed
helper install does not restore the quarantined helper or restart the service;
leave receiving stopped and the quarantine untouched while resolving the
failure. Service `upgrade` has a separate rollback for service artifacts, but
it is not a helper rollback command. There is no supported command to restore a
quarantined helper generation.

For an existing pairing, native capability is separate from helper `ready`
status and version. A qualified updated Receiver/helper may publish its signed
capability declaration during an ordinary eligible maintenance pass, as
described in [Receiver capability declaration](#receiver-capability-declaration).
Helper replacement does not require new pairing or key creation. Do not run
`receiver create-pairing` as an upgrade check; it creates a new invitation.
Continue to require the documented matched-build and native qualification
before relying on URL-free pairing.

Check the service with:

```bash
health-bridge mailbox service status --json
```

Status returns one fixed code:

| Code | Meaning |
| --- | --- |
| `not_installed` | No Health Bridge mailbox service files exist. |
| `installed_inactive` | Owned service files exist, but launchd reports no running service. |
| `running_healthy` | launchd reports a running service and the local receiver health check is healthy. |
| `degraded_retryable` | The service is running but local mailbox health is temporarily unavailable or retryable. |
| `terminal_failed` | The local receiver reports a terminal mailbox failure. |
| `helper_not_ready` | The owned service exists, but the signed helper is not installed. |
| `helper_drift` | The helper location, ownership record, bytes, identity, or signature drifted. |
| `manifest_drift` | Service ownership, contents, topology, or permissions no longer match. |

Only `running_healthy` exits with status 0. Other status states exit 1 so scripts
cannot mistake degraded or drifted supervision for a healthy receiver.

With `--json`, successful results, status results, and lifecycle errors all use
the single object shape `{"code": "fixed_code"}` on standard output. Errors exit
nonzero and do not add path-bearing diagnostics or raw launchctl output. Without
`--json`, failures use a fixed privacy-safe message on standard error.

Request one bounded restart and recovery sequence with:

```bash
health-bridge mailbox service restart --json
```

The result is `restarted` when launchd accepts the direct restart. After a
failed kickstart, recovery inspects the service first. A loaded service must
boot out successfully before one bootstrap and kickstart; an unregistered
service skips bootout and bootstraps once. A failed required bootout stops
recovery. Failed or timed-out launchd operations return fixed privacy-safe
errors and never print raw launchctl output.

## Uninstall

**Guided installation.** Run `health-bridge uninstall --json` to preview
the components the CLI can verify and remove. Review the plan and confirm
with `health-bridge uninstall` in a terminal, or use
`health-bridge uninstall --apply` in a script. The command retains your
local database, paired phone keys, private backups, iCloud contents and
signed helper. To restore receiving, run `health-bridge setup` and explicitly
choose restoration.

**Mailbox service only (manual installations only).** Use the narrower
service command when replacing the helper or managing the LaunchAgent
separately. For guided Cloud sync upgrades, [keep the existing service
files in place](#replace-the-installed-helper).

```bash
health-bridge mailbox service uninstall --json
```

Uninstall is idempotent. It retires only the exact Health Bridge-owned plist,
private service configuration, ownership record, and service logs from their
active service names. Verified sensitive content is scrubbed through retained
file descriptors. Empty owner-only retirement markers and directories may
remain. Uninstall does not delete the receiver database, mailbox, encryption
keys, pairing state, or any Apple Health data. Drifted or foreign files are left
untouched for manual inspection.

Uninstall verifies only the owned service artifacts. It still works if the
saved executable, receiver database, or mailbox directory was moved or deleted;
it never recreates or deletes those receiver-data locations.

After uninstalling the service, retire the helper only if its exact owned
generation still verifies:

```bash
health-bridge mailbox helper uninstall --json
```

The result is `uninstalled` or `already_uninstalled`. Uninstall atomically
removes the verified generation from the active `helpers` path and preserves it
under a private `.helpers-retired-*` quarantine name; it never recursively
deletes helper bytes automatically. Foreign or drifted content is not deleted.
The helper command does not delete the receiver database, mailbox contents,
keys, pairing state, or Apple Health data. Quarantined generations may be
reviewed and removed manually only after the user confirms no concurrent process
owns them.

## Synthetic structural check

The following check uses only empty synthetic files and does not install a
service:

```bash
SYNTH_HOME="$(mktemp -d)"
SYNTH_CONTAINER="iCloud~dev~example~HealthBridgeCompanion"
mkdir -p "$SYNTH_HOME/bin" "$SYNTH_HOME/private"
mkdir -p "$SYNTH_HOME/Library/Mobile Documents/$SYNTH_CONTAINER/Documents/HealthBridgeMailbox/v1"
printf '#!/bin/sh\nexit 0\n' >"$SYNTH_HOME/bin/health-bridge"
touch "$SYNTH_HOME/private/health.sqlite"
chmod 700 "$SYNTH_HOME" "$SYNTH_HOME/bin" "$SYNTH_HOME/private"
chmod 700 "$SYNTH_HOME/bin/health-bridge"
chmod 600 "$SYNTH_HOME/private/health.sqlite"
find "$SYNTH_HOME/Library" -type d -exec chmod 700 {} +
HOME="$SYNTH_HOME" health-bridge mailbox service validate \
  --executable "$SYNTH_HOME/bin/health-bridge" \
  --db "$SYNTH_HOME/private/health.sqlite" \
  --mailbox-root "$SYNTH_HOME/Library/Mobile Documents/$SYNTH_CONTAINER/Documents/HealthBridgeMailbox/v1" \
  --icloud-container-identifier iCloud.dev.example.HealthBridgeCompanion \
  --json
```

This check proves rendering and filesystem validation only. It is not evidence
of a real macOS launchd lifecycle or physical iPhone/iCloud delivery.

## Receiver capability declaration

The Receiver uses the same capability body as Direct HTTP, carried in the signed
`receiver-capabilities.json` file at the existing paired device root. The native
helper stores only this fixed metadata target; its ACK and pairing publication
paths remain immutable. The declaration is bounded to 8,192 bytes and uses the
existing Receiver signing key and connection identity.

Publication runs after ordinary importer/ACK work in an existing eligible
maintenance pass. Unchanged bytes do not cause a rewrite; changed bytes use a
coordinated atomic replacement. A metadata failure, including an unsupported
older helper, does not make the Mailbox worker terminal or invalidate an ACK.
Retries use the next existing maintenance opportunity.

An updated Receiver and compatible helper can declare support to an existing
pairing without resetting keys, sending a dummy batch or re-pairing. An active
Mailbox client reads the file even if inactive HTTP settings remain saved. File
propagation and app wake are eventual: this is the last authenticated declaration
available locally, not a heartbeat, live revocation proof or receipt. See the
[capability contract](receiver-capabilities.md) for the signature, compatibility
and unknown-support rules. Actual iCloud provider delivery and signed component
distribution remain separate from isolated source tests.
