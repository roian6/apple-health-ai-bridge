#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf '%s\n' \
    'Usage: ci-scope.sh classify EVENT BASE_SHA HEAD_SHA' \
    '       ci-scope.sh local BASE_REF' \
    '       ci-scope.sh route [native]' \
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
    # Some PR maintenance and catalog changes are themselves executable tests
    # or audit code. On main, require a non-code file AND the path rules below.
    if [[ "${1:-}" == push ]]; then
      case "$path" in
        *.md|.coderabbit.yaml|.github/ISSUE_TEMPLATE/*.yml|assets/brand/*.html|\
        assets/clients/provenance.json|assets/clients/LICENSE|assets/clients/LICENSE.txt|\
        *.svg|*.png) ;;
        *) printf 'full\n'; return ;;
      esac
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
      README.md|.coderabbit.yaml) ;;
      docs/clients.md|assets/clients/provenance.json|assets/clients/*.svg|assets/clients/*.png|\
      assets/clients/README.md|scripts/public-release-audit.py|\
      tests/guardrails/test_public_release_audit.py|tests/guardrails/test_client_catalog.py)
        catalog_changed=1 ;;
      AGENTS.md|.github/CONTRIBUTING.md|.github/SECURITY.md|.github/SUPPORT.md|\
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

main_push_scope() {
  local before actual
  [[ "${GITHUB_SHA:-}" =~ ^[0-9a-f]{40}$ ]] || return 1
  actual="$(git rev-parse HEAD)" || return 1
  [[ "$actual" == "$GITHUB_SHA" ]] || return 1
  before="$(jq -ers '
    select(length == 1) | .[0] |
    select(.ref == env.GITHUB_REF and .after == env.GITHUB_SHA and
           .forced == false and .created == false and .deleted == false) |
    .before | strings | select(length == 40 and test("^[0-9a-f]{40}$"))
  ' "${GITHUB_EVENT_PATH:-}")" || return 1
  [[ "$before" != 0000000000000000000000000000000000000000 && "$before" != "$actual" ]] || return 1
  [[ "$(git cat-file -t "$before")" == commit ]] || return 1
  git merge-base --is-ancestor "$before" "$actual" || return 1
  changes="$(mktemp "${TMPDIR:-/tmp}/health-bridge-ci-scope.XXXXXX")" || return 1
  trap 'rm -f "$changes"' EXIT
  git diff --raw -z --no-abbrev --no-renames --no-ext-diff --no-textconv \
    "$before..$actual" -- > "$changes" || return 1
  classify_changes push
}

# Python's full profile includes release and packaging guardrails. Keep it
# independent of the decision to allocate a Mac, including adds and deletes.
native_required() {
  local path seen=0
  while IFS= read -r -d '' path; do
    seen=1
    case "$path" in
      # Darwin pytest in ios.yml and Swift replay in run-checks.sh use these inputs.
      src/health_bridge/storage/_database_lock_files.py|src/health_bridge/storage/_database_locks.py|\
      src/health_bridge/storage/_database_descriptors.py|tests/storage/test_sqlite_schema.py|\
      tests/mailbox/test_importer_darwin.py|tests/mailbox/importer_support.py|\
      tests/receiver/delivery_acceptance_support.py|tests/receiver/test_receiver_source_binding.py|\
      tests/__init__.py|tests/conftest.py|tests/mailbox/__init__.py|tests/mailbox/conftest.py|\
      tests/receiver/__init__.py|tests/receiver/conftest.py|tests/storage/__init__.py|tests/storage/conftest.py)
        return 0 ;;
      # These source inspections run in Linux pytest. Keep unreviewed iOS tests native.
      tests/guardrails/test_ios_app_privacy.py|\
      tests/guardrails/test_ios_background_sync_diagnostics.py|\
      tests/guardrails/test_ios_causal_diagnostics.py|\
      tests/guardrails/test_ios_connection_terminal_barrier.py|\
      tests/guardrails/test_ios_mailbox_ack_diagnostics.py|\
      tests/guardrails/test_ios_mailbox_ack_scanner.py|\
      tests/guardrails/test_ios_mailbox_diagnostic_visibility.py|\
      tests/guardrails/test_ios_mailbox_layout.py|\
      tests/guardrails/test_ios_mailbox_manual_completion.py|\
      tests/guardrails/test_ios_mailbox_public_documents_qa.py|\
      tests/guardrails/test_ios_mailbox_publication_effects.py|\
      tests/guardrails/test_ios_mailbox_publication_interpolation.py|\
      tests/guardrails/test_ios_mailbox_publication_order.py|\
      tests/guardrails/test_ios_mailbox_qa_isolation.py|\
      tests/guardrails/test_ios_mailbox_qa_pairing.py|\
      tests/guardrails/test_ios_mailbox_qa_publication.py|\
      tests/guardrails/test_ios_outbox_coordination.py|\
      tests/guardrails/test_ios_outbox_delivery_coordinator.py|\
      tests/guardrails/test_ios_receiver_catalog_parity.py|\
      tests/guardrails/test_ios_sleep_durability.py|\
      tests/guardrails/test_ios_transport_selection.py|\
      tests/guardrails/test_ios_unified_sync_coverage.py)
        continue ;;
      *.swift|*.xcodeproj/*|*.xcworkspace/*|ios/*|macos/*|\
      docs/reference/batch*|docs/reference/delivery*|docs/receiver-capabilities.md|\
      src/health_bridge/contract/*|src/health_bridge/mcp/types.py|\
      src/health_bridge/mailbox/*|src/health_bridge/receiver/*capabilit*|\
      src/health_bridge/receiver/*delivery*|src/health_bridge/receiver/*pairing*|\
      src/health_bridge/receiver/*acceptance*|src/health_bridge/receiver/transports.py|\
      src/health_bridge/mailbox_qa/*contract*|tests/scripts/*delivery*|tests/contract/*|\
      tests/guardrails/test_ios_*|tests/guardrails/test_swift_*|\
      tests/guardrails/test_check_runner.py|tests/guardrails/test_ci_*|\
      scripts/ci/*|scripts/*delivery*|scripts/*ios*|scripts/*swift*|scripts/generate_brand_assets.py)
        return 0 ;;
      *.md|.coderabbit.yaml|assets/clients/*.svg|assets/clients/*.png|assets/clients/provenance.json|\
      assets/brand/*.svg|assets/brand/*.png|.github/ISSUE_TEMPLATE/*.yml|src/*.py|tests/*.py|scripts/*.py|\
      pyproject.toml|uv.lock|.python-version)
        continue ;;
      *) return 0 ;;
    esac
  done < "$1"
  (( seen == 0 ))
}

case "${1:-}" in
  route)
    [[ "$#" -eq 1 || ( "$#" -eq 2 && "$2" == native ) ]] || usage
    mode=full
    policy=release
    # An unverifiable main range always schedules full work. Workers and gates
    # still independently verify the checkout before recording a passing result.
    if [[ "$GITHUB_EVENT_NAME" == push && "${GITHUB_REF:-}" == refs/heads/main ]]; then
      if selected="$(main_push_scope)"; then
        case "$selected" in maintenance|catalog) mode="$selected" ;; esac
      fi
    else
      actual="$(git rev-parse HEAD)"
      [[ "$GITHUB_SHA" =~ ^[0-9a-f]{40}$ ]]
      [[ "$actual" == "$(git rev-parse "${GITHUB_SHA}^{commit}")" ]]
    fi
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
        parents="$(git show -s --format=%P HEAD)"
        first_parent="${parents%% *}"
        if [[ "$actual" != "$GITHUB_SHA" || "$parents" != "$first_parent $head" ]]; then
          printf 'Expected the exact two-parent PR merge with the event head as second parent.\n' >&2
          exit 1
        fi
        policy=unavailable
        if [[ "$first_parent" != "$base" ]]; then
          if ! git merge-base --is-ancestor "$base" "$first_parent"; then
            printf 'PR merge first parent does not descend from the event base.\n' >&2
            exit 1
          fi
          # A regenerated merge can include newer base changes. Never skip by path here.
          printf 'PR merge base advanced after the event. Selecting full checks.\n' >&2
          if [[ "$draft" == true && "${2:-}" != native ]]; then
            printf 'draft_scope=full\n' >> "$GITHUB_OUTPUT"
            mode=draft
          fi
        elif [[ "$draft" == true && "${2:-}" != native ]]; then
          draft_scope="$(bash "$0" classify pull_request "$base" "$actual")"
          printf 'draft_scope=%s\n' "$draft_scope" >> "$GITHUB_OUTPUT"
          mode=draft
        elif [[ "$branch" == main ]]; then
          if git merge-base --is-ancestor "$base" "$head"; then
            mode="$(bash "$0" classify pull_request "$base" "$actual")"
          fi
          if [[ "${2:-}" == native ]]; then
            paths="$(mktemp)"
            trap 'rm -f "$paths"' EXIT
            git diff --name-only --no-renames --no-ext-diff -z "$base" "$actual" -- > "$paths"
            if ! native_required "$paths"; then
              mode=maintenance
            elif [[ "$mode" == python || "$mode" == maintenance || "$mode" == catalog ]]; then
              mode=full
            fi
          fi
          policy="$(python3 -m scripts.ci.proof policy)" || policy=unavailable
        fi
        ;;
      push|schedule|workflow_dispatch) ;;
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
      python:catalog|python:full|python:maintenance|python:python|python:native|python:combined|python:helper|python:qa|\
      native:full|native:native|native:combined|native:helper|native:qa) expected=success ;;
      fuzz:full|fuzz:combined|fuzz:python) expected=success ;;
      native:catalog|fuzz:catalog|fuzz:maintenance|fuzz:native|fuzz:helper|fuzz:qa|native:maintenance|native:python) expected=skipped ;;
      *) usage ;;
    esac
    printf '%s gate: classification=%s mode=%s worker=%s\n' "$2" "$3" "$4" "$5"
    [[ "$3" == success && "$5" == "$expected" ]]
    ;;
  *) usage ;;
esac
