# Versioning and compatibility

Apple Health AI Bridge contains independently released components. Always include the component name when presenting a version; the phrase “repository version” is intentionally avoided because a Git checkout is identified by a commit or tag, not by a single product version.

## Current installation default

| Surface | Version | Identifier or distribution |
| --- | --- | --- |
| Receiver/CLI | `1.2.1` | Published as `receiver-v1.2.1` |
| iOS Companion | `1.2.1` (build `56`) | [App Store](https://apps.apple.com/us/app/health-bridge-for-ai/id6786152806); [TestFlight](https://testflight.apple.com/join/GF4dbSEV) is a separate beta whose installed build must be checked |
| Batch Protocol | `1.0.0` | `health_bridge.batch.v1` |

Use the maintained [setup guide](setup.md) for installation and existing-user upgrades, and check the installed app version and build before pairing. Encrypted iCloud Mailbox remains an explicit opt-in, Mac-only Beta with the separately verified `1.2.1` helper from the same release; Direct remains the default transport.

The authoritative machine-readable source mapping is [`component-versions.json`](../component-versions.json). It declares `release_scope` explicitly. Validation compares the index with the Python package, Xcode settings and canonical Batch fixture. Matching source version labels do not mean every later commit on `main` shipped in build `56`; only the signed iOS checkpoint and App Store Connect distribution record identify that build's exact source. Published tags, signed source notes, and release assets retain their frozen identities.

### One stable release branch

`main` integrates development; `release` is the single protected stable source branch. Promote reviewed main changes through a two-parent merge into release so repeated promotions preserve ancestry. Short fixes may squash into release and are forward-ported to main when needed. Do not reset, rebase or reverse-merge the stable branch to synchronize it. Main retains its squash and linear-history rules.

A candidate identifies an exact source commit/tree, component baseline, genuine signed annotated tag object and workflow run/attempt/artifact. Neither branch tip is the release identity. Subsequent main or release commits do not invalidate a frozen candidate.

[`release-policy.json`](../.github/release/release-policy.json), fetched from current protected default main, supplies the authority. Qualification verifies visible active release protection, an exact GitHub-verified squash or two-parent PR merge, approval of the reviewed head, and passing release-push checks on the final source SHA. Administrators must separately confirm that protection has no bypass actors: GitHub hides that list from read-only tokens. Required contexts remain **Python quality and package checks**, **Swift tests and unsigned app builds**, and **Analyze Python**. An [independent approval](release-operations.md#prerequisites) must cover the exact PR head and satisfy GitHub’s last-push rule. No specific review provider is required. Candidate-local policy and caller claims cannot grant authority. Trusted-main revocations stop continuation.

Receiver transitions use the last actually published stable Receiver release. Drafts and existing tags do not establish a published baseline. Same-line patch gaps require exact retired unpublished tag records; the records preserve the original tag object and explain the skipped number. The unconsumed `receiver-v1.1.4` maintenance grant is retired; its existing tag remains immutable. The retirement does not prohibit descendants of its source.

A preparation commit and later reviewed fixes may retain the candidate version. Compare the final source with the published Receiver and the appropriate iOS checkpoint. For example, Receiver/CLI `1.2.1` records iOS build `52`. Build `54` passed the required tag checks. Builds `55` and `56` did not, so their numbers remain reserved but they cannot establish compatibility for a Receiver-only release. A later eligible checkpoint can replace the app reference without changing the published Receiver metadata. App Store and TestFlight availability require separate distribution evidence.

### Candidate and publication provenance

Candidate preparation runs `release.yml@refs/heads/release` at the dispatched source SHA. It imports and verifies the genuine local signed tag against registered maintainer signing keys, runs source/package gates and emits an immutable Actions artifact. It creates neither a public tag ref nor a GitHub Release. Remote tag verification remains pending.

Publication runs `publish-release.yml@refs/tags/<tag>` at that same source SHA behind the existing tag-only `github-release` environment. Release metadata v4 selects strict branch-based core provenance; v3 retains historical tag-based verification. Both roles require exact source and signer digests and exact subject sets. The helper manifest and final eight-asset contract retain their existing formats.

See [release operations](release-operations.md) for local tag transport, native qualification, publication and recovery. Matching published releases are verify-only. Partial drafts retain matching bytes and receive only missing assets; conflicts, expired evidence or changed baselines HOLD before mutation.

## Version surfaces

### Receiver/CLI

The Python package, receiver service, CLI, and MCP server share one semantic version from `pyproject.toml`. Receiver-only fixes may advance this version without changing the iOS app.

The signed macOS mailbox ACK helper is a Receiver/CLI release asset. Its public manifest binds the helper component version/build, signed zip digest, exact Receiver/CLI tag object/commit/tree, canonical helper source tree, Developer ID publisher and Team ID, non-device-limited provisioning profile, secure timestamp, hardened runtime, notarization, stapled ticket, and Gatekeeper assessment. It is required only for the explicit Mac-only mailbox Beta; Direct installations do not download, install, or validate it.

Starting with the release after `1.0.1`, receiver release tags use the component-scoped form:

```text
receiver-v1.0.2
```

Release notes use the same tag in their filename and install examples.

### iOS Companion

The user-visible app version is Xcode `MARKETING_VERSION`. App Store Connect and TestFlight additionally require a monotonically increasing `CURRENT_PROJECT_VERSION` build number. Display both when identifying an installed build:

```text
iOS Companion 1.1.1 (build 50)
```

An iOS source or distribution checkpoint may use a component-scoped tag such as:

```text
ios-v1.1.1-build.50
```

An iOS tag does not publish Receiver/CLI artifacts. TestFlight/App Store release gates remain authoritative for distributed app builds.

### Batch Protocol

Batch Protocol versions describe the wire contract, not either product artifact. A compatible Receiver/CLI or iOS Companion patch must not bump the protocol merely to align numbers. Breaking protocol changes require a new schema identifier/version and an explicit compatibility or migration policy.

## Compatibility policy

- Do not bump an unchanged component merely to make the numbers match.
- Future release notes must state the exact compatible iOS Companion version/build and Batch Protocol schema identifier/version.
- Historical release notes remain as published. When their prose predates explicit component labels, use the immutable tagged source and `release-metadata.json` to establish exact compatibility rather than rewriting history.
- `component-versions.json` must change in the same commit as any authoritative version source.
- Receiver-only releases still run the iOS source gates and record the compatible app build.
- For `receiver`, advance Receiver/CLI and preserve the latest published Receiver's Batch Protocol version and schema. Reuse the latest verified newer iOS checkpoint for that Receiver. If none exists, retain the previous published pair. The app marketing version, build and full `ios/` Git tree must match the selected source, including tests and project settings.
- For `ios`, compare the app with its own previous verified checkpoint. Increase the build and keep or advance the marketing version. Verify Receiver/CLI version, tag and Batch Protocol against the declared published Receiver.
- Coordinated transitions declare `release_scope` as `coordinated`, advance Receiver/CLI plus at least one other component, and must not regress any component.
- App-only releases verify compatibility with the published receiver before TestFlight or App Store promotion.
- Existing `v1.0.0` and `v1.0.1` tags remain immutable. They are historical receiver release tags and are not renamed.
- Future Receiver/CLI tags use `receiver-v<semver>`; future iOS source/distribution tags use `ios-v<marketing-version>-build.<build>`.

## Release presentation

Generate the Markdown version table with `uv run python scripts/release_tools.py version-summary --repo .` before signing. The command checks the source mapping without requiring an existing notes file. `validate` reports the machine-readable scope, tag, package version, app version/build and protocol schema/version. The versioned notes may use different wording or a table. Preserve the install pin `@receiver-v<version>`, the pair `<marketing-version> (<build>)` and the pair `<schema-id> (<protocol-version>)`. Remove stale values and contradictory scope declarations. The release title comes from `tag-info`.

During initial staging, publication and recovery, the hosted title and body must exactly match the source-bound notes at the signed tag. This keeps publication retries deterministic and prevents an unexplained identity mismatch from being accepted.

After publication, GitHub permits the title and release notes to be edited while keeping the tag and assets immutable. Maintainers may improve factual copy without rebuilding or replacing the verified packet. The explicit read-only `--published-artifacts-only` mode of `verify-published` and `verify-final-published` skips only hosted title/body equality; all other existing artifact, metadata, state and tag checks remain in force.

Default verification and publication recovery stay strict. The artifact-only mode does not review the prose or perform the caller's independent release-ID, source-eligibility and authenticated download checks. See [Editing published release copy](release-operations.md#editing-published-release-copy).
