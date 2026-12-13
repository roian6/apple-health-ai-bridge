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

Choose [Direct](#direct) or [Mailbox](#mailbox). For an upgrade, record the original launch command and settings, let pending transfers finish and set `HEALTH_BRIDGE_DB` to the absolute path of the existing database. Keep your pairing, credentials and queue. For either route, after stopping the Receiver and before replacing the CLI, confirm no process is using the database and make a verified owner-only SQLite backup including any remaining sidecars. Keep it for rollback.

## Direct

First [verify the release](#verify-the-release). Stop the existing Receiver using its supervisor or stop the foreground process, then complete the backup above. Install the verified wheel as the Receiver owner.

```bash
uv tool install --force ./assets/apple_health_ai_bridge-1.3.0-py3-none-any.whl &&
  health-bridge --version
```

Require `health-bridge 1.3.0`. For a first installation, use `health-bridge setup --receiver-url "$HEALTH_BRIDGE_RECEIVER_URL"` with your private HTTPS batch URL and the default loopback bind. Start the printed `receiver_start_command` and keep the pairing page private. Skip the upgrade steps below.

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

Encrypted iCloud Mailbox is an opt-in Mac-only Beta. First [verify all eight files](#verify-the-release), then [verify the helper](#verify-the-helper). Use the 1.3.0 wheel, ZIP and manifest from the same download. Do not unpack the ZIP or mix versions.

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

For a first helper installation on a new Receiver, this completes helper installation. The remaining steps restore an existing Receiver. Initialize the same database before restarting. If initialization fails, leave the Receiver stopped.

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

## Confirm receipt

Run these read-only checks against the original database. Confirm the next sync arrives before retiring any prior route. If an upgrade fails, preserve the queue and backup. Restore a verified compatible backup before reverting to an older Receiver.

```bash
health-bridge status --db "${HEALTH_BRIDGE_DB:?Set the existing database path}" --json &&
  health-bridge mcp smoke --db "$HEALTH_BRIDGE_DB"
```
