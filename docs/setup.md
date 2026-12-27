# Set up Apple Health AI Bridge

Start on the computer that will store your records. [Install the receiver](#install-the-receiver), then [pair your iPhone](#guided-setup). You can connect an AI client later.

Already using the bridge? [Upgrade the Receiver](#upgrade-the-receiver) to keep your current database and pairing. If you manage your own service, see [Direct route details](#what-the-receiver-url-means) and [flag-based setup](#set-up-direct-with-flags).

## Before you start

Install [Health Bridge for AI from the App Store](https://apps.apple.com/us/app/health-bridge-for-ai/id6786152806) on an iPhone running iOS 18 or later. [TestFlight](https://testflight.apple.com/join/GF4dbSEV) is a separate beta channel. Advanced users can follow the [self-build guide](self-build.md).

Open the [latest Receiver/CLI release](https://github.com/roian6/apple-health-ai-bridge/releases/latest). Check its compatibility notes against your installed iPhone app version and build and Batch Protocol `health_bridge.batch.v1`. A compatible iOS checkpoint can precede App Store availability. Keep using the root path until both installed components support a prefix.

Use a macOS or Linux computer with a private local disk. For the receiver, native Windows is not currently supported.

| Install path | What you need |
| --- | --- |
| Standard install | [`uv`](https://docs.astral.sh/uv/), Python 3.11+, `shasum` and an interactive terminal with Node.js 22+ for guided screens |
| Full provenance verification | Standard tools plus Bash, Git with SSH signature support, an authenticated GitHub CLI with `gh attestation verify` and `jq` |
| Cloud sync (Beta) | Full verification on macOS with Xcode and `xcrun stapler` for the signed helper, plus the same Apple Account and iCloud Drive on both devices |

[Explicit flags](reference/cli.md#flag-based-setup), JSON output and MCP work without Node.js.

If `uv` warns that its tool directory is missing from `PATH`, follow its instructions. For the default location, use `export PATH="$HOME/.local/bin:$PATH"` in this shell. For future sessions, add that line to your shell startup file and open a new terminal.

## Install the receiver

For a new Direct or Home Wi-Fi installation, choose one of the two options below. The standard check compares your download with the published checksum. To authenticate the release and its build, or to use Cloud sync (Beta), go straight to [Option 2](#verify-the-receiver-release).

### Option 1 · Standard install with a SHA-256 check

Download `apple_health_ai_bridge-<VERSION>-py3-none-any.whl` and `SHA256SUMS` from the same [Receiver/CLI release](https://github.com/roian6/apple-health-ai-bridge/releases/latest) into a new private folder. Open a terminal there. Replace `<VERSION>` with the numeric part of the release tag, without `receiver-v`.

```bash
version='<VERSION>' &&
  printf '%s\n' "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' &&
  pattern=$(printf '%s' "$version" | sed 's/[.]/[.]/g') &&
  grep -E "^[0-9a-f]{64}  apple_health_ai_bridge-${pattern}-py3-none-any[.]whl$" SHA256SUMS | shasum -a 256 -c - &&
  uv tool install "./apple_health_ai_bridge-${version:?Set version}-py3-none-any.whl" &&
  command -v health-bridge && health-bridge --version
```

Stop unless the selected wheel prints `OK` and the executable path and version match your installation. If the command is missing, [check your PATH](#before-you-start). Confirm `health-bridge --help` lists `doctor` and `connect`. If either is missing, follow your release’s guide in `docs/`. Otherwise, skip to [Guided setup](#guided-setup).

## Verify the Receiver release

**Option 2 · Full cryptographic and provenance verification**

Run the verification and install steps in the **same Bash session**.

Use the exact signed `receiver-v<VERSION>` tag from your selected release, even if a newer release appears. Follow its verification instructions. Stop on any mismatch. Never install from `main`.

Download these eight files together, replacing `<VERSION>` with the numeric part of the tag. Direct and Home Wi-Fi also verify the helper files as part of the release, but never install them.

- `apple_health_ai_bridge-<VERSION>-py3-none-any.whl`
- `apple_health_ai_bridge-<VERSION>.tar.gz`
- `HealthBridgeMailboxAckPublisher-<VERSION>.zip`
- `HealthBridgeMailboxAckPublisher-<VERSION>.manifest.json`
- `release-metadata.json`
- `receiver-build-provenance.intoto.jsonl`
- `SHA256SUMS`
- `receiver-final-provenance.intoto.jsonl`

### Verify the signed tag

Put the eight downloads in an `assets` folder inside a new private directory. Start Bash in that parent directory. Enter the exact tag from the selected release. These commands trust the SSH signing keys registered to the maintainer’s GitHub account (`roian6`).

```bash
unset commit
read -r -p 'Receiver tag (receiver-vX.Y.Z): ' tag &&
  [[ $tag =~ ^receiver-v[0-9]+\.[0-9]+\.[0-9]+$ ]] &&
  git clone --no-checkout --single-branch --branch "$tag" \
    https://github.com/roian6/apple-health-ai-bridge.git source &&
  gh api users/roian6/ssh_signing_keys --jq '.[] | "roian6 \(.key)"' > allowed_signers &&
  ref="refs/tags/$tag" &&
  signed_tag=$(git -C source -c gpg.format=ssh -c gpg.ssh.allowedSignersFile="$PWD/allowed_signers" \
    verify-tag --format='%(tag)' "$ref") &&
  test "$signed_tag" = "$tag" &&
  tag_object=$(git -C source rev-parse --verify "$ref^{tag}") &&
  commit=$(git -C source rev-parse --verify "$ref^{commit}") &&
  tree=$(git -C source rev-parse --verify "$commit^{tree}") &&
  cd assets &&
  jq -es --arg tag "$tag" --arg tag_object "$tag_object" --arg commit "$commit" --arg tree "$tree" \
    'length == 2 and (.[0].schema_id == "health_bridge.release.v4" or
     .[0].schema_id == "health_bridge.release.v5") and
     .[0].git == {$tag, $tag_object, $commit, $tree} and .[1].release == .[0].git' \
    release-metadata.json "HealthBridgeMailboxAckPublisher-${tag#receiver-v}.manifest.json" &&
  echo "Verified tag target: $commit"
```

Stop unless you see `Verified tag target` and its commit. Stay in `assets` in the same Bash session. Run the [portable provenance and checksum checks](icloud-mailbox-service.md#verify-published-release-provenance) with that `tag` and `commit`. These checks are shared by all connection types. Continue only if the command succeeds and prints `Release proof verified.`

### Select the verified wheel

Keep the files unchanged. Derive the exact version in the same shell.

```bash
: "${tag:?Set the verified receiver tag}"
version="${tag#receiver-v}"
```

- **New Direct or Home Wi-Fi installation.** Continue below.
- **New Cloud sync (Beta) installation.** [Verify the helper on macOS](icloud-mailbox-service.md#verify-the-helper-on-macos) before installing the wheel. Follow the [Mailbox installation guide](icloud-mailbox-service.md) for the matching helper and service.
- **Existing installation.** Continue with [Upgrade the Receiver](#upgrade-the-receiver) to preserve your setup.

## Install and run core setup

For a new Direct or Home Wi-Fi installation, install the verified wheel from `assets`. If you already installed this wheel, skip the install command.

```bash
uv tool install "./apple_health_ai_bridge-${version:?Set version}-py3-none-any.whl" &&
  command -v health-bridge && health-bridge --version
```

Check the executable path and version. If the path is missing or points to another installation, [check your PATH](#before-you-start) and rerun `command -v health-bridge && health-bridge --version`. Stop if the version differs from the verified release.

Confirm `health-bridge --help` lists `doctor` and `connect`. If either is missing, follow the guide in `docs/` linked from your release notes.

For an installation you manage yourself, skip to [manual routes](#what-the-receiver-url-means) and [flag-based setup](#set-up-direct-with-flags).

## Guided setup

1. **Run `health-bridge setup`** in a terminal on that computer. Choose how your phone will send records. If you pause, run the same command again under the same account to continue.

   | Choice | When to use it |
   | --- | --- |
   | **Direct connection** | Private HTTPS at home and away. Choose [Tailscale Serve](#route-a-already-use-tailscale) or enter your [private proxy](#route-b-agent-assisted-private-https-ingress) URL ending in `/v1/batches`. |
   | **Cloud sync (Beta)** | Mac only. Use iCloud Drive with the same Apple Account on both devices. Verify the matching signed helper and approve the Mac service separately. No receiver URL is needed. |
   | **Home Wi-Fi only** | Select this computer’s reachable address on a trusted, isolated LAN. Port `8765` carries **unencrypted HTTP**, including health records and the device credential. Sync stops off that network. |

2. **Choose how receiving runs.** For Direct and Home Wi-Fi, a background receiver can continue after the terminal closes. If you choose manual mode, keep the displayed command running in another terminal. Receiving pauses during sleep. On Linux, check the guidance about SSH logout. For a new Tailscale Serve listener, confirm the exact private hostname and port after checking access rules. A matching existing listener remains under its original owner’s control.
3. **Pair privately.** Display the QR code on a trusted screen. Scan it with iPhone Camera, tap the banner to open Health Bridge for AI and tap **Connect**.

   If the QR code won’t fit in an SSH terminal, enlarge the window and retry the same invitation. For Direct or Home Wi-Fi, you can also choose **Enter a pairing code on iPhone**. Open Health Bridge for AI and tap **Use a code instead**. Enter the full **Server address** ending in `/v1/batches` and the **Invitation code** shown in the terminal, then tap **Connect**.

   Tap **Allow Health Access**, choose what to share and tap **Sync Now**. Enable **Automatic Sync** for future transfers.

4. **Check both devices.** Run `health-bridge doctor` on the computer and look for **Last transfer confirmed** on the iPhone. A computer-side check alone cannot establish that your phone reached it. [Verify the first sync](#verify-the-first-sync) for the records you expect.
5. **Choose a client separately.** Run `health-bridge connect` only on the computer where the client and database both live. Review the selected file and the provider’s privacy settings. Follow the [client-specific steps](clients.md) to load the tools.

While waiting for a scan, press **P** to pause or **R** for pairing options. Keep invitations off shared screens and out of chat. An active invitation lasts 20 minutes. Resume before expiry to reuse it, or confirm a replacement when offered. If pairing stalls on Direct, use the Safari check in pairing options to test the private address from the iPhone.

## Manage a guided installation

- **Phones.** Run `health-bridge devices` to check IDs. Use `health-bridge devices add` for a separate invitation. To revoke one phone, run `health-bridge devices remove DEVICE_ID` with its exact ID. Local records and Apple Health data are preserved.
- **Receiving.** Use `health-bridge stop`, `health-bridge start` or `health-bridge restart` for a guided Direct or Home Wi-Fi background receiver. Stop also disables automatic start. Check `health-bridge logs` for recent events. For other services, use the [Mailbox controls](icloud-mailbox-service.md#install-and-operate) or your usual service manager.
- **AI access.** Use `health-bridge disconnect` to remove an unchanged client entry created by the CLI. Follow the app instructions for manual connections.
- **Upgrades.** After [installing a verified upgrade](#upgrade-the-receiver), use `health-bridge update` to review saved settings. A stopped receiver stays stopped.
- **Removal.** Run `health-bridge uninstall` to review the owned components. **Keep setup** is selected first. Confirm removal only after reviewing the list. Uninstall revokes unused pairing invitations and removes their private pages. The CLI keeps your database, synced health records, paired phone access keys, private backups and Mac helper. It leaves borrowed routes, manually configured services and unverified client entries alone. Review any remaining access in the client itself. Repeat the command to retry an incomplete removal.

For a read-only preview without prompts, use `health-bridge update --json` or `health-bridge uninstall --json`. Add `--apply` only to carry out the reviewed changes.

After removal, run `health-bridge setup` and choose **Restore receiving setup** to reuse the retained records and phones. The default is **Keep uninstalled for now**. If you reinstalled the verified wheel at a different path, you can confirm that change during restore or use `health-bridge update` to register it while keeping receiving uninstalled. Reconnect any AI clients separately. [Deleting local data](#remove-local-bridge-data) is a separate action.

<a id="existing-users-conditional-receivercli-120-upgrade"></a>
<a id="existing-users-receivercli-120-upgrade"></a>
<a id="existing-users-receivercli-121-upgrade"></a>

## Upgrade the Receiver

Let pending transfers finish. Check your installed app version and build against the selected release notes. Keep your existing database, device credentials, pairing, and receiver route.

1. Follow [Verify the Receiver release](#verify-the-receiver-release) and confirm compatibility with your signed iOS app build. Do not install from `main`, an unverified checkout, or an older helper. For Mailbox, complete the [macOS helper check](icloud-mailbox-service.md#verify-the-helper-on-macos) and require `helper distribution verified` before stopping the Receiver or removing the service.
2. Record the exact database path and existing receiver launch configuration. Set `HEALTH_BRIDGE_DB` to the same database path. **For Mailbox**, follow [Replace the installed helper](icloud-mailbox-service.md#replace-the-installed-helper) through service restoration. That procedure covers stopping the service, backing up the database, installing the verified wheel and matching helper, and upgrading the existing database. Then go to step 6.
3. **For Direct**, stop receiving and close any clients reading the database. Stop the Receiver with `health-bridge stop` for a guided background installation, or use its terminal or current service manager. Confirm no process is using the database. Using your established SQLite backup procedure, create and verify an owner-only backup of that database before upgrading, including any SQLite sidecar files that remain. Do not copy a live database. Install the verified wheel from the asset directory and check its version before continuing.

   ```bash
   uv tool install --force "./apple_health_ai_bridge-${version:?Set version}-py3-none-any.whl" &&
     health-bridge --version
   ```

4. **For a guided installation**, run `health-bridge update --json` to preview the saved service and client paths. Review them, then run `health-bridge update --apply` to refresh the owned settings. For a terminal walkthrough, run `health-bridge update` instead. This command uses the wheel you already installed. It never downloads a release, changes your shell path or downgrades a database. Before a supported schema upgrade it makes a private backup of the idle database. Check the result for steps requiring attention. Leave an intentionally stopped receiver off, or use `health-bridge start` when ready to resume a guided Direct background receiver. For a foreground Direct receiver, relaunch with the original settings. Continue with the client check in step 6.

5. **For an independently managed installation**, initialize the same database while the Receiver is still stopped.

   ```bash
   health-bridge init --db "$HEALTH_BRIDGE_DB"
   ```

   Initialization applies any missing migrations, including `012_catalogue_coverage_index`, `013_mailbox_enrollment`, and `014_uv_raw_aggregation`. Migration 012 builds its index synchronously and may need extra disk space or wait for database readers or writers. Migration 013 adds native Mailbox enrollment state. Migration 014 changes legacy raw UV samples from sum aggregation to min/max/average aggregation. Do not run an older Receiver/CLI against a database after applying migrations it does not support. To downgrade, stop the Receiver and restore the verified pre-upgrade database backup before reinstalling the older version.

   After initialization succeeds, restart Direct using the existing supervisor or foreground launch configuration. Keep the same database path, bind address, port, route, credential files, and paired devices. Do not run `health-bridge setup`, create a new pairing, reset private sync state, or change the phone's pairing.
6. Reload or restart the existing MCP client using its documented configuration-reload procedure. Confirm the local MCP surface and database status:

   ```bash
   health-bridge mcp smoke --db "$HEALTH_BRIDGE_DB"
   health-bridge status --db "$HEALTH_BRIDGE_DB" --json
   ```

   Then use the MCP client's existing connection check and ask it for `get_bridge_status` and `list_synced_metrics`.

The Companion uses a newer queue format after splitting a mixed nutrition batch. Older Companion builds cannot open that queue. An older mixed queue with incomplete delivery history is held rather than replayed or deleted. Do not reset private sync state to work around a held queue; contact support.

## What the receiver URL means

The following route details are for Direct. If guided setup already paired your iPhone, skip to [Verify the first sync](#verify-the-first-sync). For a manual installation, prepare one of the routes below before using the setup flags.

The receiver URL is the exact address the iPhone uses to upload to the receiver computer. **The project does not issue this URL**, and a documentation hostname is not a working endpoint. The URL must:

- for continuous sync, be reachable from the physical iPhone on Wi-Fi and cellular data and use a stable private HTTPS route;
- for an explicit local-only evaluation, be reachable from the iPhone on that LAN and be understood to stop working when the phone leaves it;
- end exactly in `/v1/batches`;
- route `/health`, `/v1/pairing/redeem`, and authenticated `GET /v1/capabilities` under the same origin and path prefix as the batch endpoint;
- remain available whenever automatic sync should succeed.

A local-network-only route stops syncing when the iPhone leaves that network. It remains useful for development and explicit local-only use, but it is not the primary continuous-sync path.

Capability discovery uses the authenticated `/v1/capabilities` endpoint. See the [Receiver capability contract](receiver-capabilities.md) for its response and header requirements.

## Route A: Already use Tailscale

Guided setup can check Tailscale and offer to configure Serve on HTTPS port `8443`. Before approving it, restrict access to the devices you intend to use. Certificate logs publish the hostname. If you choose this guided route, let setup manage the listener and skip the manual Serve commands below.

Prerequisites:

1. Tailscale is already installed and signed in on the receiver computer and iPhone.
2. Both devices are in the same tailnet.
3. Tailscale is connected on the iPhone.
4. The receiver computer can remain awake and connected when automatic sync is expected.
5. Every Route A deployment has a least-privilege Tailscale [grant](https://tailscale.com/docs/features/access-control/grants) (or an existing ACL policy) restricting TCP `8443` on this receiver to the intended user or device. Do not rely on a default allow-all policy for a health-data receiver. On a personal tailnet, review its member and device list; on a shared tailnet, also verify that a non-granted identity cannot open the route.

For a manually managed listener, inspect the current Serve configuration on the receiver computer first.

```bash
tailscale version
tailscale status
tailscale serve status
```

If HTTPS port `8443` already has a handler, stop and have the installer preserve the existing service instead of replacing it. Port `8443` is used here to keep Health Bridge separate from a common HTTPS `443` handler.

When port `8443` is available, configure an explicit private HTTPS listener that proxies to the receiver's loopback backend:

```bash
tailscale serve --bg --https=8443 http://127.0.0.1:8765
tailscale serve status
```

The final status must show the HTTPS `8443` handler proxying to `http://127.0.0.1:8765`. Use Serve, not Funnel. Funnel publishes a service to the public internet; this path is intended to stay inside your tailnet. If Tailscale asks an administrator to enable HTTPS or Serve, follow the official Tailscale prompt and then rerun the command.

To remove only this Health Bridge listener later, coordinate so no other administrator changes Serve during rollback. Immediately before removal, run `tailscale serve status` and confirm the HTTPS `8443` handler still points to `http://127.0.0.1:8765`. If it has changed or the result is ambiguous, stop and preserve the newer configuration. If it still matches, use the same listener flag with `off`:

```bash
tailscale serve --https=8443 off
tailscale serve status
```

The final status must show only that the Health Bridge handler is gone. This rollback targets HTTPS `8443` with `off` and never invokes the whole-configuration `reset` command; do not substitute `reset`.

Build the exact batch URL from the current node's Tailscale DNS name. This route-preparation step only sets the URL; continue with the common setup sequence below:

```bash
TAILSCALE_DNS_NAME="$(
  tailscale status --json |
    python3 -c 'import json, sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))'
)"
: "${TAILSCALE_DNS_NAME:?Tailscale did not report a DNS name; enable the required tailnet DNS/HTTPS feature and retry}"
export HEALTH_BRIDGE_RECEIVER_URL="https://${TAILSCALE_DNS_NAME}:8443/v1/batches"
```

## Route B: Agent-assisted private HTTPS ingress

Use this path when the receiver or AI-agent host already has—or can deliberately provision—a stable private HTTPS ingress without requiring Tailscale. The phone-facing side must be HTTPS with a certificate trusted by iOS. Plain HTTP may be used only from the reverse proxy to `127.0.0.1:8765` on the same host.

A reverse proxy alone does not create internet reachability. The host still needs an intentional private-network route, secure outbound tunnel, or other reviewed ingress that the iPhone can use away from home. An unguessable hostname is not an access-control boundary.

Ask the setup agent to follow this provider-neutral ingress checklist:

1. **Discover without changing the host.** Inspect the OS, existing private-network clients, DNS and HTTPS ingress or tunnel services, reverse proxies, firewall, service manager, and whether port `8765` is already in use. Do not install a provider, change DNS, open a firewall port, publish a service, or run `health-bridge setup` during discovery.
2. **Return a reviewable plan.** Show the proposed topology, provider or account prerequisites, exact DNS/ingress/firewall/service changes, whether the route is private or publicly reachable, rollback steps, and privacy/exposure trade-offs. Wait for explicit approval before applying the plan.
3. **Keep the receiver private.** Bind Health Bridge to `127.0.0.1:8765`; terminate phone-facing TLS at the approved proxy or tunnel. Do not expose port `8765`, use plain HTTP toward the phone, use a self-signed certificate, treat an unguessable hostname as security, enable Tailscale Funnel, or add a browser-login layer that the iOS app cannot satisfy.
4. **Proxy only the phone protocol.** On one approved private HTTPS origin, allow only `GET /health`, `POST /v1/batches`, `POST /v1/pairing/redeem`, and authenticated `GET /v1/capabilities`. Preserve the `Authorization` header and request bodies. For capability responses, pass through the exact `Content-Type: application/json` and `Cache-Control: no-store` headers. Permit batches up to `5,000,000` bytes and pairing redemption bodies up to `4,096` bytes. Disable request-body and authorization-header logging. Supervise the receiver process and TLS certificate renewal. Do not expose additional routes or make this endpoint publicly reachable.
5. **Stop at a public-only design.** If the only workable route is publicly reachable, do not silently publish it. Explain that it needs a deployment-specific hardening review outside this private-ingress guide.
6. **Prepare the common handoff.** Set `HEALTH_BRIDGE_RECEIVER_URL` to the approved private HTTPS base (including its port and any path prefix) plus `/v1/batches`. Continue with setup, receiver start and physical-iPhone verification below.

**Private path prefixes.** Use a prefix only when both the installed companion and Receiver/CLI support it. For a mount at `/team/bridge`, configure all four paths above under `/team/bridge` and strip that prefix exactly once before forwarding to `127.0.0.1:8765`. For example, `/team/bridge/v1/batches` reaches `/v1/batches` and `/team/bridge/health` reaches `/health`. Forward requests internally: the app does not follow redirects for health, capabilities or pairing redemption. Keep the local probe at `/health`. Preserve percent escapes and omit queries and fragments from the setup URL. Direct LAN HTTP uses root paths.

**Direct upload redirects.** Configure the final batch URL and rewrite paths internally. A proxy may accept a trailing slash if it rewrites the request to the Receiver’s exact `/v1/batches` path. Never redirect a batch to a login page, another host, or even a different path on the same host. Inline uploads refuse redirects. [iOS background sessions follow redirects automatically](https://developer.apple.com/documentation/foundation/downloading-files-in-the-background), so a [307 or 308 redirect can forward the POST body](https://www.rfc-editor.org/rfc/rfc9110.html#section-15.4.8) before the app can intervene. The companion keeps the batch queued if a redirect occurred or the background redirect count is unavailable.

A Direct upload advances progress only when the exact configured URL returns HTTP 202 with an `application/json` receipt identifying the Receiver, reporting `succeeded`, and matching the submitted batch’s distinct record counts. A retry of the same batch returns the same counts.

**Migrating a split route.** If uploads use a prefix but probes or redemption use the root, add the prefixed routes first. Keep the existing private root routes until older clients have upgraded and outstanding invitations and retries have finished or expired. Verify the prefixed health check and an accepted sync before retiring unused routes. Keep the saved batch URL and queued data. See the [local integration example](receiver-capabilities.md#local-integration-example).

The agent must not create a provider account, activate a paid plan, incur charges, accept provider terms, or start a trial unless each action and its price or future billing effect was shown in the plan and the user gave explicit approval for each. Existing login access or approval of the overall topology is not approval for those account or billing actions.

Do not print or paste the private URL, pairing page, QR payload, invitation, receiver credential, or database into public chat, issues, logs, or documentation.

The agent should finish route preparation with a redacted handoff containing:

- confirmation that `HEALTH_BRIDGE_RECEIVER_URL` is set locally, without printing its value;
- the loopback backend and planned supervised service;
- the exact local and phone-facing health checks to run after receiver start, without private host details;
- the next common setup command;
- rollback commands for every network or service change.

After the common verification sequence, the handoff must be updated with whether both health checks passed and the next single physical-iPhone action.

If no suitable private route exists, the agent must stop and present the infrastructure choices rather than inventing an endpoint or silently making the receiver public.

## Route C: Local-network-only fallback

Use this route only for development, evaluation, or a deliberate same-LAN installation. Sync stops whenever the iPhone leaves that LAN. The phone-facing connection is plain HTTP, so health payloads and the device credential are visible to that LAN while in transit. Use only a trusted, isolated network; never forward receiver port `8765` from the router to the public internet.

Set `HEALTH_BRIDGE_LAN_HOST` to the receiver's real, stable LAN hostname or private address. On macOS, a Bonjour hostname can be derived without inventing a sample endpoint:

```bash
export HEALTH_BRIDGE_LAN_HOST="$(scutil --get LocalHostName).local"
```

On Linux, have the installer select and verify the actual LAN address that belongs to the receiver's intended interface; do not blindly choose the first address when VPN, container, or multiple network interfaces exist. Numeric LAN IPs are supported, but DHCP may change them, so reserve the address or update and re-pair after a change. Then set the exact URL locally:

```bash
: "${HEALTH_BRIDGE_LAN_HOST:?Set this to the verified receiver LAN hostname or private address}"
export HEALTH_BRIDGE_RECEIVER_URL="http://${HEALTH_BRIDGE_LAN_HOST}:8765/v1/batches"
```

Continue with the [flag-based setup sequence](#set-up-direct-with-flags). The manual Route C example binds to all IPv4 interfaces on `0.0.0.0:8765`. Guided **Home Wi-Fi only** binds to the selected LAN address. Routes A and B keep the loopback default.

After setup, use the JSON receiver command with the same bind and port. Keep the iPhone on that LAN, grant the app's iOS Local Network permission, derive the health URL as `${HEALTH_BRIDGE_RECEIVER_URL%/v1/batches}/health`, and open that exact URL on the physical iPhone before pairing. The Local Network permission alert may fail to resolve the first attempt if access is denied or the route does not recover in time. If an exit node is active, enable **Allow LAN access** or use Route A or Route B instead.

## Set up Direct with flags

If you manage receiving yourself, set `HEALTH_BRIDGE_RECEIVER_URL` to the real, configured `/v1/batches` URL for your route. Run exactly one of the following setup commands.

Direct never switches to Mailbox automatically. Your client may send query results to a cloud model provider. Review its data settings before granting access.

For a **new installation**, legacy scripts can still append `--configure-client hermes` or `--configure-client openclaw` to the Route A/B or Route C setup command. Route C keeps its explicit `--receiver-host` and `--receiver-port` flags. Each selected client gains read access. The option is repeatable. For other clients, use `health-bridge connect` separately. Setup's `access_descriptors` also provide the executable, arguments, working directory, and environment references for a client-neutral handoff.

For Route A or Route B, keep the safe loopback bind:

```bash
health-bridge setup --json --receiver-url "$HEALTH_BRIDGE_RECEIVER_URL"
```

For manual Route C, explicitly bind to all IPv4 interfaces on the same trusted LAN computer. Check firewall rules for every interface first.

```bash
health-bridge setup --json \
  --receiver-url "$HEALTH_BRIDGE_RECEIVER_URL" \
  --receiver-host 0.0.0.0 \
  --receiver-port 8765
```

Core setup:

- creates owner-only private state and a single-use pairing page;
- prepares a receiver launch command;
- creates a client-neutral local stdio MCP access descriptor;
- runs a same-host Health Bridge MCP self-test;
- detects known client adapters without modifying them.

It does **not** configure any AI or MCP client by default. Adding a client creates a new process that can read the private health database, so that action requires an explicit choice.

Without `--json`, flag-based setup hides the database path and launch arguments. Keep the secret-redacted onboarding JSON private.

The JSON contains `access_descriptors`, not a supposedly universal client config. A local descriptor identifies the MCP protocol, stdio transport, executable, arguments, optional working directory, and environment references.

The command creates owner-only files under `~/.local/share/health-bridge/`. The generated pairing HTML is secret because it contains a temporary, single-use invitation that normally expires in about 20 minutes. Do not paste it into chat, commit it, or place it on a web server.

## Start and verify the receiver

Read `receiver_start_command` in the JSON. The first element is the executable. Pass each remaining element as one argument, preserving spaces. For an existing installation, inspect the saved service command instead of rerunning setup or creating an invitation.

For a foreground check, run **only** the equivalent for your route. Use the returned `db` path if you chose a custom location.

Routes A and B keep loopback behind private HTTPS.

```bash
health-bridge receiver start --db "$HOME/.local/share/health-bridge/health.sqlite" --host 127.0.0.1 --port 8765
```

Route C listens on all interfaces. Use only a trusted isolated LAN and never forward this port publicly.

```bash
health-bridge receiver start --db "$HOME/.local/share/health-bridge/health.sqlite" --host 0.0.0.0 --port 8765
```

Stop the foreground process before starting the same command under supervision. Flag-based setup prepares the exact launch command and leaves service installation to you. Use the host's existing service manager, run as the receiver owner, start at boot, restart on failure, keep health values and credentials out of logs, and provide exact stop/disable/remove rollback commands. Until supervision passes, sync works only while the foreground receiver process remains running.

1. On the receiver host, run `curl -i http://127.0.0.1:8765/health` in another terminal.
2. Confirm the phone-facing `receiver_health_url` matches `${HEALTH_BRIDGE_RECEIVER_URL%/v1/batches}/health`.
3. Open that exact URL on the physical iPhone. Routes A and B require their private HTTPS connection. Route C requires the same trusted LAN and iOS Local Network permission.
4. Require HTTP 200 and a JSON `status` of `"ok"` on both before pairing. The response also includes `service` and `local_first_default` metadata.

The local MCP smoke proves neither receiver readiness nor phone reachability. If the physical-iPhone check fails, keep the pairing page private and fix the selected route, service, and access policy first.

If the unused Direct QR expires after 20 minutes, create a fresh same-label invitation only after both health checks pass. This rotates the previous active same-label invitation:

```bash
health-bridge receiver create-pairing \
  --db ~/.local/share/health-bridge/health.sqlite \
  --label iPhone \
  --receiver-url "$HEALTH_BRIDGE_RECEIVER_URL" \
  --format setup-page \
  --setup-page ~/.local/share/health-bridge/iphone-setup.html
```

Open only the newly written private page and securely remove stale copies from every location where they were saved or transferred.

## Pair the iPhone

Pair only after the receiver and phone route are ready:

1. On the receiver computer, open the generated pairing HTML file on a trusted screen. If the receiver is headless, securely copy that one file to a trusted local screen; do not publish it or place it on a web server.
2. Scan the displayed QR code with iPhone Camera. Tap the banner to open Health Bridge for AI. As a fallback, open the securely transferred HTML on the iPhone and tap its pairing button.
3. Review the receiver connection in the iPhone app and tap **Connect**.
4. Tap **Allow Health Access**.
5. Review Apple’s native HealthKit authorization sheet.
6. Tap **Sync Now**. Check for **Last transfer confirmed** on the phone. Enable **Automatic Sync** for future transfers.

The app asks for all runtime-supported read types in one authorization flow. Apple’s sheet lets you allow or deny individual types.

## Verify the first sync

A confirmed transfer means some data arrived. Check whether it included Sleep. Verify your intended records locally and keep the output private. Substitute your actual database path if different.

```bash
db="$HOME/.local/share/health-bridge/health.sqlite"
health-bridge status --db "$db" --json &&
  health-bridge query synced-metrics --db "$db" &&
  health-bridge mcp smoke --db "$db"
```

If Sleep is missing, confirm the record in Health and review Sleep access under Health → profile → Privacy → Apps. Unlock your iPhone, open Health Bridge, tap **Sync Now** and compare the latest Sleep date in the local catalog. Missing records are unknown, never zero. For Mailbox, keep the Mac running and tap **Sync Now** again after confirmation to resume remaining types.

Your client may send query results to a cloud model provider. Review its data settings before granting access. [Choose your client](clients.md#choose-your-ai-client) and reload it, then [ask your first question](#ask-your-first-question).

## Connect an MCP client intentionally

Choose a client you intend to grant access to your stored health history. The MCP server runs as a local **stdio** process on the receiver computer, using the same database as the receiver. You can add a client after your phone is already paired, keeping your current connection and database.

Start with `health-bridge connect` and choose your app. You can also [preview a profile with flags](reference/cli.md#local-ai-connections). If you prefer to edit a profile yourself, find the installed executable first.

```bash
command -v health-bridge
```

In your client's stdio MCP settings, add a server named `health-bridge` with the following executable and arguments. Replace both absolute paths with the executable found above and the database path from setup. The default database is `~/.local/share/health-bridge/health.sqlite`; expand `~` to an absolute path in the configuration.

```json
{
  "command": "/absolute/path/to/health-bridge",
  "args": ["mcp", "start", "--db", "/absolute/path/to/health.sqlite"]
}
```

This is the server entry; place it under the root key documented by your client, or enter the same command and argument list in its configuration UI. The phone's HTTP receiver URL belongs to the iPhone connection, not to this stdio entry.

Use the client's connection test and start a session that loads the new tools. For a running agent service, follow that client's documented configuration-reload procedure.

## Ask your first question

Compare the answer with the local catalog.

> Call `get_bridge_status` and `list_synced_metrics`. What is the latest Sleep record date, and what is still unknown?

Then start with a question grounded in your own history:

> Summarize my recorded activity over the last seven completed days. Which days stand out?

Follow up with the context that matters to you, such as the routine you're trying to maintain or the week you're planning. The bridge provides the records for that conversation.

### How fresh are the records?

iOS controls background scheduling. Leave **Automatic Sync** enabled and the receiver reachable for new records to arrive. Check the target metric's dates as well as the sync status when you need to know whether a particular record has arrived. Force-quitting the app may suspend background delivery until you open it again.

## Deployment boundaries

- Keep SQLite on the receiver host. Do not share it over a network mount.
- A same-host stdio MCP descriptor does not create remote MCP access.
- Container/NAS deployment is not yet first-class; supervision, persistent paths, private HTTPS routing, and pairing handoff remain operator responsibilities.
- Health Bridge does not silently downgrade HTTPS to HTTP or discover and trust endpoints automatically.
- A public reverse proxy is not automatically private or hardened merely because it uses TLS.
- Do not expose port 8765 directly to the public internet.

## Remove local bridge data

To remove managed setup and keep your database, use [`health-bridge uninstall`](#manage-a-guided-installation). To **delete the local database**, stop receiving first and review this dry run. Deletion requires `--confirm`.

```bash
health-bridge receiver purge --db ~/.local/share/health-bridge/health.sqlite
```

Review the listed SQLite database and sidecars, then repeat with `--confirm` to remove only that local bridge scope. The command refuses confirmation while the receiver is using the database. This does not delete Apple Health data on the iPhone.

If the command returns `recovery-required`, do not restart the receiver. Review the structured source, quarantine, and truncated path lists; the command preserves the private quarantine rather than reporting a false rollback after an irreversible partial purge.

## Troubleshooting

### After a network change

Check receiver reachability and queued uploads first. Disconnect or reset can discard unsent outbox data. Restore the existing route and retry sync before changing the connection.

If Mac Mailbox registration is pending, keep the helper and worker running, fix any helper errors and retry the existing attempt. Native Mailbox has no manual-code fallback.

### The iPhone cannot reach the receiver

- Test the exact HTTPS `/health` URL from the iPhone, not only from the receiver host.
- Confirm the receiver process and reverse proxy or tunnel are both running.
- For Tailscale, confirm both devices are in the same tailnet, the iPhone tunnel is connected, Serve is active, and Funnel is not in use.
- If Tailscale uses an exit node while you test a LAN fallback, enable **Allow LAN access**.
- Confirm that host, scheme, and port did not change after invitation creation.
- Do not work around certificate errors by trusting a self-signed certificate or disabling iOS transport security.
- Do not publish the pairing page while troubleshooting.

### No MCP client was configured

This is the safe default. Run `health-bridge connect` after deciding which client should gain access. If the CLI shows manual steps, finish them in the selected app.

### Health types are missing

Open iOS Settings and review Health permissions for Health Bridge. The app requests every implemented type available on the current runtime, but Apple may withhold types that are unavailable, restricted, or denied.

Compare the synced catalog with the metric and dates you expect. An empty result can mean no source record, denied permission, device availability, or incomplete sync; treat it as unknown rather than zero activity. A successful client connection or local MCP self-test checks the tool connection; use the stored records to check arrival and freshness.

### Pairing material was exposed

Do not use it. Create a fresh setup invitation and revoke the affected paired device or token from the receiver CLI.

## Private-state and connection safety

**Reset Private Sync State** is intentionally destructive and user-confirmed. The app first closes upload admission, stops HealthKit background delivery, cancels active work, and revalidates the connection generation. Only after those barriers does it remove receiver-scoped cursors, proofs, journals, and queued payloads. Launch recovery completes an interrupted clear before automatic sync can resume.

Disconnect and every connection replacement use the same local terminal barrier. Disconnect completes locally only after active pairing, foreground uploads, and restored background tasks have drained and saved settings are cleared. A different connection never adopts an old connection's queued records; mismatched or unknown items remain quarantined until the user explicitly deletes queued uploads.
