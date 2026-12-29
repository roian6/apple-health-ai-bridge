# CLI reference

[Install `health-bridge`](../setup.md#install-the-receiver) with Homebrew, uv or a verified GitHub release.
On the receiver computer, run `health-bridge setup` to pair your iPhone, then
`health-bridge doctor` to check receiving. Use `health-bridge connect`
separately to grant a local AI client read access. Use `health-bridge devices`
to review paired phones.

Interactive screens require Node.js 22 or newer. The [setup flags](#flag-based-setup),
noninteractive profile commands, `--json` output, queries and stdio MCP work
without Node. In a source checkout, prefix commands with `uv run`. `--version` prints the
installed version. `--help` on any command or group lists its current options
without performing the operation.

Options below are required unless a default or optional status is stated.
Paths are local filesystem paths. Use an owner-only directory for databases and
secret outputs. Query and status commands read committed data. Setup, ingest,
receiver administration, profile edits and mailbox commands can change local state.
See [setup](../setup.md) for pairing and network configuration.

## Maintain a guided installation

Use the same account and configuration location that you used for setup.
Keep command output private because it can include local filenames.

| Command | Options | What happens |
| --- | --- | --- |
| `health-bridge update` | Optional `--apply`, `--json` | Review the installed receiver and refresh managed service and client settings after an upgrade. |
| `health-bridge uninstall` | Optional `--apply`, `--json` | Review the components the CLI can safely remove. Keep local records and paired phone keys. |

In an interactive terminal, review the plan and explicitly confirm any changes. For a
read-only preview, run `health-bridge update --json` or
`health-bridge uninstall --json`. Noninteractive use also defaults to a
preview. A script must supply `--apply` to make changes. You can combine
`--apply` with `--json`. Recheck the plan if settings change.

**Update.** [Upgrade the receiver](../setup.md#upgrade-the-receiver)
first. The command uses the installed executable. It never downloads or
installs a package, changes `PATH`, replaces the signed Mac helper or
downgrades the database. It checks saved references against ownership
records and tests the local MCP connection when refreshing client entries.
A matching installation reports `up_to_date` without contacting a release
server. This compares settings with the installed version only.
A receiver you stopped stays stopped. For a supported schema upgrade, close
database readers and stop receiving first. The CLI makes a private backup
before migrating the idle store. A later failure can leave that schema in
place. Check each reported step and keep the backup. If the database requires
a newer receiver, install a compatible release before continuing.

**Uninstall.** The first choice is **Keep setup**. Removal is limited to the
verified user service, a private Tailscale Serve listener created for this
installation on port `8443`, unchanged recorded client entries and owned
pending pairing pages. Uninstall revokes unused invitations by setting
`pairing_invitations.revoked_at`. Synced health records and paired phone
access keys stay intact. Check manually added or modified client access yourself. Independently managed services, borrowed listeners and unverified
entries stay untouched. The command keeps the database, health records,
paired phone keys, private backups, signed helper and installed tools. To
restore receiving later, run `health-bridge setup` and select **Restore
receiving setup**. The default is **Keep uninstalled for now**. Run
`health-bridge connect` separately to grant client access again. See
[Remove local bridge data](../setup.md#remove-local-bridge-data) if you want
to delete the local database instead.

The JSON result has `schema_version` 1 and fields `action`, `state`, `message`,
`changes`, `kept`, `outcomes` and `hint`. Both commands can report `preview`.
Update can return `updated` or `up_to_date`. Uninstall can return `removed`
or `nothing_to_remove`. These states exit 0. An invalid request exits 2.
For `partial`, `unavailable`, `incompatible` or `conflict`, read the
individual outcomes and guidance before retrying. These states exit 1.
If a profile changed outside the CLI, leave your edits in place and check
which entry still grants access before deciding what to remove.
If the entry is missing or the file was deleted or replaced, confirm the original profile selection
in `disconnect` or review `uninstall` to clear stale tracking only. This
leaves the external file untouched and the app may still have access.

After reinstalling at a new path, you can review and apply `update` to
associate a retained database with the verified executable without starting
receiving. Alternatively, approve the new path when restoring with `setup`.

## Synthetic quickstart

From the repository root, set `QA_DB` to a new database filename inside a private
temporary directory (for example, `QA_DIR=$(mktemp -d)` followed by
`QA_DB="$QA_DIR/reference.sqlite"`). Then run:

```bash
uv run health-bridge init --db "$QA_DB"
uv run health-bridge ingest-fixture --db "$QA_DB" --input fixtures/health_bridge_batch_v1.synthetic.json
uv run health-bridge status --db "$QA_DB" --json
uv run health-bridge query synced-metrics --db "$QA_DB"
uv run health-bridge query timeseries --db "$QA_DB" --types steps --start-time 2026-06-01T00:00:00Z --end-time 2026-06-08T00:00:00Z
uv run health-bridge query workouts --db "$QA_DB" --start-date 2026-06-01 --end-date 2026-06-08
uv run health-bridge query sleep-summary --db "$QA_DB" --start-date 2026-06-01 --end-date 2026-06-08
uv run health-bridge query daily-summary --db "$QA_DB" --start-date 2026-06-01 --end-date 2026-06-08
uv run health-bridge query explain-sources --db "$QA_DB"
uv run health-bridge query supported-timeseries-types --category body
uv run health-bridge status --db "$QA_DB" --markdown
uv run health-bridge mcp smoke --db "$QA_DB"
uv run health-bridge query latest-sleep-period --db "$QA_DB" --timezone Asia/Kolkata --reference-time 2026-06-08T04:00:00Z
uv run health-bridge query sleep-report --db "$QA_DB" --timezone Asia/Kolkata --local-date 2026-06-04 --reference-time 2026-06-08T04:00:00Z
```

The fixture produces three samples, one workout, and one sleep session. The steps
query returns one point with value `4321.0` and unit `count`; workouts returns one
1920-second walking session. Daily summary returns seven days. These are synthetic
examples. Remove your temporary directory when finished.

## Local AI connections

`health-bridge connect` opens a separate picker on an interactive terminal
with Node.js 22 or newer. `health-bridge disconnect` selects a profile to
remove a recorded entry. Confirm changes in the picker. With a client ID
or profile flags, both commands preview changes by default and require
`--apply` to edit a file. These flag-based commands work without Node.

| Command | Inputs | Behavior |
| --- | --- | --- |
| `health-bridge connect` | `name` or `--client ID`, profile selection below | Preview the read-only MCP entry. Add `--apply` to save and check it. |
| `health-bridge disconnect` | Same client and profile | Preview removal. Add `--apply` to remove only the unchanged entry recorded for that profile. |

Run the client and stdio server on the computer storing the database.
Read-only access prevents changes to Apple Health. The app can read synced
records and its AI model provider may process answers. A hosted agent or a
laptop cannot use a path on another computer. Over SSH, specify `--host local`
only when the client runs on the SSH host. You can also supply this computer's
hostname. Use `--db PATH` for an existing local database outside the saved or
default location. Use absolute paths for all file and directory options.

- **Claude Desktop** (`claude-desktop`) uses the current Mac user's Claude
  profile. On other systems, supply `--config PATH` explicitly. Fully quit
  (Cmd+Q on Mac) and reopen the app after saving.
- **Claude Code** (`claude-code`) uses the top-level servers in
  `~/.claude.json` with `--scope user`, or `.mcp.json` with
  `--workspace PATH`. Start a new session and review the trust prompt.
- **Grok Build (Cursor)** (`cursor`) uses `~/.cursor/mcp.json` with
  `--scope user`, or `.cursor/mcp.json` with `--workspace PATH`.
  Reload the local Agents Window and review its MCP settings.
- **VS Code** (`vscode`) needs the exact local user file from **MCP: Open
  User Configuration** via `--config PATH`, or a deliberate project
  selection via `--workspace PATH` for `.vscode/mcp.json`.
  Reload the window, review trust and start the server in **MCP: List Servers**.

The following clients also support automatic file edits. Use `--scope user`
for a user profile or `--workspace PATH` for a listed project profile.

| Client ID | User file | Project file |
| --- | --- | --- |
| `codex` | `~/.codex/config.toml` | `.codex/config.toml` |
| `chatgpt-desktop` | Same file as Codex CLI | — |
| `hermes` | `~/.hermes/config.yaml` | — |
| `goose` | `~/.config/goose/config.yaml` | — |
| `opencode` | `~/.config/opencode/opencode.json` or `.jsonc` | `opencode.json` or `opencode.jsonc` |
| `openclaw` | `~/.openclaw/openclaw.json` | — |
| `antigravity` | `~/.gemini/config/mcp_config.json` | `.agents/mcp_config.json` (recommended) |
| `copilot-cli` | `~/.copilot/mcp-config.json` | — |
| `pi` | `~/.pi/agent/mcp.json` | `.pi/mcp.json` |
| `amp` | `~/.config/amp/settings.json` | `.amp/settings.json` |
| `factory-droid` | `~/.factory/mcp.json` | — |
| `lm-studio` | `~/.lmstudio/mcp.json` | — |

Codex CLI and ChatGPT Desktop respect `CODEX_HOME`. An equivalent entry
remains owned by the client that created it. Hermes respects `HERMES_HOME`.
OpenClaw uses `OPENCLAW_CONFIG_PATH` before `OPENCLAW_STATE_DIR`. OpenCode
respects `XDG_CONFIG_HOME`, `OPENCODE_CONFIG` and `OPENCODE_CONFIG_DIR`. If
overrides overlap, `OPENCODE_CONFIG_CONTENT` is set or both files exist,
check which file the app reads and supply its absolute path with `--config`.
If the picker finds both files, select **Choose the exact file now** and
enter that path.
Antigravity user scope grants access across projects and uses a different
file from the Gemini CLI settings.

Cherry Studio (`cherry-studio`) and Warp (`warp`) use guided manual steps.
OpenClaw also uses manual steps for rich JSON5 or included settings. In
these cases `connect` checks local MCP and provides the resolved fields or
snippet. `disconnect` explains removal. Both return `state="manual"` on
success in schema-v1 JSON and leave all files unchanged even with `--apply`.
See the [client recipes](../clients.md) for app-specific instructions.

Use `--config PATH` for an alternate user profile. Project selection implies
`--scope project`. Keep private paths out of version control. Claude profiles
use JSON. Cursor and VS Code also support JSON comments and trailing commas.
After argument parsing, `--json` emits one schema-v1 result on stdout, while
Typer option-parsing errors exit 2 with a diagnostic on stderr.
Before applying a change the CLI prints the selected host, profile, entry
and access notice to stderr. Existing files have an owner-only backup.
A successful local check can read an empty store and does not test a vendor
app or an AI response.

A verified reinstall at the same location preserves recorded connections.
If the entry was deleted or the profile was removed or replaced,
`disconnect` can offer to clear only the old tracking record. The profile
stays untouched and the app may still have access. Check its settings before reconnecting.

## Database and setup

| Command | Inputs | Output and behavior |
| --- | --- | --- |
| `health-bridge init` | `--db PATH` | Initializes/migrates the database; prints `initialized: PATH`. Unsafe group/other-writable parent directories are rejected. |
| `health-bridge ingest-fixture` | `--db PATH`, `--input PATH` to batch-v1 synthetic JSON | Ingests a fixture; prints `ingested:` followed by integer `sources`, `health_types`, `samples`, `workouts`, `sleep_sessions`, `deleted_records`, `sync_cursors` counts. Invalid fixture/schema or storage failures exit 1. |
| `health-bridge doctor` | Optional `--db PATH`, `--json` | Checks the saved or default receiver locally. Reports installation state, database access, heartbeat age, last accepted sync age and paired device count. No setup, database repairs or network requests. |
| `health-bridge status` | `--db PATH`; optional `--json`, `--markdown`, `--output PATH` | Default: table counts and `last_sync_status`, plus `last_sync_error` when present. JSON is the [MCP status model](mcp.md#get_bridge_status); Markdown is its context rendering. JSON/Markdown are mutually exclusive. `--output` requires one and writes it to a file, printing `wrote: PATH`. |
| `health-bridge setup` | Optional `--guided` or options below | In a terminal, guides receiving and pairing. Flag-based setup creates a private page and verifies local MCP without starting a receiver. |
| `health-bridge devices` | Optional `--db PATH`, `--json` | Lists active phones and their IDs without creating a database. |
| `health-bridge devices list` | Optional `--db PATH`, `--json` | Same read-only list, with plain text when Node is unavailable. |
| `health-bridge devices add` | Interactive terminal and Node.js 22 or newer | Creates or resumes a separate invitation on the saved receiver. |
| `health-bridge devices remove` | `device_id`, optional `--yes` | Confirms the exact ID before removing access. Local records, Apple Health data and other paired devices are preserved. |

Use the ID from the device list even if two phones have the same label.
For Cloud sync (Beta), use the same Apple Account on both devices and follow
the [signed helper verification instructions](../icloud-mailbox-service.md)
before selecting the local release folder. If pairing was cancelled, retry
the same cancellation on the iPhone. Keep the receiver running until the
phone confirms the cancellation.

Use `health-bridge doctor` on the receiving computer. A fresh installation
reports “Not set up yet” and exits 0. Use `--db PATH` to inspect an existing
database managed separately. A missing explicit path, unsafe or busy database,
or unverifiable installation exits 1. Keep existing locks and write logs intact
and retry when writes finish.

On macOS, when no saved or default database is found and you omit `--db`,
`doctor` can recognize a running external Mailbox LaunchAgent
with explicit database and mailbox paths. The `external_mailbox_running`
service status confirms only that the job is running. The CLI leaves the
job and its database alone. Review the [Mailbox upgrade guide](../icloud-mailbox-service.md#upgrade-or-reconfigure)
with the job's owner before changing the installation.

Use `health-bridge devices --db PATH` to list phones on an existing receiver.
An unreadable or missing path exits 1. Adding or removing a phone always
uses the saved receiver.

If Direct setup was interrupted, `doctor` may already count a paired phone
while `devices` reports `verification_pending` and exits 1. Run
`health-bridge setup` to finish verifying the route, then run
`health-bridge devices` again.

Interactive terminals can show a guided summary with Node.js 22 or newer.
Plain text and `--json` work without Node. JSON schema version 1 includes
`schema_version`, `installation`, `database`, `service`, `heartbeat_age_seconds`,
`last_accepted_age_seconds` and `paired_devices`. Unknown ages and counts are
null. Sync activity covers the whole receiver and cannot confirm a particular
phone's sync.

Migration `012_catalogue_coverage_index` builds a samples covering index for
catalogue counts and timestamp bounds. Upgrading a populated database needs
additional disk space for the index and temporary build files. Initialization,
including the first ingest after upgrade, builds it synchronously and can wait
for readers or writers. Repeated initialization does not rebuild it. Read-only
queries can still read an unmigrated database without creating the index.

### Guided receiving

Run `health-bridge setup` by itself in a terminal with Node.js 22 or newer.
Use `health-bridge setup --guided` to request the interactive flow explicitly.
For scripts or piped output, use [`--receiver-url` and the setup flags](#flag-based-setup).
Choose Direct for private HTTPS, Home Wi-Fi for unencrypted local HTTP or,
on a Mac, Cloud sync (Beta) for encrypted iCloud Mailbox. Guided setup saves
receiving settings. Direct and Home Wi-Fi offer a background service when
available or a command to run in a terminal. Run setup again to resume or
to show a missing foreground receiver’s start command.

Scan the QR code with iPhone Camera, tap the banner to open Health Bridge for AI,
then tap **Connect**. Tap **Allow Health Access**, choose what to share and
tap **Sync Now**. Check **Last transfer confirmed** on the phone. A terminal
resize or retry keeps the same active 20-minute invitation. Keep the QR
code and any Direct manual code private. If a Direct QR does not fit, choose
the code option. On iPhone, tap **Use a code instead** and enter the full
server address and invitation code. If Direct pairing stalls, open the
pairing options with **R** to check the phone-facing health address in Safari.
The initial Direct route check can record a 401 in
receiver diagnostics because it tests capabilities without signing in.

The following commands use the saved installation. Service controls require
a verified per-user Direct or Home Wi-Fi background receiver. For a manually started receiver, use
its terminal or your existing service manager. Stopping the receiver leaves
private forwarding settings in place.

| Command | Inputs | Behavior |
| --- | --- | --- |
| `health-bridge start` | None | Turns on automatic start, starts the receiver if needed and checks local health. |
| `health-bridge stop` | None | Stops the receiver and turns off automatic start. |
| `health-bridge restart` | None | Restarts the receiver, enables automatic start and checks local health. |
| `health-bridge logs` | Optional `--limit N` (1–200, default 20), `--follow` | Shows redacted event summaries for the last day. Gap markers indicate omitted or dropped events. Follow watches for up to five minutes. Press Ctrl+C to finish sooner. |

### Flag-based setup

Use `health-bridge setup` with the options below to create a pairing page
without starting a service. These options work without Node.js.

| Option | Type/default and purpose |
| --- | --- |
| `--receiver-url` | Required string: exact phone-reachable `/v1/batches` URL on your configured private route. Documentation hostnames are rejected. |
| `--db` | Path, default `~/.local/share/health-bridge/health.sqlite`. |
| `--setup-page` | Path, default `~/.local/share/health-bridge/pairing.html`; contains a temporary pairing secret. |
| `--label` | String, default `iPhone`. |
| `--transport` | `direct` (default) or explicit `icloud-mailbox`. |
| `--mailbox-root` | Optional existing macOS iCloud Documents `HealthBridgeMailbox/v1` path, required for mailbox mode. |
| `--icloud-container-identifier` | Optional string identifying the expected mailbox container, required for mailbox mode. |
| `--receiver-host`, `--receiver-port` | Bind host string `127.0.0.1`, integer port `8765` (1-65535). |
| `--allow-nonlocal-receiver-address` | Flag, default false; permits an intentional numeric HTTP proxy address not assigned to this host. |
| `--configure-client` | Optional repeatable client name (`hermes` or `openclaw`); explicitly configures and verifies selected clients. Omission leaves client settings alone. |
| `--json` | Flag, default false; emits the secret-redacted setup manifest. |

The setup JSON has `schema_id: "health_bridge.onboarding"`, `schema_version: 2`;
string paths/URLs `db`, `receiver_url`, `receiver_health_url`, `setup_page`;
`pairing_schema_id`, `invitation_expires_at`, `selected_transport` strings;
`receiver_start_command`, `local_mcp_self_test_command`, `next_steps` arrays of
strings; `local_mcp_status`, `client_configuration_status`, `warning` strings;
`detected_mcp_clients`, `configured_mcp_clients` string arrays. `access_descriptors`
contains objects with `id`, `protocol`, `transport`, `command` strings, `args`
string array, nullable `cwd`, and `env_refs` string map. `registrar_plans` contains
`name` string, `detected` boolean, `add_command` and `verify_command` string arrays.
Invalid route/transport/client configuration exits 1.

## Queries

`health-bridge query` prints one JSON object per invocation. Its output models
are the same as the matching [MCP tools](mcp.md#tools), including provenance,
missing-data notes, and truncation. All queries except the static supported-type
catalog require `--db PATH`.

| Command | Additional inputs | Output |
| --- | --- | --- |
| `health-bridge query synced-metrics` | None | `list_synced_metrics`: all retained record counts, per-metric bounds, nullable `stored_coverage` record extents, and separate nullable `latest_sync_window` batch metadata. Legacy `period` is preserved and deprecated; see the MCP reference for coverage limitations. |
| `health-bridge query supported-timeseries-types` | Optional `--category STRING`, exact case-sensitive filter; no DB required | `list_supported_timeseries_types`: support/aggregation catalog. |
| `health-bridge query timeseries` | `--types STRING` (comma-separated codes), `--start-time STRING`, `--end-time STRING` | `get_timeseries`: at most 500 stored points. Spaces around type codes and empty comma entries are removed. |
| `health-bridge query workouts` | `--start-date STRING`, `--end-date STRING` | `get_workouts`: at most 500 sessions. |
| `health-bridge query sleep-summary` | `--start-date STRING`, `--end-date STRING` | `get_sleep_summary`: session count and stage seconds. |
| `health-bridge query latest-sleep-period` | `--timezone STRING` (IANA key), `--reference-time STRING` (UTC timestamp) | `get_latest_sleep_period`: latest ended observed group within seven local dates, with timestamps and overlap-safe asleep union evidence. |
| `health-bridge query sleep-report` | `--timezone STRING`; optional `--local-date STRING`, `--reference-time STRING`, `--include-intervals` flag | Recommended daily briefing: all observed periods ending on the local date, with recorded contributions, coverage and omission counts. Default date is the reference's local date; default reference captures current UTC once; interval evidence defaults off. |
| `health-bridge query daily-summary` | `--start-date STRING`, `--end-date STRING` | `get_daily_summary`: per-day counts, statistics, and qualified totals. |
| `health-bridge query explain-sources` | None | `explain_sources`: source and cursor metadata without cursor values. |

Use UTC `YYYY-MM-DDTHH:MM:SSZ` timestamps and `YYYY-MM-DD` dates, with ordered
inclusive-start/exclusive-end bounds. The CLI passes strings directly to query
functions; it does **not** apply MCP's strict date argument validation. Do not
depend on CLI rejection of malformed or reversed ranges. Date bounds select
workouts/sleep by UTC start date. Daily samples use `calendar_day` metadata when
present, otherwise UTC start date; see the MCP reference for timezone/completeness
and aggregation semantics. Empty matches succeed with empty data and notes;
daily queries still return entries for empty days. Missing data is unknown.

`latest-sleep-period` validates its arguments identically to MCP; invalid arguments
exit 2. Its explicit local-date search and inclusive observed-end cutoff are
described in [the MCP contract](mcp.md#get_latest_sleep_period). It can select naps,
excludes groups with future ends, and does not assert physiological completion.
Inspect `truncated` before using duration evidence; absent categories are null.

Use `sleep-report` for a daily briefing: fragmented sleep and a later nap remain
separate visible periods and all eligible periods contribute. It validates CLI
arguments identically to MCP and exits 2 on invalid input. `--include-intervals`
adds bounded evidence; otherwise each period's `evidence` is null. There is no
older-date fallback. See [the report contract](mcp.md#get_sleep_report) for complete
connected membership, global caps, unknown contributions and receiver stage limits.
Use `latest-sleep-period` for the different question of the most recently ended
recorded period; it may select only a later nap.

## MCP

`health-bridge mcp` provides local stdio integration without a hosted client.

| Command | Inputs | Output |
| --- | --- | --- |
| `health-bridge mcp start` | `--db PATH` | Reads newline-delimited JSON-RPC on stdin and writes responses on stdout until EOF. See [transport and errors](mcp.md#transport-and-shared-contracts). |
| `health-bridge mcp smoke` | `--db PATH` | JSON: `listed_tools` string array, `called_tool` (`list_synced_metrics`), `call_result` with `metrics` (`type_code` string/`record_count` integer) and `missing_data_notes`; `context_tool` and `context_result` with string `title`, booleans `has_store_counts`, `has_redaction_notes`, and array `forbidden_hits`. |

## Receiver

`health-bridge receiver` manages uploads and device access. Commands require
`--db PATH` except `smoke`; `start` can instead load `--service-config PATH`.

| Command | Inputs | Output and effects |
| --- | --- | --- |
| `health-bridge receiver start` | Optional `--host` (`127.0.0.1`), `--port` (8765); `--db` or `--service-config`; optional `--mailbox-root`, `--icloud-container-identifier` | Runs the HTTP receiver until stopped. Service config supplies validated mailbox settings; conflicting CLI overrides are rejected. No single JSON result. |
| `health-bridge receiver doctor` | Optional `--json` | Read-only local check of database access, service heartbeat, accepted runs and recent HTTP outcomes. Exits 1 if the database is unavailable. |
| `health-bridge receiver create-token` | `--label STRING`; exactly one of `--print-secret` or `--output-secret PATH` | Creates a token. Secret JSON has `label`, `token`, `token_prefix`, `warning` strings. File mode prints `label`, `secret_file`, `token_prefix`, `warning` instead. Refuses implicit secret stdout; output failure revokes the new token. |
| `health-bridge receiver create-pairing` | `--label STRING`, `--receiver-url STRING`; options below | Creates a single-use invitation by default and outputs JSON or a private setup page. |
| `health-bridge receiver list-devices` | Optional `--include-revoked` flag (false) | JSON `devices` array with string `device_ref`, `label`, `platform`, `last_paired_at`, and nullable string `revoked_at`. Empty list is valid. |
| `health-bridge receiver revoke-device` | `--device-ref STRING` from list-devices | JSON `revoked_device_ref` string and `revoked_token_count` integer. Invalid/unavailable references exit 1. |
| `health-bridge receiver revoke-token` | `--token-prefix STRING` | Revokes matching token; JSON `revoked_token_prefix` string. |
| `health-bridge receiver purge` | Optional `--confirm` flag (false) | Default dry run. Confirmation deletes only the validated database/sidecar scope. JSON has string `status`, `database`, `warning`, string array `paths`, boolean `confirm_required`; recovery failures add string `quarantine_path` and string arrays `quarantined_paths`, `truncated_paths`. Does not erase the phone's HealthKit store. |
| `health-bridge receiver smoke` | `--input PATH`, `--token STRING`; optional `--url` (`http://127.0.0.1:8765/v1/batches`) | POSTs the input batch to that endpoint. Prints response JSON plus integer `http_status`. This mutates the target receiver; use synthetic data. HTTP/network failures exit 1. |

Pairing options: `--transport` (`direct` by default, or `icloud-mailbox`),
optional `--mailbox-root` and `--icloud-container-identifier` (required in mailbox
mode), `--format` (`setup-page` default, `json`, or `deeplink`), `--setup-page PATH`
(required for setup-page), `--print-secret` (required for json/deeplink stdout),
and `--legacy-v1` (default false, issues a long-lived bearer bundle; no mailbox).
Normal setup-page JSON returns string `label`, `setup_page`, `pairing_schema_id`,
`invitation_expires_at`, `warning`. Deeplink mode replaces the page path with
secret `pairing_url`; JSON mode exposes the complete pairing bundle plus that
URL. Legacy summaries use `token_prefix` instead of invitation fields. Keep all
secret output private; neither the guide nor its examples need a live credential.

Purge statuses include `dry-run`, `purged`, `already-absent`, and
`recovery-required`. A busy/unsafe store or failed recovery exits 1. Follow the
reported recovery instructions before restarting the receiver.

### Diagnosing unattended sync

Run `health-bridge receiver doctor --db "$db"` on the receiver host. Reads
require a rollback journal database and the existing lifecycle lock file.
WAL databases and unavailable stores return exit 1. A heartbeat
older than 90 seconds is stale. Check the service and private `/health` route.
Run counts cover 24 hours. Ages measure the last successful Direct or Mailbox
ingest containing each record family. Migration `016_receiver_run_origin`
separates new fixture imports from syncs. Unattributed legacy runs may be
fixtures and are excluded from transport totals and ages.
A run can be empty or repeat old records.
Check the phone separately for source freshness and delivery confirmation.

Migration `015_receiver_diagnostics` adds local HTTP counts for the current
and previous 1,439 UTC minutes. Duration buckets (JSON only) count request
handling through response selection below 100 ms (`under_100_ms`) or above
one second (`over_1s`). The remaining requests took 100–1,000 ms.
The receiver groups observations in memory and writes counters periodically.
It defers counter and heartbeat writes when open database readers leave
limited capacity for uploads. It can drop observations when the queue or
pending counts reach capacity, or when database writes fail. The next
successful write reports losses. Shutdown allows up to half a second to
drain the queue. Unsaved counts are lost when the receiver exits.
Migration `017_receiver_service_generation` prevents an older writer from
marking a replacement service as stopped. The receiver records startup order
in a private `<database>.receiver.lock` file so clock changes cannot reverse it.
Stderr includes rate-limited JSON examples and interval totals.
The LaunchAgent rotates its private stderr file in place at 1 MiB, retaining
up to half of the file.

Replays count byte-identical accepted batches among 512 recent distinct
entries per server and store. Each paired installation has its own identity.
Unbound credentials share a scope, so identical bytes sent with two unbound
credentials count as a repeat. A restart or store change resets the cache.
Replays never suppress ingestion. The optional `User-Agent` must match a
known build such as `iOS/1.2.4-b60` exactly. Treat it as a client claim.
Keep reports and service logs private because they reveal activity timing.

## Mailbox

`health-bridge mailbox` manages explicit Encrypted iCloud Mailbox integration.
The production workflow requires macOS and the verified signed ACK helper.

| Command | Inputs | Output and effects |
| --- | --- | --- |
| `health-bridge mailbox import` | `--db PATH`, `--mailbox PATH` (per-device directory), `--once`; optional `--json` | One bounded import/ACK pass. Integer counts `imported`, `idempotent`, `quarantined`, `retryable`, `conflict`, `skipped`, as JSON or `key=value` text. Missing `--once` or unavailable/busy inputs exit 2; inspect counts even on success. |
| `health-bridge mailbox keys` | Group | Receiver mailbox identity operations. |
| `health-bridge mailbox keys doctor` | Optional `--state-dir PATH` (isolated temporary synthetic QA only), `--json` | Loads or creates local keys. JSON/text reports `status`, `state`, `signing_key_id`, `agreement_key_id`; JSON error has `status: "error"` and `error_code` and exits 2. Key material is omitted. |
| `health-bridge mailbox helper` | Group | Signed helper lifecycle. |
| `health-bridge mailbox service` | Group | Explicit per-user LaunchAgent lifecycle. |

Every helper/service command supports optional `--json` (default false), returning
`{"code":"..."}` on success or handled failure. Otherwise it prints `code: ...`
on success and a diagnostic on failure. Codes describe readiness/ownership; they
are not health data. Failure/not-ready status exits 1.

| Command | Other inputs | Effect |
| --- | --- | --- |
| `health-bridge mailbox helper verify` | `--archive PATH`, `--manifest PATH` | Structurally verifies downloaded helper assets against the installed component version; success code `valid`. |
| `health-bridge mailbox helper install` | `--archive PATH`, `--manifest PATH` | Verifies and installs an exact signed helper without overwriting foreign content. |
| `health-bridge mailbox helper status` | None | Readiness code, successful only for `ready`. |
| `health-bridge mailbox helper uninstall` | None | Retires only an owned helper generation. |
| `health-bridge mailbox service validate` | `--executable PATH`, `--db PATH`, `--mailbox-root PATH`, `--icloud-container-identifier STRING` | Validates inputs without installing. Executable must be absolute; DB/root must already exist. |
| `health-bridge mailbox service install` | Same four options as validate | Installs and starts the per-user service; requires ready helper. |
| `health-bridge mailbox service upgrade` | Same four options as validate | Replaces an owned service generation with validated settings. |
| `health-bridge mailbox service status` | None | Inspects service/helper/health; successful only for `running_healthy`. |
| `health-bridge mailbox service restart` | None | Restarts owned service with bounded recovery. |
| `health-bridge mailbox service uninstall` | None | Stops service and removes only owned service files; already uninstalled is successful. |

Common service states include `not_installed`, `manifest_drift`, `helper_not_ready`,
and `helper_drift`. Unsupported hosts and invalid ownership/permissions fail;
do not treat an emitted JSON object as proof of success without the exit status.

## Developer helpers

`health-bridge dev` contains explicit setup and diagnostic helpers. These are not
needed for ordinary read-only queries. All commands below require `--db PATH`.

| Command | Additional options | Output and behavior |
| --- | --- | --- |
| `health-bridge dev receiver-systemd` | `--host` (`127.0.0.1`), `--port` (8765), `--working-directory PATH` (cwd), `--service-name` (`health-bridge-receiver`) | JSON strings `service_name`, `unit_path`, `unit_text`, `warning`; string arrays `write_unit_command`, `enable_now_command`, `restart_command`, `stop_command`, `health_check_command`. Generates instructions; does not install/start systemd. |
| `health-bridge dev device-session` | `--label` (`ios-companion`), `--receiver-url` (`http://127.0.0.1:8765/v1/batches`), `--setup-page` (`.tmp/health-bridge-device-session.html`), `--receiver-host` (`127.0.0.1`), `--receiver-port` (8765), `--watch-seconds` (7200) | Creates local session/pairing page. JSON has string paths/URLs/label, `pairing_schema_id`, `invitation_expires_at`, integer `baseline_sync_run_id`, command arrays `receiver_start_command`, `receiver_systemd_command`, `watch_new_sync_runs_command`, `validate_anchored_steps_command`, string array `next_steps`, string `warning`. |
| `health-bridge dev validate-anchored-steps` | `--source-key` (`apple_health.phone`) | JSON `schema_id`, `source_key`, `type_code`, `verdict` strings; integer `raw_sample_count`, `legacy_daily_sample_count`, `sample_tombstone_count`, `legacy_daily_tombstone_count`; booleans `has_anchor_cursor`, `has_bootstrap_cursor`; nullable timestamps `latest_raw_sample_end`, `latest_tombstone_deleted_at`; `missing_data_notes` string array. No cursor values. |
| `health-bridge dev watch-sync-runs` | Required `--after-sync-run-id INTEGER`; `--timeout-seconds` (7200), `--poll-seconds` (2.0) | JSON lines: `event: "new_sync_run"` with sync ID/status/timestamps/counts/error/window metadata; final `event: "watch_timeout"` with integer `after_sync_run_id`, `elapsed_seconds`, integer array `seen_sync_run_ids`. |

Older hidden `dev-*` aliases remain compatibility surfaces; use the visible
`dev` commands for new scripts.

## Exit and error handling

Exit 0 means the command completed; Typer usage errors (missing options, invalid
option types) normally exit 2. Handled database access failures exit 1 with
`Health Bridge database is unavailable.` Never assume an empty store and an
unavailable database are interchangeable. Other handled failures are noted above;
unexpected exceptions can exit nonzero with diagnostic output. Default human
output is not a stable parsing format: prefer JSON where offered and inspect
the process exit status. The long-running MCP server reports per-request errors
inside JSON-RPC rather than exiting for each invalid call.
