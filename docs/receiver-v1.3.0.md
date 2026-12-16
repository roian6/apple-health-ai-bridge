# Install or upgrade Receiver/CLI 1.3.0

Use this guide for [Receiver/CLI 1.3.0](https://github.com/roian6/apple-health-ai-bridge/releases/tag/receiver-v1.3.0) only. If you already use a private route at the root, keep it. A path prefix requires HTTPS and a compatible Companion such as 1.2.2 (57).

## Verify the release

Use Bash in a new private directory with Git supporting SSH signatures, an authenticated GitHub CLI with `gh attestation verify`, `jq` and `uv`. Run each applicable block from that directory. Stop if any check fails. Keep the verified files unchanged through installation.

The following commands trust the maintainer's SSH signing keys registered on GitHub. Check the signer and download all eight assets from the signed tag.

```bash
(
  set -euo pipefail
  umask 077
  repo=roian6/apple-health-ai-bridge
  tag=receiver-v1.3.0
  git clone --no-checkout --single-branch --branch "$tag" "https://github.com/$repo.git" source
  gh api users/roian6/ssh_signing_keys --jq '.[] | "roian6 \(.key)"' > allowed_signers
  git -C source -c gpg.format=ssh -c gpg.ssh.allowedSignersFile="$PWD/allowed_signers" verify-tag "$tag"
  git -C source checkout --detach "$tag^{commit}"
  gh release download "$tag" --repo "$repo" --dir assets
  gh api "repos/$repo/releases/tags/$tag" > release.json
  jq -e --arg tag "$tag" '.tag_name == $tag and .immutable and (.draft == false) and (.prerelease == false)' release.json
)
```

The `assets` directory must contain exactly these files.

- `apple_health_ai_bridge-1.3.0-py3-none-any.whl`
- `apple_health_ai_bridge-1.3.0.tar.gz`
- `release-metadata.json`
- `receiver-build-provenance.intoto.jsonl`
- `HealthBridgeMailboxAckPublisher-1.3.0.zip`
- `HealthBridgeMailboxAckPublisher-1.3.0.manifest.json`
- `SHA256SUMS`
- `receiver-final-provenance.intoto.jsonl`

Use the verifier from the signed checkout. It matches the release metadata and helper manifest to the tag object, commit and tree, checks all six entries in `SHA256SUMS` and verifies both GitHub attestations against the same commit. The build proof binds the wheel, source distribution and metadata to `release.yml` on `refs/heads/release`. The final proof binds the helper ZIP, manifest and checksums to `publish-release.yml` on `refs/tags/receiver-v1.3.0`.

```bash
(
  set -euo pipefail
  cd source
  tag=receiver-v1.3.0
  asset_digest() {
    jq -er --arg name "$1" '.assets[] | select(.name == $name) | .digest | sub("^sha256:"; "")' ../release.json
  }
  uv run --locked python scripts/release_tools.py verify-final \
    --repo . --dist-dir ../assets --tag "$tag" \
    --tag-object "$(git rev-parse "$tag^{tag}")" \
    --commit "$(git rev-parse HEAD)" --tree "$(git rev-parse 'HEAD^{tree}')" \
    --helper-sha256 "$(asset_digest HealthBridgeMailboxAckPublisher-1.3.0.zip)" \
    --helper-manifest-sha256 "$(asset_digest HealthBridgeMailboxAckPublisher-1.3.0.manifest.json)"
)
```

### Choose your installation

Use one route, [Direct](#direct) or [Mailbox](#mailbox). Install the compatible Companion on the iPhone before creating a time-limited invitation.

**First installation only.** In the same Bash session, create a private local directory outside cloud storage for the database and pairing page. Stop if the directory already exists and check for an existing installation before continuing.

```bash
umask 077
state_dir="$HOME/.local/share/health-bridge"
mkdir -p "$HOME/.local/share" &&
  mkdir -m 700 "$state_dir" &&
  HEALTH_BRIDGE_DB="$state_dir/health.sqlite" &&
  HEALTH_BRIDGE_SETUP_PAGE="$state_dir/pairing.html"
```

**Upgrade only.** Record the original launch command and settings, let pending transfers finish and set `HEALTH_BRIDGE_DB` to the absolute path of the existing database. Keep your pairing, credentials and queue. Skip all first-install and pairing steps.

After stopping the Receiver and before replacing the CLI, use the current CLI to check the last run privately.

```bash
health-bridge status --db "${HEALTH_BRIDGE_DB:?Set the existing database path}" --json
```

Record `latest_sync.sync_run_id` locally, or note that there is no previous run if `latest_sync` is `null`. Confirm no process is using the database and make a verified owner-only SQLite backup including any remaining sidecars. Keep it for rollback.

## Direct

First [verify the release](#verify-the-release) and [prepare your paths](#choose-your-installation). For an upgrade, stop the existing Receiver using its supervisor or stop the foreground process, then complete the backup above. Install the verified wheel as the Receiver owner.

```bash
uv tool install --force ./assets/apple_health_ai_bridge-1.3.0-py3-none-any.whl &&
  health-bridge --version
```

Require `health-bridge 1.3.0`. If already paired, go to [Existing Direct Receiver](#existing-direct-receiver).

### New Direct Receiver

Configure a private HTTPS proxy on the Receiver host that forwards to `127.0.0.1:8765`. Set `HEALTH_BRIDGE_RECEIVER_URL` to the full URL your phone can reach, ending in `/v1/batches` without a query or fragment. Forward health, pairing, capabilities and uploads under the same prefix without redirects. Strip the prefix once before forwarding to the Receiver. Keep the service off the public internet.

```bash
health-bridge setup --json \
  --receiver-url "${HEALTH_BRIDGE_RECEIVER_URL:?Set the private HTTPS batch URL}" \
  --db "$HEALTH_BRIDGE_DB" --setup-page "$HEALTH_BRIDGE_SETUP_PAGE"
```

Check the returned `db`, `setup_page` and `receiver_health_url` locally. Require `local_mcp_status` to be `verified`. The JSON field `receiver_start_command` is an argument array for a supervisor. For the default bind above, the equivalent foreground command is below. Start only one instance and leave it running.

```bash
health-bridge receiver start --db "$HEALTH_BRIDGE_DB" --host 127.0.0.1 --port 8765
```

In another terminal, check `http://127.0.0.1:8765/health`. On the iPhone, open the exact `receiver_health_url` from setup. Require HTTP 200 and `status` equal to `ok` on both before you [pair the iPhone](#pair-the-iphone). Skip the upgrade instructions.

### Existing Direct Receiver

For an upgrade, keep the Receiver stopped while initializing the same database. Do not run setup again.

```bash
health-bridge init --db "${HEALTH_BRIDGE_DB:?Set the existing database path}"
```

Only after success, restart **one** instance with the original bind address, port and settings. Confirm the supervisor uses the updated CLI. For a systemd user service, set `RECEIVER_UNIT` to your existing unit name.

```bash
systemctl --user restart "${RECEIVER_UNIT:?Set the existing unit name}" &&
  systemctl --user is-active "$RECEIVER_UNIT"
```

For a foreground Receiver, rerun the saved command instead. Use this example only if the original bind was loopback on port 8765.

```bash
health-bridge receiver start --db "${HEALTH_BRIDGE_DB:?Set the existing database path}" --host 127.0.0.1 --port 8765
```

Check the existing private health URL, then [confirm receipt](#confirm-receipt).

## Mailbox

Encrypted iCloud Mailbox is an opt-in Mac-only Beta. First [verify all eight files](#verify-the-release), [prepare your paths](#choose-your-installation) and [verify the helper](#verify-the-helper). Use the 1.3.0 wheel, ZIP and manifest from the same download. Do not unpack the ZIP or mix versions.

### Verify the helper

After [release verification](#verify-the-release), use the signed checkout on a Mac with Xcode and `xcrun stapler`. This checks a temporary installation for the Developer ID signature, provisioning, hardened runtime, secure timestamp, stapled notarization ticket and Gatekeeper acceptance. Require `helper distribution verified` before changing the installed service or helper.

```bash
(
  cd source && uv run --locked python scripts/verify_helper_distribution.py \
    --archive ../assets/HealthBridgeMailboxAckPublisher-1.3.0.zip \
    --manifest ../assets/HealthBridgeMailboxAckPublisher-1.3.0.manifest.json
)
```

### Install the matching pair

If you have an owned Mailbox LaunchAgent, record its executable, database path, mailbox root and container identifier. Use the **current** CLI to stop and remove its service configuration before replacing the wheel.

```bash
health-bridge mailbox service uninstall --json
```

If you run in the foreground, stop that process instead. Complete the backup described above for any existing database. For a first helper installation with no existing service, skip service removal.

```bash
uv tool install --force ./assets/apple_health_ai_bridge-1.3.0-py3-none-any.whl &&
  health-bridge --version
```

Require `health-bridge 1.3.0`. The updated CLI checks the helper version and archive against its manifest. Require `valid` before proceeding.

```bash
health-bridge mailbox helper verify \
  --archive ./assets/HealthBridgeMailboxAckPublisher-1.3.0.zip \
  --manifest ./assets/HealthBridgeMailboxAckPublisher-1.3.0.manifest.json --json
```

Only when replacing an existing owned helper, require `ready` from the status check and retire that generation. Stop on drift or ownership errors. Skip this block for a first installation.

```bash
health-bridge mailbox helper status --json &&
  health-bridge mailbox helper uninstall --json
```

Install the verified helper and require `ready`. Reinstalling the service alone cannot update the helper.

```bash
health-bridge mailbox helper install \
  --archive ./assets/HealthBridgeMailboxAckPublisher-1.3.0.zip \
  --manifest ./assets/HealthBridgeMailboxAckPublisher-1.3.0.manifest.json --json &&
  health-bridge mailbox helper status --json
```

If already paired, go to [Existing Mailbox Receiver](#existing-mailbox-receiver).

### New Mailbox Receiver

Use the same Apple Account for iCloud Drive on the Mac and iPhone. Both apps must support the same container. Read its identifier from the verified 1.3.0 manifest. The container's `Documents` directory must already be available on the Mac. Stop if it is missing. The Receiver creates the final mailbox directories inside it.

```bash
HEALTH_BRIDGE_ICLOUD_CONTAINER_IDENTIFIER="$(jq -er '.bundle.icloud_container_identifier | select(startswith("iCloud."))' ./assets/HealthBridgeMailboxAckPublisher-1.3.0.manifest.json)" &&
  container_dir="$(printf '%s' "$HEALTH_BRIDGE_ICLOUD_CONTAINER_IDENTIFIER" | tr '.' '~')" &&
  documents="$HOME/Library/Mobile Documents/$container_dir/Documents" &&
  test -d "$documents" &&
  HEALTH_BRIDGE_MAILBOX_ROOT="$documents/HealthBridgeMailbox/v1"
```

Initialize the local database and create a private, single-use invitation. This route requires no Receiver URL.

```bash
health-bridge init --db "$HEALTH_BRIDGE_DB" &&
  health-bridge receiver create-pairing \
    --db "$HEALTH_BRIDGE_DB" --label iPhone --transport icloud-mailbox \
    --mailbox-root "$HEALTH_BRIDGE_MAILBOX_ROOT" \
    --icloud-container-identifier "$HEALTH_BRIDGE_ICLOUD_CONTAINER_IDENTIFIER" \
    --format setup-page --setup-page "$HEALTH_BRIDGE_SETUP_PAGE"
```

Before scanning, start one foreground Receiver with the same values. Leave it running to process pairing requests, import deliveries and acknowledge them.

```bash
health-bridge receiver start --db "$HEALTH_BRIDGE_DB" \
  --mailbox-root "$HEALTH_BRIDGE_MAILBOX_ROOT" \
  --icloud-container-identifier "$HEALTH_BRIDGE_ICLOUD_CONTAINER_IDENTIFIER"
```

In another terminal on the Mac, check `http://127.0.0.1:8765/health`. Require HTTP 200 and `status` equal to `ok`, then [pair the iPhone](#pair-the-iphone). Keep the Mac and iPhone online while iCloud delivers the request and completion. Skip the restore steps below.

### Existing Mailbox Receiver

These steps restore an existing Receiver. Initialize the same database before restarting. If initialization fails, leave the Receiver stopped.

```bash
health-bridge init --db "${HEALTH_BRIDGE_DB:?Set the existing database path}"
```

Restart the saved foreground command or restore the owned LaunchAgent using the original values below. Set `HEALTH_BRIDGE_EXECUTABLE` to the absolute, resolved path to the updated CLI. The service rejects symlinks, including a symlink in the tool bin directory. Check that `"$HEALTH_BRIDGE_EXECUTABLE" --version` prints `health-bridge 1.3.0`. Require `running_healthy` for the service.

```bash
health-bridge mailbox service install \
  --executable "${HEALTH_BRIDGE_EXECUTABLE:?Set the absolute CLI path}" \
  --db "${HEALTH_BRIDGE_DB:?Set the existing database path}" \
  --mailbox-root "${HEALTH_BRIDGE_MAILBOX_ROOT:?Set the existing mailbox root}" \
  --icloud-container-identifier "${HEALTH_BRIDGE_ICLOUD_CONTAINER_IDENTIFIER:?Set the configured container}" --json &&
  health-bridge mailbox service status --json
```

Once the original worker is running, [confirm receipt](#confirm-receipt).

## Pair the iPhone

For a new Receiver only, open the generated `pairing.html` locally on a trusted screen after the health checks pass. If the host is headless, transfer only that file securely to a trusted screen. Keep the page, QR code and setup link out of chat, logs and web servers. Scan the QR code with iPhone Camera, open the link in the Companion and confirm the connection. The invitation normally expires in 20 minutes. Remove the private page after pairing or expiry.

Wait for pairing to complete. For a pending Mailbox attempt, keep the same worker running and use **Retry Pairing** to retrieve a missed completion. Do not reset the queue or create a second invitation for the same pending request.

If an **unused** invitation expires before scanning, remove every copy of the expired page. Once the route checks pass, keep the Receiver running and use a separate terminal with the same private paths and route settings. Run only the command for your route.

**Direct** uses the same private batch URL, including any path prefix.

```bash
health-bridge receiver create-pairing \
  --db "$HEALTH_BRIDGE_DB" --label iPhone \
  --receiver-url "$HEALTH_BRIDGE_RECEIVER_URL" \
  --format setup-page --setup-page "$HEALTH_BRIDGE_SETUP_PAGE"
```

**Mailbox** uses the same mailbox root and container on the Mac.

```bash
health-bridge receiver create-pairing \
  --db "$HEALTH_BRIDGE_DB" --label iPhone --transport icloud-mailbox \
  --mailbox-root "$HEALTH_BRIDGE_MAILBOX_ROOT" \
  --icloud-container-identifier "$HEALTH_BRIDGE_ICLOUD_CONTAINER_IDENTIFIER" \
  --format setup-page --setup-page "$HEALTH_BRIDGE_SETUP_PAGE"
```

Scan only the new private page as described above. Remove all copies after pairing or expiry.

Tap **Allow Health Access**, choose the types you want to share, then use **Sync Now**. Enable **Automatic Sync** if desired. Wait for the Receiver acknowledgment. Mailbox sync can take longer because the Mac must import the delivery and send the acknowledgment through iCloud.

## Confirm receipt

After either upgrade, tap **Sync Now** on the paired iPhone once the updated Receiver is running. Wait for the Receiver acknowledgment, including the return trip through iCloud for Mailbox.

Keep the Receiver running. In another terminal on the same host, set `HEALTH_BRIDGE_DB` to the same absolute database path. For the new installation above, use `HEALTH_BRIDGE_DB="$HOME/.local/share/health-bridge/health.sqlite"`. Run these read-only checks locally.

```bash
health-bridge status --db "${HEALTH_BRIDGE_DB:?Set the Receiver database path}" --json &&
  health-bridge query synced-metrics --db "$HEALTH_BRIDGE_DB" &&
  health-bridge mcp smoke --db "$HEALTH_BRIDGE_DB"
```

Require `latest_sync.status` to be `succeeded` for the requested sync. After an upgrade, `latest_sync.sync_run_id` must be greater than the ID recorded before the upgrade. If there was no previous run, require a new entry. An unchanged ID means the old result is still on display, even if it says `succeeded`.

Check that the metric catalog includes the records you expected. A healthy listener or a passing MCP smoke check alone cannot confirm delivery. Keep the results private. Confirm receipt before retiring any previous route. If an upgrade fails, preserve the queue and backup. Restore a verified compatible backup before reverting to an older Receiver.
