<div align="center">
  <img src="assets/brand/health-bridge-mark-512.png" alt="" width="80">
  <h1>Apple Health AI Bridge</h1>
  <p>Bring Apple Health to any AI agent.</p>
  <p>
    <a href="https://github.com/roian6/apple-health-ai-bridge/releases"><img src="https://img.shields.io/github/v/release/roian6/apple-health-ai-bridge?filter=receiver-v%2A&amp;label=Receiver&amp;style=flat-square" alt="Receiver release" height="20"></a>
    <a href="https://api.scorecard.dev/projects/github.com/roian6/apple-health-ai-bridge/"><img src="https://img.shields.io/badge/dynamic/json?url=https%3A%2F%2Fapi.scorecard.dev%2Fprojects%2Fgithub.com%2Froian6%2Fapple-health-ai-bridge%2F&amp;query=%24.score&amp;label=OpenSSF%20Scorecard&amp;suffix=%2F10&amp;style=flat-square&amp;color=brightgreen" alt="OpenSSF Scorecard" height="20"></a>
    <a href="https://www.bestpractices.dev/en/projects/15671"><img src="https://www.bestpractices.dev/projects/15671/badge" alt="OpenSSF Best Practices" height="20"></a>
    <a href="https://glama.ai/mcp/servers/roian6/apple-health-ai-bridge"><img src="https://glama.ai/mcp/servers/roian6/apple-health-ai-bridge/badges/score.svg" alt="Glama tool quality and maintenance" width="110" height="20"></a>
  </p>
  <p>
    <a href="#what-it-unlocks"><strong>What it unlocks</strong></a> · <a href="#get-started"><strong>Install</strong></a> · <a href="https://healthbridge.chanhyo.dev/">Site</a> · <a href="https://healthbridge.chanhyo.dev/discord/">Discord</a>
  </p>
  <p>
    <a href="https://apps.apple.com/us/app/health-bridge-for-ai/id6786152806"><img src="https://developer.apple.com/assets/elements/badges/download-on-the-app-store.svg" alt="Download on the App Store" height="40"></a>
  </p>
</div>

---

Your Apple Watch already records your sleep stages, HRV, workouts, and nutrition every day, while Apple Health keeps it locked on your iPhone.

**Apple Health AI Bridge** syncs that history automatically to a local SQLite database on your Mac or Linux machine and serves it over local MCP. No manual XML exports, no third-party cloud, and you can switch AI apps anytime without moving your data or re-pairing your phone.

## What it unlocks

Apple Health shows one chart at a time. Connected to your AI, your full history becomes live context alongside your calendar, notes, and training log.

> **You:** My legs feel flat today. Check my sleep stages, HRV, resting heart rate, and workouts from the last two weeks. Should I push through intervals or back off?
>
> **Claude / ChatGPT:** Deep and REM sleep averaged **42 min less** this week, resting heart rate rose **+4 bpm**, and HRV dipped after back-to-back weekend sessions. Today looks like an easy Zone 2 or rest day; save intervals for once HRV rebounds.

Once connected, you can ask things Apple Health can't answer on its own:

- *"Check my sleep debt and HRV before we plan next week's deep-work blocks."*
- *"How do my running power, stride length, and ground contact time hold up on weeks I sleep under 6.5 hours?"*
- *"Compare my daily protein and calorie intake against my workouts and lean body mass over the last month."*
- *"Every morning, check last night's sleep stages, wrist temperature, and resting heart rate to brief me on today's load."* *(works great with scheduled agents like OpenClaw and Hermes)*

## Supported data

- **Sleep & recovery:** sleep stages (Core, Deep, REM), HRV (SDNN), resting heart rate, wrist temperature, respiratory rate, sleeping breathing disturbances, 1-min heart rate recovery
- **Workouts & running form:** workouts, effort score, VO2 max, running power, stride length, ground contact time, vertical oscillation, cycling and swimming distance, swim strokes
- **Activity & body:** steps, active and basal energy, stand time, weight, body fat %, lean body mass, walking steadiness and asymmetry
- **Nutrition & vitals:** calories, protein, carbs, fat, fiber, hydration, blood oxygen (SpO2), blood pressure, blood glucose

See the [full data catalog](docs/supported-health-data.md) for individual record types and availability.

## Get started

Install [Health Bridge for AI](https://apps.apple.com/us/app/health-bridge-for-ai/id6786152806) on your **iPhone (iOS 18+)**, then run three commands on your **Mac or Linux computer**.

1. **[Install the receiver](docs/setup.md#install-the-receiver)** on your computer.

   **Homebrew**

   ```bash
   brew install roian6/tap/health-bridge
   ```

   **PyPI with uv** *(guided setup uses Node.js 22+)*

   ```bash
   uv tool install apple-health-ai-bridge
   ```

   For [Cloud sync (Beta)](docs/icloud-mailbox-service.md) on a Mac, also download the matching signed helper from [GitHub Releases](https://github.com/roian6/apple-health-ai-bridge/releases/latest).

2. **Pair your iPhone.** Run setup and pick a connection.

   ```bash
   health-bridge setup
   ```

   | Connection | When to use it |
   | --- | --- |
   | Direct connection | At home or away over Tailscale Serve or another private HTTPS route |
   | Home Wi-Fi only | On a trusted home network over unencrypted HTTP |
   | Cloud sync (Beta) | On a Mac with iCloud Drive and the same Apple Account as your iPhone |

   Scan the QR code with iPhone Camera, tap **Connect**, choose what to share, and tap **Sync Now**. Turn on **Automatic Sync** for background updates. Run `health-bridge doctor` to check the first sync and look for **Last transfer confirmed** on your iPhone.

3. **Connect your AI.** Pick a [local client](#choose-your-ai), reload the app, and [ask your first question](docs/setup.md#ask-your-first-question).

   ```bash
   health-bridge connect
   ```

<details>
<summary>Using SSH, no Node.js, or an older release?</summary>

- **SSH or small terminal:** For Direct or Home Wi-Fi, choose the pairing code option during `health-bridge setup`. In the iPhone app, tap **Use a code instead**, enter the full server address and invitation code, then tap **Connect**.
- **No Node.js or scripts:** Guided setup uses Node.js 22+ (installed automatically with Homebrew). [Flag-based setup](docs/reference/cli.md#flag-based-setup), JSON output, and MCP work without Node.js.
- **Older release:** Confirm `health-bridge --help` lists `doctor` and `connect`. If either is missing, follow your release’s guide in [`docs/`](docs/) or check the [latest release](https://github.com/roian6/apple-health-ai-bridge/releases/latest).

</details>

## Choose your AI

Run `health-bridge connect` to configure a local client below, or see the [client guide](docs/clients.md).

<table width="100%">
<tr>
<td width="50%" align="center"><a href="docs/clients.md#chatgpt-desktop"><img src="assets/clients/codex-openai-mark.svg" alt="" width="24" height="24"><br>ChatGPT Desktop</a></td>
<td width="50%" align="center"><a href="docs/clients.md#claude-desktop"><img src="assets/clients/claude-desktop-mark.svg" alt="" width="24" height="24"><br>Claude Desktop</a></td>
</tr>
<tr>
<td width="50%" align="center"><a href="docs/clients.md#claude-code"><img src="assets/clients/claude-code-mark.svg" alt="" width="24" height="24"><br>Claude Code</a></td>
<td width="50%" align="center"><a href="docs/clients.md#codex-cli"><img src="assets/clients/codex-openai-mark.svg" alt="" width="24" height="24"><br>Codex CLI</a></td>
</tr>
<tr>
<td width="50%" align="center"><a href="docs/clients.md#openclaw-manual-configuration"><img src="assets/clients/openclaw.svg" alt="" width="24" height="24"><br>OpenClaw</a></td>
<td width="50%" align="center"><a href="docs/clients.md#hermes-agent"><img src="assets/clients/hermes-agent.svg" alt="" width="24" height="24"><br>Hermes Agent</a></td>
</tr>
<tr>
<td width="50%" align="center"><a href="docs/clients.md#vs-code-local-format"><img src="assets/clients/vscode.svg" alt="" width="24" height="24"><br>Visual Studio Code</a></td>
<td width="50%" align="center"><a href="docs/clients.md#lm-studio"><img src="assets/clients/lm-studio.svg" alt="" width="24" height="24"><br>LM Studio</a></td>
</tr>
</table>

<details>
<summary>More local clients (OpenCode, GitHub Copilot CLI, Antigravity CLI, Grok Build, Warp, ...)</summary>

<table width="100%">
<tr>
<td width="50%" align="center"><a href="docs/clients.md#cherry-studio"><img src="assets/clients/cherry-studio.svg" alt="" height="24"><br>Cherry Studio</a></td>
<td width="50%" align="center"><a href="docs/clients.md#github-copilot-cli"><img src="assets/clients/github-copilot.svg" alt="" width="24" height="24"><br>GitHub Copilot CLI</a></td>
</tr>
<tr>
<td width="50%" align="center"><a href="docs/clients.md#grok-build"><picture><source media="(prefers-color-scheme: dark)" srcset="assets/clients/grok-build-dark.svg"><img src="assets/clients/grok-build.svg" alt="" width="21" height="24"></picture><br>Grok Build</a></td>
<td width="50%" align="center"><a href="docs/clients.md#opencode"><picture><source media="(prefers-color-scheme: dark)" srcset="assets/clients/opencode-logo-dark.svg"><img src="assets/clients/opencode-logo-light.svg" alt="" width="19" height="24"></picture><br>OpenCode</a></td>
</tr>
<tr>
<td width="50%" align="center"><a href="docs/clients.md#antigravity-cli"><img src="assets/clients/antigravity.svg" alt="" width="24" height="24"><br>Antigravity CLI</a></td>
<td width="50%" align="center"><a href="docs/clients.md#warp"><img src="assets/clients/warp.svg" alt="" width="24" height="24"><br>Warp</a></td>
</tr>
<tr>
<td width="50%" align="center"><a href="docs/clients.md#amp"><img src="assets/clients/amp.svg" alt="" width="24" height="24"><br>Amp</a></td>
<td width="50%" align="center"><a href="docs/clients.md#factory-droid"><img src="assets/clients/factory-droid.svg" alt="" width="24" height="24"><br>Factory Droid</a></td>
</tr>
<tr>
<td width="50%" align="center"><a href="docs/clients.md#goose"><img src="assets/clients/goose.svg" alt="" width="24" height="24"><br>Goose</a></td>
<td width="50%" align="center"><a href="docs/clients.md#pi"><img src="assets/clients/pi.svg" alt="" width="24" height="24"><br>Pi</a></td>
</tr>
</table>

[Other local MCP clients](docs/setup.md#connect-an-mcp-client-intentionally) work with the same read-only server over local stdio.

</details>

<details>
<summary>Cloud personal agents (Claude Duet, OpenAI dots, Gemini Agent, Grok Bot, Muse)</summary>

Cloud-hosted agents have separate connection guides.

<table width="100%">
<tr>
<td width="50%" align="center"><a href="docs/clients.md#claude-duet"><img src="assets/clients/claude-duet.svg" alt="" width="24" height="24"><br>Claude Duet</a></td>
<td width="50%" align="center"><a href="docs/clients.md#openai-dots"><img src="assets/clients/openai-dot.svg" alt="" width="24" height="24"><br>OpenAI dots</a></td>
</tr>
<tr>
<td width="50%" align="center"><a href="docs/clients.md#gemini-agent"><img src="assets/clients/gemini.svg" alt="" width="24" height="24"><br>Gemini Agent</a></td>
<td width="50%" align="center"><a href="docs/clients.md#grok-bot"><img src="assets/clients/grok-bot.png" alt="" width="24" height="24"><br>Grok Bot</a></td>
</tr>
<tr>
<td colspan="2" align="center"><a href="docs/clients.md#muse"><img src="assets/clients/muse.svg" alt="" width="24" height="24"><br>Muse</a></td>
</tr>
</table>

</details>

## Manage your setup

| Task | Run on the receiver computer |
| --- | --- |
| Check receiver health and sync status | `health-bridge doctor` |
| List paired phones or add one | `health-bridge devices` or `health-bridge devices add` |
| Control guided Direct and Home Wi-Fi background receivers | `health-bridge start`, `health-bridge stop` or `health-bridge restart` |
| Check recent activity | `health-bridge logs` |
| Disconnect an AI client | `health-bridge disconnect` |
| Refresh settings after [upgrading the receiver](docs/setup.md#upgrade-the-receiver) | `health-bridge update` |
| Remove managed setup and keep records and paired phones | `health-bridge uninstall` |

See the [CLI reference](docs/reference/cli.md) for previews, script options and recovery.

## Privacy

Health access and MCP queries are **read-only**. Your records stay on your computer, and you choose which clients can query them. If a client sends results to a cloud model, that provider’s privacy settings and policies apply.

[Privacy policy](https://healthbridge.chanhyo.dev/privacy) · [Security model](.github/SECURITY.md) · [Remove local data](docs/setup.md#remove-local-bridge-data)

## Community examples

- [Apple Watch Health Monitor](https://github.com/purge-unlimited/apple-watch-health-monitor/blob/main/docs/apple-health-bridge.md) includes a community-maintained synthetic walkthrough for manually importing sleep duration and resting heart rate.

## Join the community

Have a question or a prompt you’d like to share? Join us on [Discord](https://healthbridge.chanhyo.dev/discord/) for setup help, ideas from other users, and release news.

## Documentation

- [Weekly review synthetic walkthrough](docs/examples/weekly-review.md)
- **Install and use:** [Setup and troubleshooting](docs/setup.md) · [Supported data](docs/supported-health-data.md) · [Support](https://healthbridge.chanhyo.dev/support)
- **Understand and build:** [Architecture](docs/architecture.md) · [Compatibility](docs/versioning.md) · [Batch protocol](docs/reference/batch-v1.md) · [SQLite schema](docs/reference/sqlite-v1.md) · [Brand guide](docs/brand.md)
- **Contribute:** [Development setup](.github/CONTRIBUTING.md) · [Contribution ideas](docs/contribution-ideas.md) · [Build the iPhone app](docs/self-build.md)

## License

<a href="LICENSE"><img src="https://img.shields.io/github/license/roian6/apple-health-ai-bridge?label=&amp;style=flat-square" alt="License: Apache-2.0" height="20"></a>

Apple Health AI Bridge is an independent open-source project and is not affiliated with, endorsed by, or sponsored by Apple Inc.
