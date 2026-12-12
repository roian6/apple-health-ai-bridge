# Release notes template

## How to use this template

Lead with the user-visible benefit, then explain compatibility and upgrading. Keep detailed asset and provenance information in a collapsible section. Use one logical line per prose paragraph so GitHub can wrap it naturally.

Commit the finished body as `.github/release/notes-<tag>.md` before signing. Initial staging, publication and recovery require the exact source-bound title and body. After publication, hosted title/notes may be edited while the immutable tag and assets stay unchanged; use the explicit read-only `--published-artifacts-only` audit in `docs/release-operations.md` and review the copy separately.

Use the component/version title from `release_tools.py tag-info`. Generate the compatibility table from the candidate checkout before signing.

```bash
uv run python scripts/release_tools.py version-summary --repo .
```

The command checks the component index against the package, Xcode and Batch fixture. Copy its output into the body below. Keep the values together when adapting the layout. Explain the effect of the release in your own words.

## Release body

[Explain the most useful improvement in one or two sentences.]

## Highlights

- [Describe an observable improvement and link its issue or PR when useful.]
- [Say which setup is affected when a change is conditional.]
- [Leave internal refactors out unless they explain behavior or upgrade risk.]

## Compatibility

[Insert the generated scope and version table here.]

[Give the final compatible version and build. State the matching iPhone build's actual distribution status separately, including whether it is available in the App Store, available to external TestFlight testers, or waiting for review. Remove draft wording and proposed compatibility values before signing.]

## Install or upgrade

[Link the applicable setup guide and include the exact installation reference `@receiver-v<receiver_version>` in the notes body, replacing `<receiver_version>` with the released version. For existing users, explain stopping the Receiver, backing up, installing the verified package, initializing the same database if required, and restarting the existing service. State whether pairing and credentials are preserved.]

[Explain signed-helper replacement separately from service reconfiguration. Include migration, downgrade and pending-queue restrictions that affect the user's decision.]

## Limits and privacy

[Keep this short and actionable. Distinguish limits of the released setup from a feature or channel still pending. Describe only actual privacy implications; do not invent new collection, retention or permission claims.]

<details>
<summary>Release assets and provenance</summary>

The intermediate core packet contains four files and is not ready to publish:

- `apple_health_ai_bridge-<receiver_version>-py3-none-any.whl`
- `apple_health_ai_bridge-<receiver_version>.tar.gz`
- `release-metadata.json`
- `receiver-build-provenance.intoto.jsonl`

For both Receiver-only and coordinated releases, publish the complete helper-bound final packet. List all eight published assets: the four core files above and these four:

- `HealthBridgeMailboxAckPublisher-<receiver_version>.zip`
- `HealthBridgeMailboxAckPublisher-<receiver_version>.manifest.json`
- `SHA256SUMS`
- `receiver-final-provenance.intoto.jsonl`

[Provide the actual signature, checksum and provenance instructions. Do not imply a checksum alone proves the source or publisher. `release-metadata.json` and the versioned helper manifest remain the downloadable compatibility records. `SHA256SUMS` covers the two Python packages, release metadata, original build proof, helper archive and helper manifest; the final provenance covers the helper archive, helper manifest and checksums.]

</details>

Before publishing, confirm the rendered body, exact component declarations, actual channel availability, source-bound metadata and required maintainer review. Preserve the published tag, assets and original source notes when improving later editorial copy.
