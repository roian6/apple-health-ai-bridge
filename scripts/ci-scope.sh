#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf '%s\n' \
    'Usage: ci-scope.sh classify EVENT BASE_SHA HEAD_SHA' \
    '       ci-scope.sh local BASE_REF' \
    '       ci-scope.sh route' \
    '       ci-scope.sh check python|native|fuzz SCOPE_RESULT MODE WORKER_RESULT' >&2
  exit 2
}

classify_changes() {
  count=0
  python_changed=0
  native_changed=0
  helper_changed=0
  qa_changed=0
  catalog_changed=0
  other_docs=0
  while IFS= read -r -d '' entry; do
    if ! IFS= read -r -d '' path; then
      printf 'Incomplete Git change record\n' >&2
      exit 1
    fi
    if [[ ! "$entry" =~ ^:100644\ 100644\ [0-9a-f]{40}\ [0-9a-f]{40}\ M$ ]]; then
      case "$path:$entry" in
        assets/clients/*.svg::000000\ 100644\ *\ A|assets/clients/*.png::000000\ 100644\ *\ A|\
        tests/guardrails/test_client_catalog.py::000000\ 100644\ *\ A|\
        scripts/public-release-audit.py::100755\ 100755\ *\ M) ;;
        *) printf 'full\n'; return ;;
      esac
    fi
    case "$path" in
      README.md) ;;
      docs/clients.md|assets/clients/provenance.json|assets/clients/*.svg|assets/clients/*.png|\
      assets/clients/README.md|scripts/public-release-audit.py|\
      tests/guardrails/test_public_release_audit.py|tests/guardrails/test_client_catalog.py)
        catalog_changed=1 ;;
      .github/CONTRIBUTING.md|.github/SECURITY.md|.github/SUPPORT.md|\
      .github/pull_request_template.md|.github/ISSUE_TEMPLATE/bug_report.yml|\
      .github/ISSUE_TEMPLATE/feature_request.yml|.github/ISSUE_TEMPLATE/setup_feedback.yml|\
      .github/ISSUE_TEMPLATE/config.yml|assets/brand/*.svg|assets/brand/*.png|\
      assets/brand/*.html|assets/brand/README.md|\
      assets/clients/*.md|assets/clients/LICENSE*|\
      docs/brand.md|docs/setup.md|docs/pairing.md|docs/self-build.md|\
      docs/agent-assisted-setup.md|docs/architecture.md|docs/supported-health-data.md|\
      docs/roadmap.md|docs/contribution-ideas.md|docs/maintainer-guide.md|\
      docs/examples/*.md|docs/clients/*.md|docs/reference/cli.md|docs/reference/mcp.md|\
      tests/guardrails/test_public_language.py|tests/guardrails/test_governance_surfaces.py|\
      tests/guardrails/test_issue_forms.py|tests/guardrails/test_brand_assets.py|\
      tests/guardrails/test_repository_automation.py)
        other_docs=1 ;;
      ios/*.xcodeproj/*|ios/*.entitlements|ios/*Info.plist|ios/*PrivacyInfo.xcprivacy)
        printf 'full\n'
        return
        ;;
      macos/HealthBridgeMailboxAckPublisher/main.swift|macos/HealthBridgeMailboxAckPublisher/Tests/*.swift) helper_changed=1 ;;
      ios/HealthBridgeCompanion/MailboxQA/*.swift|ios/HealthBridgeCompanion/PublicDocumentsQA/*.swift) qa_changed=1 ;;
      src/health_bridge/mcp/types.py|\
      ios/*HealthTypeRegistry.swift|ios/*NutritionCompatibility.swift|\
      ios/*Delivery*|ios/*Transport*|ios/*Pairing*|ios/*Mailbox*|ios/*Outbox*|\
      ios/*Identity*|ios/*Locator*|ios/*Capabilities*|ios/*Envelope*|ios/*Batch*|\
      ios/*Package.swift|ios/*Package.resolved|\
      tests/guardrails/test_ios_checkpoint_workflows.py|\
      tests/guardrails/test_ios_release_scope_validation.py)
        printf 'full\n'
        return
        ;;
      src/health_bridge/queries/*|src/health_bridge/mcp/*|\
      src/health_bridge/cli_query.py|src/health_bridge/cli_mcp.py|\
      src/health_bridge/ingest.py|src/health_bridge/timeseries_catalog.py|\
      src/health_bridge/timeseries_alias_compat.py|\
      tests/queries/*|tests/mcp/*|tests/ingest/*|\
      tests/cli/test_query_cli.py|tests/cli/test_committed_query_cli.py|\
      tests/test_timeseries_catalog.py|tests/test_timeseries_alias_compat.py)
        python_changed=1
        ;;
      ios/HealthBridgeCompanion/App/*.swift|ios/HealthBridgeCompanion/Sources/*.swift|\
      ios/HealthBridgeCompanion/Tests/*.swift|scripts/generate_brand_assets.py|\
      tests/guardrails/test_ios_*.py|\
      tests/guardrails/test_swift_analysis.py)
        native_changed=1
        ;;
      *)
        printf 'full\n'
        return
        ;;
    esac
    count=$((count + 1))
  done < "$changes"
  if [[ -n "$entry" ]]; then
    printf 'Incomplete Git change record\n' >&2
    exit 1
  fi
  local components=$((python_changed + native_changed + helper_changed + qa_changed))
  if (( count == 0 || ((helper_changed || qa_changed) && components > 1) )); then
    printf 'full\n'
  elif (( helper_changed )); then printf 'helper\n'
  elif (( qa_changed )); then printf 'qa\n'
  elif (( python_changed && native_changed )); then printf 'combined\n'
  elif [[ "$python_changed" -eq 1 ]]; then
    printf 'python\n'
  elif [[ "$native_changed" -eq 1 ]]; then
    printf 'native\n'
  elif (( catalog_changed && ! other_docs )); then printf 'catalog\n'
  else
    printf 'maintenance\n'
  fi
}

case "${1:-}" in
  route)
    [[ "$#" -eq 1 ]] || usage
    mode=full
    policy=release
    actual="$(git rev-parse HEAD)"
    [[ "$GITHUB_SHA" =~ ^[0-9a-f]{40}$ ]]
    [[ "$actual" == "$(git rev-parse "${GITHUB_SHA}^{commit}")" ]]
    case "$GITHUB_EVENT_NAME" in
      pull_request)
        number="$(jq -er '.number | numbers' "$GITHUB_EVENT_PATH")"
        [[ "$number" =~ ^[1-9][0-9]*$ && "$GITHUB_REF" == "refs/pull/$number/merge" ]]
        base="$(jq -er '.pull_request.base.sha' "$GITHUB_EVENT_PATH")"
        head="$(jq -er '.pull_request.head.sha' "$GITHUB_EVENT_PATH")"
        branch="$(jq -er '.pull_request.base.ref | strings | select(length > 0)' "$GITHUB_EVENT_PATH")"
        draft="$(jq -er '.pull_request.draft | booleans | tostring' "$GITHUB_EVENT_PATH")"
        action="$(jq -er '.action' "$GITHUB_EVENT_PATH")"
        case "$action:$draft" in
          ready_for_review:false|converted_to_draft:true|opened:*|reopened:*|edited:*|synchronize:*) ;;
          *) usage ;;
        esac
        [[ "$base" =~ ^[0-9a-f]{40}$ && "$head" =~ ^[0-9a-f]{40}$ ]]
        [[ "$(git show -s --format=%P HEAD)" == "$base $head" && "$actual" == "$GITHUB_SHA" ]]
        policy=unavailable
        if [[ "$draft" == true ]]; then
          draft_scope="$(bash "$0" classify pull_request "$base" "$actual")"
          printf 'draft_scope=%s\n' "$draft_scope" >> "$GITHUB_OUTPUT"
          mode=draft
        elif [[ "$branch" == main ]]; then
          if git merge-base --is-ancestor "$base" "$head"; then
            mode="$(bash "$0" classify pull_request "$base" "$actual")"
          fi
          policy="$(python3 -m scripts.ci.proof policy)" || policy=unavailable
        fi
        ;;
      push)
        if [[ "$GITHUB_REF" == refs/heads/main ]]; then
          before="$(jq -er '.before' "$GITHUB_EVENT_PATH")"
          after="$(jq -er '.after' "$GITHUB_EVENT_PATH")"
          [[ "$after" == "$actual" && "$before" =~ ^[0-9a-f]{40}$ ]]
          if [[ "$(git show -s --format=%P HEAD)" == "$before" ]] &&
            git diff --quiet "$before" "$actual" -- .github/workflows .github/release .github/linters \
              .github/CODEOWNERS .github/dependabot.yml .coderabbit.yaml .python-version pyproject.toml uv.lock \
              ':(glob)**/Package.swift' ':(glob)**/Package.resolved' ':(glob)**/conftest.py' \
              'scripts/ci*' scripts/run-checks.sh scripts/swift-analysis.sh scripts/package-smoke.py scripts/fuzz; then
            selected="$(bash "$0" classify pull_request "$before" "$actual")"
            tree="$(git rev-parse HEAD^{tree})"
            if proof="$(python3 -m scripts.ci.proof main "$actual" "$tree" "$before" "$selected")"; then
              mode=reused
              printf 'Qualified merge tree %s from %s\n' "$tree" "$proof" >> "$GITHUB_STEP_SUMMARY"
            fi
          fi
        fi
        ;;
      schedule|workflow_dispatch) ;;
      *) usage ;;
    esac
    printf 'mode=%s\npolicy=%s\n' "$mode" "$policy" >> "$GITHUB_OUTPUT"
    ;;
  classify)
    [[ "$#" -eq 4 ]] || usage
    if [[ "$2" != pull_request ]]; then
      printf 'full\n'
      exit 0
    fi
    [[ "$3" =~ ^[0-9a-f]{40}$ && "$4" =~ ^[0-9a-f]{40}$ ]] || usage
    changes="$(mktemp "${TMPDIR:-/tmp}/health-bridge-ci-scope.XXXXXX")"
    trap 'rm -f "$changes"' EXIT
    git diff --raw -z --no-abbrev --no-renames --no-ext-diff --no-textconv \
      "$3...$4" -- > "$changes"
    classify_changes
    ;;
  local)
    [[ "$#" -eq 2 ]] || usage
    base="$(git rev-parse --verify --end-of-options "$2^{commit}")"
    base="$(git merge-base "$base" HEAD)"
    changes="$(mktemp "${TMPDIR:-/tmp}/health-bridge-ci-scope.XXXXXX")"
    trap 'rm -f "$changes" "$changes.untracked"' EXIT
    git ls-files --others --exclude-standard -z > "$changes.untracked"
    if [[ -s "$changes.untracked" ]]; then
      printf 'full\n'
      exit 0
    fi
    git diff --raw -z --no-abbrev --no-renames --no-ext-diff --no-textconv \
      "$base" -- > "$changes"
    classify_changes
    ;;
  check)
    [[ "$#" -eq 5 ]] || usage
    if [[ "$4" == draft ]]; then
      printf 'Draft PR: mark ready for review to run required qualification.\n' >&2
      exit 1
    fi
    case "$2:$4" in
      python:catalog|python:full|python:maintenance|python:python|python:native|python:combined|python:helper|python:qa|python:reused|\
      native:full|native:native|native:combined|native:helper|native:qa) expected=success ;;
      fuzz:full|fuzz:combined|fuzz:python) expected=success ;;
      native:catalog|fuzz:catalog|fuzz:maintenance|fuzz:native|fuzz:helper|fuzz:qa|fuzz:reused|native:maintenance|native:python|native:reused) expected=skipped ;;
      *) usage ;;
    esac
    printf '%s gate: classification=%s mode=%s worker=%s\n' "$2" "$3" "$4" "$5"
    [[ "$3" == success && "$5" == "$expected" ]]
    ;;
  *) usage ;;
esac
