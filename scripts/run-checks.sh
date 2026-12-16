#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$root"

usage() {
  printf '%s\n' \
    'Usage: run-checks.sh local [BASE_REF]' \
    '       run-checks.sh full' \
    '       run-checks.sh python|native|native-builds|tests maintenance|catalog|python|native|combined|helper|qa|draft|full' >&2
  exit 2
}

case "${1:-}" in
  local)
    [[ "$#" -le 2 ]] || usage
    mode="$(bash scripts/ci-scope.sh local "${2:-origin/main}")"
    ;;
  full)
    [[ "$#" -eq 1 ]] || usage
    mode=full
    ;;
  python|native|native-builds|tests)
    [[ "$#" -eq 2 ]] || usage
    mode="$2"
    ;;
  *) usage ;;
esac
case "$mode" in maintenance|catalog|python|native|combined|helper|qa|draft|full) ;; *) usage ;; esac

output="${CHECKS_OUTPUT_DIR:-$root/.tmp/checks}"
mkdir -p "$output"
output="$(cd "$output" && pwd)"
export COVERAGE_FILE="${COVERAGE_FILE:-$output/.coverage}"
printf 'Selected check profile: %s\n' "$mode"

run_tests() {
  test_args=(tests)
  case "$mode" in
    draft)
      test_args=(tests/guardrails/test_ios_*.py tests/guardrails/test_public_release_audit.py
        tests/guardrails/test_client_catalog.py tests/cli/test_cli_commands.py)
      case "${DRAFT_SCOPE:-full}" in
        python|combined|full)
          test_args+=(tests/queries/test_date_boundaries.py tests/mcp/test_reference_examples.py) ;;
        maintenance|catalog) test_args+=(tests/guardrails/test_brand_assets.py tests/guardrails/test_public_language.py) ;;
        helper|qa|native) test_args+=(tests/scripts/test_production_identity_seal.py) ;;
        *) usage ;;
      esac
      ;;
    catalog)
      test_args=(tests/guardrails/test_{brand_assets,client_catalog,ios_app_privacy,ios_unified_sync_coverage}.py
        tests/guardrails/test_{public_language,public_release_audit,public_release_artifacts}.py
        tests/mcp/test_reference_examples.py)
      ;;
    python|combined|maintenance|native|helper|qa)
      test_args=()
      git ls-files -z -- tests > "$output/test-files"
      while IFS= read -r -d '' path; do
        case "$path" in
          tests/guardrails/test_release_*.py) continue ;;
          tests/guardrails/test_helper_*|tests/guardrails/test_receiver_*_release.py)
            [[ "$mode" == helper ]] || continue ;;
          tests/scripts/test_mailbox_m3_parent_receipts.py|tests/scripts/test_mailbox_qa_orchestration.py)
            [[ "$mode" == qa || "$mode" == helper ]] || continue ;;
        esac
        if [[ "$path" != tests/guardrails/* ]]; then
          case "$mode:$path" in
            python:tests/scripts/test_delivery_compatibility_runtime.py|combined:tests/scripts/test_delivery_compatibility_runtime.py) ;;
            python:tests/scripts/*|combined:tests/scripts/*|python:tests/launchd/*|combined:tests/launchd/*) continue ;;
            python:*|combined:*|helper:tests/mailbox/*|qa:tests/scripts/*|helper:tests/scripts/test_mailbox_qa_orchestration.py|helper:tests/scripts/test_mailbox_m3_parent_receipts.py) ;;
            *) continue ;;
          esac
        fi
        case "${path##*/}" in test_*.py|*_test.py) test_args+=("$path") ;; esac
      done < "$output/test-files"
      [[ "${#test_args[@]}" -gt 0 ]] || { printf 'No selected tests found\n' >&2; exit 1; }
      if [[ "$mode" != python && "$mode" != combined ]]; then
        test_args+=(tests/mcp/test_reference_examples.py)
      fi
      if [[ "$mode" == combined ]]; then test_args+=(tests/scripts/test_production_identity_seal.py); fi
      if [[ "$mode" == native || "$mode" == helper ]]; then
        test_args+=(tests/contract tests/scripts/test_production_identity_seal.py)
      fi
      ;;
  esac
  if [[ "$mode" != full && "$mode" != draft ]]; then
    for name in \
      test_brand_readme_local_links_resolve_inside_repository \
      test_install_commands_require_one_verified_local_wheel \
      test_installation_guides_point_to_stable_releases \
      test_versioned_setup_links_to_matching_mailbox_release_assets; do
      test_args+=("tests/guardrails/test_release_management.py::$name")
    done
  fi
  if [[ "$mode" == full && "${CI_COVERAGE:-1}" == 1 ]]; then
    uv run pytest -q "${test_args[@]}" \
      --cov --cov-config=pyproject.toml --cov-report=term \
      "--cov-report=xml:$output/coverage.xml" \
      "--cov-report=json:$output/coverage.json" \
      --durations=30 --durations-min=1.0 "--junitxml=$output/pytest-$mode.xml"
  else
    uv run pytest -q "${test_args[@]}" \
      --durations=30 --durations-min=1.0 "--junitxml=$output/pytest-$mode.xml"
  fi
}

run_python() {
  uv run python scripts/public-release-audit.py --strict
  uv run ruff format --check .
  uv run ruff check .
  if [[ "$mode" == draft ]]; then run_tests; return; fi
  uv run basedpyright
  uv run bandit -r src -q
  uv run pip-audit --local --skip-editable
  uv run check-jsonschema --builtin-schema vendor.github-workflows .github/workflows/*.yml
  uv run check-jsonschema --builtin-schema custom.github-workflows-require-timeout .github/workflows/*.yml
  run_tests
  rm -rf -- "$output/dist"
  uv build --build-constraints .github/release/build-constraints.txt \
    --require-hashes --out-dir "$output/dist"
  uv run python scripts/package-smoke.py --dist-dir "$output/dist"
  git diff --check
  git diff --cached --check
}

helper_command() {
  local log="$1" status
  shift
  { printf 'argv:'; printf ' %q' "$@"; printf '\n'; } >> "$output/helper/commands.log"
  if "$@" 2>&1 | tee "$output/helper/$log"; then
    status=0
  else
    status=$?
  fi
  printf 'exit: %s\n' "$status" >> "$output/helper/commands.log"
  return "$status"
}

run_helper() {
  helper="$output/helper"
  # This lane is runner-owned. Never accept a stale executable or build product.
  rm -rf -- "$helper"
  mkdir -p "$helper"
  helper_sources=(
    macos/HealthBridgeMailboxAckPublisher/main.swift
    macos/HealthBridgeMailboxAckPublisher/Tests/NativePairingLocalFakeTests.swift
    macos/HealthBridgeMailboxAckPublisher/Info.plist
    macos/HealthBridgeMailboxAckPublisher/HealthBridgeMailboxAckPublisher.entitlements
    macos/HealthBridgeMailboxAckPublisher/HealthBridgeMailboxAckPublisher.xcodeproj/project.pbxproj
    scripts/run-checks.sh
  )
  shasum -a 256 "${helper_sources[@]}" > "$helper/sources-before.sha256"
  helper_command compiler-version.log xcrun swiftc --version
  helper_command xcode-version.log xcodebuild -version
  helper_command sdk-version.log xcrun --sdk macosx --show-sdk-version
  helper_command compile.log xcrun swiftc -D HEALTH_BRIDGE_ISOLATED_HELPER_TEST_HOST \
    -module-cache-path "$helper/swift" \
    macos/HealthBridgeMailboxAckPublisher/main.swift \
    macos/HealthBridgeMailboxAckPublisher/Tests/NativePairingLocalFakeTests.swift \
    -o "$helper/native-tests"
  [[ -f "$helper/native-tests" && -x "$helper/native-tests" ]] || {
    printf 'Missing executable native test host\n' >&2; exit 1;
  }
  xcrun lipo -archs "$helper/native-tests" > "$helper/architectures.log"
  shasum -a 256 "$helper/native-tests" > "$helper/native-tests-before.sha256"
  # Capture identity even when the host exits nonzero.
  local test_status=0
  helper_command test.log "$helper/native-tests" || test_status=$?
  shasum -a 256 "$helper/native-tests" > "$helper/native-tests-after.sha256"
  [[ "$test_status" -eq 0 ]] || return "$test_status"
  cmp "$helper/native-tests-before.sha256" "$helper/native-tests-after.sha256"
  awk '
    /^CASES=[0-9]+ PASSED=[0-9]+ FAILED=[0-9]+ SKIPPED=[0-9]+$/ {
      summaries++
      split($1, cases, "="); split($2, passed, "=")
      split($3, failed, "="); split($4, skipped, "=")
      valid = cases[2] > 0 && passed[2] == cases[2] && failed[2] == 0 && skipped[2] == 0
    }
    END { exit !(summaries == 1 && valid) }
  ' "$helper/test.log"
  helper_command build.log xcodebuild \
    -project macos/HealthBridgeMailboxAckPublisher/HealthBridgeMailboxAckPublisher.xcodeproj \
    -target HealthBridgeMailboxAckPublisher -sdk macosx -configuration Release \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO ONLY_ACTIVE_ARCH=YES \
    "CONFIGURATION_BUILD_DIR=$helper/build" \
    "OBJROOT=$helper/objects" "SYMROOT=$helper/products" \
    "SHARED_PRECOMPS_DIR=$helper/precompiled" \
    "CLANG_MODULE_CACHE_PATH=$helper/clang" "SWIFT_MODULE_CACHE_PATH=$helper/swift" build
  local app="$helper/build/HealthBridgeMailboxAckPublisher.app/Contents/MacOS/HealthBridgeMailboxAckPublisher"
  [[ -f "$app" && -x "$app" ]] || {
    printf 'Missing unsigned helper executable\n' >&2; exit 1;
  }
  shasum -a 256 "$app" > "$helper/app.sha256"
  xcrun lipo -archs "$app" >> "$helper/architectures.log"
  printf '%s\n' \
    'isolated production logic: executed; see test.log' \
    'unsigned production target: compiled only; see build.log' \
    'signed-distribution qualification: NOT RUN' > "$helper/qualification.txt"
}

run_app_tests() {
  local simulator suite
  # Run the entire target, then require a clean, nonempty result for each suite.
  local suites=(
    CompanionConnectionPresentationAppTests CompanionPairingInputAppTests
    BackgroundAcceptedTransferObservationAppTests CompanionSyncPresentationAppTests
    HealthBridgeCompanionResetAdmissionTests MailboxForegroundLaunchCatchUpTests
    NutritionCompatibilityAppTests NutritionMailboxBackgroundStoreAppTests
    NutritionCompatibilityTests NutritionOrderingTests ReceiverCapabilitiesTests
    MailboxReceiverCapabilitiesTests ReceiverCapabilityResolverTests
  )
  simulator="$(xcrun simctl list devices available -j | python3 -c '
import json, sys
phones = [
    (tuple(map(int, runtime.split("iOS-")[1].split("-"))), device["udid"])
    for runtime, devices in json.load(sys.stdin)["devices"].items()
    if ".iOS-" in runtime
    for device in devices if device["isAvailable"] and device["name"].startswith("iPhone")
]
if not phones or max(phones)[0] < (18,):
    sys.exit("App tests require an available iPhone simulator with iOS 18 or later")
print(max(phones)[1])
')"
  xcodebuild -project HealthBridgeCompanion.xcodeproj -scheme HealthBridgeCompanion \
    -destination "platform=iOS Simulator,id=$simulator" -derivedDataPath "$output/app-tests" \
    -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
    OTHER_SWIFT_FLAGS='$(inherited) -D HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST' \
    -only-testing:HealthBridgeCompanionAppTests test | tee "$output/app-tests.log"
  for suite in "${suites[@]}"; do
    awk -v suite="$suite" '
      summary && /Test Suite / { exit }
      index($0, "Test Suite \047" suite "\047 passed") { summary = 1; next }
      summary && /Executed/ {
        passed = /Executed [1-9][0-9]* tests?, with 0 failures/ && !/skipped/; exit
      }
      END { exit !passed }
    ' "$output/app-tests.log" || { printf 'Missing or incomplete %s\n' "$suite" >&2; exit 1; }
  done
}

run_native() {
  case "$mode" in maintenance|catalog|python|draft) return 0 ;; esac
  if [[ "${CI_SEPARATE_SHIPPING:-0}" == 1 ]]; then
    [[ "${1:-all}:$mode:${GITHUB_EVENT_NAME:-}:${GITHUB_REF:-}" == builds:full:push:refs/heads/main ]] || usage
  fi
  if [[ "$(uname -s)" != Darwin ]]; then
    printf 'Selected native checks require macOS with Xcode\n' >&2
    exit 1
  fi
  if [[ "${1:-all}" == all ]]; then
    bash scripts/swift-analysis.sh
  fi
  if [[ "$mode" == full || "$mode" == helper ]]; then
    run_helper
    shasum -a 256 "${helper_sources[@]}" > "$helper/sources-after.sha256"
    cmp "$helper/sources-before.sha256" "$helper/sources-after.sha256"
  fi
  (
    cd ios/HealthBridgeCompanion
    build_paths=(
      "SYMROOT=$output/xcode"
      "OBJROOT=$output/xcode-objects"
      "CLANG_MODULE_CACHE_PATH=$output/module-cache"
    )
    if [[ "$mode" == full ]]; then export HEALTH_BRIDGE_FIFO_STRESS=1; fi
    run_app_tests
    if [[ "${CI_SEPARATE_SHIPPING:-0}" != 1 ]]; then
      swift test --scratch-path "$output/swift" --cache-path "$output/swift-cache"
      if [[ "$mode" == full ]]; then
        xcodebuild -project HealthBridgeCompanion.xcodeproj \
          -target HealthBridgeCompanion -sdk iphonesimulator -configuration Debug \
          CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO "${build_paths[@]}" build
      fi
      xcodebuild -project HealthBridgeCompanion.xcodeproj \
        -target HealthBridgeCompanion -sdk iphoneos -configuration Debug \
        CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO "${build_paths[@]}" build
    fi
    [[ "$mode" == full || "$mode" == qa ]] || exit 0
    xcodebuild -project HealthBridgeCompanion.xcodeproj \
      -target HealthBridgeCompanionPublicDocumentsQA -sdk iphonesimulator -configuration Debug \
      CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO "${build_paths[@]}" build
    xcodebuild -project HealthBridgeCompanion.xcodeproj \
      -target HealthBridgeCompanionPublicDocumentsQA -sdk iphoneos -configuration Debug \
      CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO "${build_paths[@]}" build
  )
}

case "$1" in
  local|full)
    uv sync --all-extras --dev --locked
    scratch="$(mktemp -d "${TMPDIR:-/tmp}/health-bridge-checks.XXXXXX")"
    scratch="$(cd "$scratch" && pwd -P)"
    trap 'rm -rf "$scratch"' EXIT
    case "$scratch/" in
      "$root/"*) printf 'Temporary directory must be outside checkout\n' >&2; exit 1 ;;
    esac
    mkdir -p "$scratch/home" "$scratch/tmp" "$scratch/cache"
    export TMPDIR="$scratch/tmp" XDG_CACHE_HOME="$scratch/cache"
    (
      export HOME="$scratch/home"
      run_python
    )
    run_native
    printf 'Selected local checks passed; hosted CodeQL and native fuzzing remain CI checks.\n'
    ;;
  python) run_python ;;
  native) run_native ;;
  native-builds) run_native builds ;;
  tests)
    uv run python scripts/public-release-audit.py --strict
    run_tests ;;
esac
