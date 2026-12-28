# Install or upgrade Receiver/CLI 1.4.0

Use the files from [Receiver/CLI 1.4.0](https://github.com/roian6/apple-health-ai-bridge/releases/tag/receiver-v1.4.0). This release works with [Health Bridge for AI 1.2.4](https://apps.apple.com/us/app/health-bridge-for-ai/id6786152806) (build 64) on the App Store and Batch Protocol `health_bridge.batch.v1` (`1.0.0`). You can keep an existing pairing.

Use a Mac or Linux computer with Python 3.11 or newer. Install Node.js 22 or newer for guided screens. For scripts or terminals without prompts, see [Noninteractive use](#noninteractive-use). If your shell cannot find the installed command, [check your PATH](setup.md#before-you-start).

- **First installation** · Verify the release, then choose [Direct](#direct) or [Cloud sync on a Mac](#mailbox).
- **Already syncing** · Verify the release, then follow [Upgrade an existing Receiver](#upgrade-an-existing-receiver). Leave the iPhone app installed.

## Verify the release

Use Bash in a new private directory. You’ll need Git with SSH signature support, an authenticated GitHub CLI with `gh attestation verify`, `jq` and `uv`. Run each block from that directory and stop if a check fails.

The following commands trust the maintainer's SSH signing keys registered on GitHub. Check the signer and download all eight assets from the signed tag.

```bash
(
  set -euo pipefail
  umask 077
  repo=roian6/apple-health-ai-bridge
  tag=receiver-v1.4.0
  git clone --no-checkout --single-branch --branch "$tag" "https://github.com/$repo.git" source
  gh api users/roian6/ssh_signing_keys --jq '.[] | "roian6 \(.key)"' > allowed_signers
  signed_tag=$(git -C source -c gpg.format=ssh -c gpg.ssh.allowedSignersFile="$PWD/allowed_signers" \
    verify-tag --format='%(tag)' "refs/tags/$tag")
  test "$signed_tag" = "$tag"
  git -C source checkout --detach "$tag^{commit}"
  gh release download "$tag" --repo "$repo" --dir assets
  gh api "repos/$repo/releases/tags/$tag" > release.json
  jq -e --arg tag "$tag" '.tag_name == $tag and .immutable and (.draft == false) and (.prerelease == false)' release.json
)
```

The `assets` directory must contain exactly these files.

- `apple_health_ai_bridge-1.4.0-py3-none-any.whl`
- `apple_health_ai_bridge-1.4.0.tar.gz`
- `release-metadata.json`
- `receiver-build-provenance.intoto.jsonl`
- `HealthBridgeMailboxAckPublisher-1.4.0.zip`
- `HealthBridgeMailboxAckPublisher-1.4.0.manifest.json`
- `SHA256SUMS`
- `receiver-final-provenance.intoto.jsonl`

Use the verifier from the signed checkout. It matches the release metadata and helper manifest to the tag object, commit and tree, checks all six entries in `SHA256SUMS` and verifies both GitHub attestations against the same commit. The build proof binds the wheel, source distribution and metadata to `release.yml` on `refs/heads/main`. The final proof binds the helper ZIP, manifest and checksums to `publish-release.yml` on `refs/tags/receiver-v1.4.0`.

```bash
(
  set -euo pipefail
  cd source
  tag=receiver-v1.4.0
  asset_digest() {
    jq -er --arg name "$1" '.assets[] | select(.name == $name) | .digest | sub("^sha256:"; "")' ../release.json
  }
  uv run --locked python scripts/release_tools.py verify-final \
    --repo . --dist-dir ../assets --tag "$tag" \
    --tag-object "$(git rev-parse "$tag^{tag}")" \
    --commit "$(git rev-parse HEAD)" --tree "$(git rev-parse 'HEAD^{tree}')" \
    --helper-sha256 "$(asset_digest HealthBridgeMailboxAckPublisher-1.4.0.zip)" \
    --helper-manifest-sha256 "$(asset_digest HealthBridgeMailboxAckPublisher-1.4.0.manifest.json)"
)
```

PyPI Trusted Publishing is configured for a separate upload of the verified wheel and source distribution. Publishing on GitHub does not confirm PyPI availability. The Mac helper comes from GitHub.

## Direct

For a new Receiver, install the verified wheel and check that the command reports `health-bridge 1.4.0`.

```bash
uv tool install ./assets/apple_health_ai_bridge-1.4.0-py3-none-any.whl &&
  health-bridge --version
```

Run `health-bridge setup` on the computer that will store your records.

1. Choose **Direct connection** for private HTTPS. Select Tailscale Serve or enter your own [private proxy address](setup.md#what-the-receiver-url-means) ending in `/v1/batches`. Keep existing private paths intact. **Home Wi-Fi only** uses unencrypted HTTP and should be used only on a trusted, isolated network.
2. Choose background receiving or run the displayed command in a second terminal and leave it open. Receiving pauses while the computer sleeps.
3. [Pair your iPhone](#pair-the-iphone). If you pause, run `health-bridge setup` again under the same account.

## Mailbox

Cloud sync (Beta) uses Encrypted iCloud Mailbox on a Mac with iCloud Drive and the same Apple Account on both devices. It needs the signed 1.4.0 helper. Direct never switches to Cloud sync automatically.

### Verify the helper

After [release verification](#verify-the-release), use the signed checkout on a Mac with Xcode and `xcrun stapler`. This checks a temporary installation for the Developer ID signature, provisioning, hardened runtime, secure timestamp, stapled notarization ticket and Gatekeeper acceptance. Require `helper distribution verified` before changing the installed service or helper.

```bash
(
  cd source && uv run --locked python scripts/verify_helper_distribution.py \
    --archive ../assets/HealthBridgeMailboxAckPublisher-1.4.0.zip \
    --manifest ../assets/HealthBridgeMailboxAckPublisher-1.4.0.manifest.json
)
```

### First installation

Install the verified wheel using the first command under [Direct](#direct), then run `health-bridge setup` and select **Cloud sync (Beta)**. If prompted, choose the `assets` folder containing the original ZIP and manifest. Approve the helper and automatic startup separately. Keep the Mac awake and signed in while you [pair your iPhone](#pair-the-iphone).

## Pair the iPhone

Scan the private QR code with iPhone Camera. Open Health Bridge for AI, tap **Connect**, then **Allow Health Access**. Choose what to share and tap **Sync Now**. For Direct, you can also enter the server address and invitation code in the app. Cloud sync requires the QR code. Keep pairing details off shared screens and out of logs.

## Upgrade an existing Receiver

Let pending transfers finish. Record your database path, how you start the Receiver and any private network settings. Keep your credentials and phone pairing. If you use Cloud sync, [verify the helper](#verify-the-helper) first.

Set `HEALTH_BRIDGE_DB` to the recorded absolute database path. Run `health-bridge status --db "$HEALTH_BRIDGE_DB" --json` and note `latest_sync.sync_run_id` and `latest_sync.finished_at` if present.

**Mailbox upgrades** · From the directory used for verification, run `cd assets` and set `version=1.4.0`. Confirm that `HEALTH_BRIDGE_DB` still points to the recorded database. In that same shell, follow [Replace the installed helper](icloud-mailbox-service.md#replace-the-installed-helper) for your service type. A guided installation needs its saved service files. Removing and recreating them can break ownership checks. If `doctor` reports `external_mailbox_running`, it found a separately managed Mac job. That confirms only that the job is running. Review its actual database and settings with its owner before changing anything.

**Direct upgrades** · Stop the Receiver and close clients that use the database. For a guided background Receiver use `health-bridge stop`. For an independently managed Receiver use your existing service manager or terminal. Verify a private SQLite backup of the idle database, including any remaining sidecar files, before installing the wheel.

```bash
uv tool install --force ./assets/apple_health_ai_bridge-1.4.0-py3-none-any.whl &&
  health-bridge --version
```

Check for `health-bridge 1.4.0`, then follow the path that matches your installation.

- **Guided** · Run `health-bridge update` to review and refresh saved paths and settings. It uses the package you installed. Start a stopped background Receiver with `health-bridge start` when ready, or relaunch the original foreground command.
- **Independently managed** · Run `health-bridge init --db "${HEALTH_BRIDGE_DB:?Set the existing database path}"` while stopped to apply migrations. Restart with your original settings. Do not create a new pairing.

Database checks now tolerate a temporary SQLite file disappearing during normal cleanup. If a check still fails, keep the backup and queued uploads. Never delete database lock or journal files to clear an error.

**Rollback** · Restoring the pre-upgrade backup removes transfers confirmed since that backup. The phone may already have removed those uploads from its queue. Stop receiving and save a private copy of the upgraded database before restoring the verified backup and running older software.

## Confirm receipt

Run `health-bridge doctor` and `health-bridge devices`. If a paired phone appears in diagnostics but `devices` reports `verification_pending`, run `health-bridge setup` to finish the interrupted Direct check and try again.

Tap **Sync Now** and look for **Last transfer confirmed** on the iPhone. After an upgrade, rerun the status command against the same database and verify that `latest_sync.status` is `succeeded` with a newer run ID and completion time, or a first successful run if there was none before.

Check the [received records](setup.md#verify-the-first-sync) on the computer. A running service or a successful client check alone cannot confirm a transfer from a particular phone.

## Connect a local AI app

Run `health-bridge connect` on the Receiver computer. Review the selected profile, the data access it grants and the provider’s privacy settings. Reload the app after saving. The [client guide](clients.md) includes manual steps and explains why Claude Duet and Gemini Agent cannot use the local connection directly.

Use `health-bridge disconnect` to remove an unchanged entry created by the CLI. Remove manual entries in the app itself. Neither action disconnects your iPhone.

## Noninteractive use

Scripts can use [setup flags](setup.md#set-up-direct-with-flags) and [client options](reference/cli.md#local-ai-connections) without Node.js. Flag-based setup creates a private pairing page. Run the returned Receiver command separately. Keep output private.

```bash
health-bridge doctor --json
health-bridge devices --json
health-bridge update --json
health-bridge uninstall --json
```

The last two commands preview changes. Review the plan before adding `--apply`. The same preview rule applies to `connect` and `disconnect` with explicit client options. Other commands, including setup, can change local state even with `--json`.

## Remove or restore guided setup

Run `health-bridge uninstall` and review what the CLI owns. **Keep setup** is the default. Confirming removal keeps the database, paired phone keys, private backups and Mac helper. To resume receiving, run `health-bridge setup` and choose **Restore receiving setup**. Reconnect local clients separately.
