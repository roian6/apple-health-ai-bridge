# Release operations

Use protected `main` for all releases. Each signed annotated component tag identifies an exact source commit and tree. See [versioning](versioning.md) for the independent component baselines.

## Prerequisites

Require linear history, squash-only PRs, resolved reviews, dismissal of stale approvals, and approval of the last push. Block bypasses, deletions and force pushes. Require the branch to be current and bind all three checks in [the source policy](../.github/release/release-policy.json) to GitHub Actions. GitHub must report `APPROVED` under the rule requiring approval from someone other than the last pusher.

Qualification checks each reviewer’s latest decision on the merged PR. An independent GitHub user or App bot qualifies when GitHub reports `authorCanPushToRepository: true` and the reviewer approved the exact PR head no later than merge. Qualification counts distinct account IDs and excludes the PR author. A single eligible bot can meet a one-approval rule. Skipped reviews, comments, dismissed approvals and checks do not count. Resolve outstanding change requests and all review threads before merging. A stale approval from a reviewer with push access blocks qualification even alongside a current approval. GitHub reports the last-push decision for the PR as a whole.

The `github-release` environment must retain required reviewers and allow only `receiver-v*` tags. Protect stable tag creation, updates and deletion, and enable immutable Releases. Source files do not provision these hosted settings. The policy resolver reads effective main rules and the current protected main policy on every qualification. GitHub hides ruleset bypass lists from read-only callers; an administrator must separately read back the no-bypass setting. Qualification independently checks exact PR approvals, resolved threads and successful source checks, and rejects a nonempty bypass list whenever the API exposes it.

## Freeze and build a candidate

The release maintainer opens a version preparation PR from this repository targeting `main`. GitHub must verify the resulting squash with the maintainer as author and GitHub as committer. Merge any short-lived `release/*` hotfix branch through the same review path. Use [iOS source checkpoints](#ios-source-checkpoints) for an app-only cut. The following candidate and publication steps apply to Receiver tags.

Before merging, run `uv run python scripts/release_tools.py version-summary --repo .` and check the component versions. For Receiver and coordinated cuts, include that table in the new versioned Receiver notes. Leave published Receiver notes unchanged for iOS-only releases. Explain channel availability separately. Review the rendered notes and validate the exact tag. A local version check alone cannot establish a published baseline.

For a Receiver-only release or coordinated protocol change that reuses an app, check these entries in the candidate source receipt.

- `baseline` pins the latest published stable Receiver by release ID, tag, signed tag object and commit. `baseline_commit` stays on that Receiver. It supplies the version and Batch Protocol baseline.
- `compatibility_baseline` pins the verified iOS tag, tag object and commit with a null release ID. A null field requires an unchanged app identity, iOS tree and Batch Protocol through the signed Receiver releases back to the coordinated release that established them.

Qualification checks the exact iOS tag push and successful Python and Swift jobs. In the split Python workflow, the worker must pass `Verify iOS checkpoint tag` and the required aggregate must pass `Verify required result` on the same run, attempt and commit. Older combined jobs carry the tag proof directly.

For a Receiver-only release, select the latest verified newer app checkpoint for the published Receiver or retain its existing app identity. Reverify a retained independent checkpoint against the same Batch Protocol. The checkpoint identifies the compatible app even when the Receiver commit includes unreleased iOS work. Check the Receiver against the existing Batch, pairing and delivery contracts. Keep the full source checks on the Receiver commit. Without an independent pin, the entire `ios/` tree must match the previous Receiver.

For a coordinated protocol change, select the compatible app against the published Receiver and its existing protocol before evaluating the new protocol. When reusing a build, compare the entire app tree with the signed iOS checkpoint, even if another Receiver has already reused it. Stop if a required checkpoint is missing, revoked or fails verification.

Failed iOS checkpoints cannot establish compatibility. Their build numbers remain reserved. For a new app in an iOS-only or coordinated release, exceed the highest reserved build across marketing versions and separately check App Store Connect before archiving.

Candidate download, staging and publication repeat qualification. Stop if the reference moves, the approved evidence changes or the checks no longer pass. Resolve the discrepancy and prepare a fresh candidate before retrying. When verifying an already published release, retain its recorded app identity even if a later app has shipped.

Merge the release PR, then wait for the required push checks on its exact merge SHA. Use an independent, clean checkout at that SHA. Follow-up source commits need their own review/check receipts; an already prepared component version need not change simply because its Git parent changed.

Signed iOS and Receiver releases require the `full` profile in both Python and iOS CI on the exact main push. A verified push limited to allowlisted documentation, templates or assets can pass the required checks in `maintenance` or `catalog` mode without running fuzzing or macOS jobs. Such a commit cannot qualify for release. Component tag pushes always run the full profile.

In the full profile, the **Swift tests and unsigned app builds** gate requires both simulator shards, the SwiftPM, helper, Darwin and SwiftLint job, and the unsigned Shipping and PublicDocumentsQA builds for both SDKs. All four jobs use fresh runners and must finish their required steps in the same attempt. Rerun the entire workflow after a failure. A partial rerun cannot qualify the source.

Each simulator shard boots its own disposable iPhone. The second shard runs the remaining suites after excluding the first shard and the three HTTP decoding cases in `ReceiverCapabilitiesTests`. SwiftPM verifies those cases. The runner checks each simulator suite count and the bundle total. Update the counts in [the check runner](../scripts/run-checks.sh) when the test inventory changes.

During Receiver candidate qualification, the native job can reuse the exact main push only after verifying the source commit and tree, workflow attempt, four worker jobs and aggregate gate. It records the tree and run attempt in the workflow summary. Missing or expired evidence runs the full native profile on macOS, including the unfiltered simulator target.

Create a genuine annotated SSH-signed tag locally using the registered maintainer identity. Do not push it yet:

```bash
source_commit="$(git rev-parse HEAD)"
tag="receiver-v$(uv version --short)"
git tag -s "$tag" -m "Apple Health AI Bridge Receiver/CLI ${tag#receiver-v}"
git verify-tag "$tag"
tag_object="$(git rev-parse "refs/tags/$tag^{tag}")"
test "$(git rev-parse "$tag^{commit}")" = "$source_commit"
signed_tag_object="$(git cat-file tag "$tag_object" | python3 -c 'import base64, sys; print(base64.b64encode(sys.stdin.buffer.read()).decode())')"
gh workflow run release.yml --ref main \
  -f source_commit="$source_commit" -f tag="$tag" \
  -f tag_object="$tag_object" -f signed_tag_object="$signed_tag_object"
```

The dispatch fails before checkout when the requested source differs from the execution snapshot. A rerun uses the original `github.sha` and workflow SHA; it must never substitute a newer branch checkout. Each attempt produces a separately named `candidate-<run-id>-<attempt>` artifact. Do not mix files from different attempts.

The raw signed tag object is public, non-executable data. It contains no signing key. Import is limited to an owned independent checkout; the importer checks the exact object hash, tagger, tag name, target commit, tree and registered SSH signer. A conflicting existing local tag is a HOLD, never a replacement.

Record the successful run ID, attempt and artifact database ID from Actions. Set `release_workspace` to an operator-owned directory outside the source checkout. Download the exact artifact into a new child directory, keeping the source checkout clean:

```bash
candidate_dist="$release_workspace/candidate-dist"
candidate_record="$release_workspace/candidate.json"
uv run python scripts/release_candidate.py --phase download --local --repo . \
  --tag "$tag" --tag-object "$tag_object" \
  --run-id "$candidate_run_id" --attempt "$candidate_attempt" \
  --artifact-id "$candidate_artifact_id" --dist-dir "$candidate_dist" \
  --output "$candidate_record"
```

`--local` verifies the registered signer again and keeps remote tag verification pending. The artifact API digest, source/run/attempt identity, expiry, per-file digests and native core attestation must all pass. The source eligibility receipt is revalidated against current trusted-main policy. Branch advancement alone is allowed; explicit revocation, changed baseline, missing approval or nonpassing checks is not.

## Native qualification before public tag creation

On the owner Mac, retain the normal login HOME and Keychain. From the same clean source with the same local signed tag, use the existing native staging contract:

```bash
scripts/stage-mailbox-helper-release.sh \
  --tag "$tag" \
  --xcconfig "$PRIVATE_HELPER_SIGNING_XCCONFIG" \
  --notary-keychain-profile "$PRIVATE_NOTARY_KEYCHAIN_PROFILE" \
  --output-dir "$PRIVATE_HELPER_RELEASE_DIR"
```

The existing script verifies signing, provisioning, hardened runtime, secure timestamp, notarization, stapling and Gatekeeper, and emits the genuine helper archive and manifest. Keep signing material outside Git. Qualify the same wheel with the installed package smoke and the native installer in an isolated QA namespace. Synthetic source tests are not native signing or installation evidence.

Keep the printed archive and manifest SHA-256 values. Copy only those two public helper files into `$candidate_dist`. Preserve `$candidate_record` outside that directory. Once all candidate and native gates pass, publish exactly the verified tag object:

```bash
git push origin "refs/tags/$tag:refs/tags/$tag"
test "$(gh api "repos/roian6/apple-health-ai-bridge/git/ref/tags/$tag" --jq .object.sha)" = "$tag_object"
```

An absent remote ref may be created; an existing identical ref is reused. A different ref is a HOLD. Never force-push, delete or recreate a stable tag. If qualification required a source change, preserve the failed attempt and create a new candidate identity instead.

## Stage and publish

On the qualified Mac, with no publication workflow active for this repository, stage the packet through the reconciler. This command performs real Release writes only after fresh candidate, remote signed-tag, native proof and helper verification:

```bash
uv run python scripts/release_recovery.py --phase stage --repo . \
  --dist-dir "$candidate_dist" --candidate-record "$candidate_record" \
  --candidate-artifact "$candidate_artifact_id" \
  --helper-sha256 "$helper_sha256" \
  --helper-manifest-sha256 "$helper_manifest_sha256" \
  > "$release_workspace/stage.json"
release_id="$(jq -er '.release_id' "$release_workspace/stage.json")"
gh workflow run publish-release.yml --ref "$tag" \
  -f draft_release_id="$release_id" \
  -f tag="$tag" -f candidate_run_id="$candidate_run_id" \
  -f candidate_attempt="$candidate_attempt" \
  -f candidate_artifact_id="$candidate_artifact_id" \
  -f helper_sha256="$helper_sha256" \
  -f helper_manifest_sha256="$helper_manifest_sha256"
```

The tag selects the executing workflow, not merely an input value. The workflow checks the same source SHA, uses `github-release`, verifies the staged helper on a clean macOS runner, then reconciles checksums and final proof under the repository publication mutex. Candidate core provenance describes `release.yml@refs/heads/main`; final provenance describes `publish-release.yml@refs/tags/<tag>`. Both retain exact source/signer digests and exact subject sets. Metadata v5 requires main for the build proof. Historical v4 packets retain their original release-branch proof and v3 packets retain tag-based proof.

After publication, download and verify public bytes and run isolated installed-package/native installation checks. Confirm that [the latest release](https://github.com/roian6/apple-health-ai-bridge/releases/latest) points to that verified Receiver packet. Keep exact pins in signed release notes and versioned guides. General setup links stay stable across releases. An iOS source checkpoint never publishes Receiver artifacts or proves App Store/TestFlight distribution.

## Update the Homebrew tap

After the verified Receiver wheel reaches PyPI, use the same wheel from the verified GitHub Release packet. Set `packet` to its directory and `tag` to the signed Receiver tag. Run from this repository with a fresh local tap checkout.

```bash
version="${tag#receiver-v}"
tap="$release_workspace/homebrew-tap"
gh repo clone roian6/homebrew-tap "$tap"
git archive "$tag" pyproject.toml uv.lock | tar -x -C "$release_workspace"
curl -fsS "https://pypi.org/pypi/apple-health-ai-bridge/$version/json" \
  -o "$release_workspace/pypi.json"
uv run --locked python scripts/render_homebrew_formula.py --repo "$release_workspace" \
  --wheel "$packet/apple_health_ai_bridge-$version-py3-none-any.whl" \
  --pypi-json "$release_workspace/pypi.json" --output "$tap/Formula/health-bridge.rb"
git -C "$tap" diff -- Formula/health-bridge.rb
```

The renderer works offline. It checks the wheel against PyPI and its bundled `_clack` manifest, then selects locked CPython 3.13 wheels for Apple silicon and Linux ARM64 and x86-64. If a wheel is missing or ambiguous, review the lock and supported targets before updating the tap. Keep Node for guided screens.

Update the tap README links for the release guide, PyPI and lockfile. In a clean Homebrew environment with the edited checkout installed as `roian6/tap`, run `brew install roian6/tap/health-bridge` and `brew test roian6/tap/health-bridge` before submitting the tap changes for review.

## Resume from observed state

Reissue the same staging or publication operation with the original immutable IDs and hashes after inspecting the reported failure. After staging has returned an ID, pass `--release-id "$release_id"` on staging retries as well. A missing or different pinned Release is a HOLD, never a reason to recreate it. Reconciliation reads GitHub state and downloads asset bytes; a local completion flag is never authority.

| Observed state | Action |
| --- | --- |
| Draft creation succeeded but its response was lost | Find the unique matching release and continue |
| Some core/helper/checksum assets are present | Reuse matching bytes and upload only missing assets |
| Final proof is already present | Verify native identity and subjects, then reuse its original bytes |
| Publication succeeded but readback failed | Verify the published release; perform no writes |
| Unknown file, duplicate release, wrong bytes/source or invalid proof | HOLD before mutation |
| Candidate artifact expired or another stable version was published first | HOLD; qualify a new attempt or candidate as appropriate |

Do not clobber assets, delete/recreate drafts, sign a replacement for an existing valid proof or retry a whole run as a substitute for reconciliation. Preserve the exact failure and remote identities for diagnosis. The retired unpublished `receiver-v1.1.4` tag remains untouched; its policy record accounts for the patch gap without pretending it was published.

## Editing published release copy

GitHub allows an immutable release's title and notes to be edited while protecting its tag and assets. Use that distinction for readability, upgrade guidance and factual corrections, not to rebuild an already-verified packet.

1. Review proposed copy against released component metadata, actual Apple/TestFlight availability and upgrade constraints. Preserve the original source-bound notes at the signed tag as the publication record.
2. Independently identify the intended existing release ID and exact source/tag. Download the release assets and verify their identity, signatures, checksums and provenance using the established procedures. Those identity and download checks remain the caller's responsibility.
3. Run the applicable `verify-published` or `verify-final-published` command with its normal arguments plus `--published-artifacts-only`. It still loads and validates required frozen-source inputs and enforces its existing state, tag and artifact/metadata gates. It skips only hosted title/body equality; it does not approve the prose or authenticate an unchecked release ID.
4. Edit only the hosted title/notes. Read back the rendered copy and repeat the artifact audit against the same release and asset identities. Retain the command, source, snapshot and result with the editorial change record.

The flag is opt-in and is not accepted by staging, draft verification or publication commands. Without it, published verification still checks exact source-bound title/body text. Do not pass this mode into publication recovery, relax `release_reconciliation.py`, or retry a publisher to accept edited prose. An editorial update must not move a tag, replace an asset, refresh a signature, change a compatibility manifest or recreate a release.

## iOS source checkpoints

Set `release_workspace` to a private directory outside the checkout. An iOS checkpoint uses an exact reviewed main commit and a local signed `ios-v<version>-build.<build>` tag. Before pushing that tag, qualify its source and component transition:

```bash
ios_tag="$(jq -r '.ios_companion | "ios-v\(.marketing_version)-build.\(.build)"' component-versions.json)"
git tag -s "$ios_tag" -m "iOS Companion $ios_tag"
git verify-tag "$ios_tag"
uv run python scripts/release_source_policy.py --local-tag --repo . \
  --tag "$ios_tag" --commit "$(git rev-parse HEAD)" \
  --tag-object "$(git rev-parse "refs/tags/$ios_tag^{tag}")" \
  > "$release_workspace/ios-source.json"
uv run python scripts/release_tools.py validate --repo . --tag "$ios_tag" \
  --source-receipt "$release_workspace/ios-source.json"
```

The source receipt marks remote tag verification as pending. Both commands must succeed before the public ref is created. The iOS version/build baseline is the previous signed checkpoint whose exact-tag Python and Swift checks passed. Receiver compatibility is checked against the independently published Receiver tag declared by the candidate, so an unrelated Receiver release does not force an app version change. Push only the verified tag with `git push origin "refs/tags/$ios_tag"`. After the tag is pushed, the read-only Python and iOS workflows verify its public identity and rerun source gates. These operations create no Receiver Release and perform no App Store, TestFlight or device automation.
