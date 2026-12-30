#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$root"

usage() {
  printf '%s\n' \
    'Usage: run-checks.sh local [BASE_REF]' \
    '       run-checks.sh full' \
    '       run-checks.sh native-builds PROFILE [shard-1|shard-2|helper|swift|shipping-simulator|shipping-device|qa-simulator|qa-device]' \
    '       run-checks.sh python|native|tests maintenance|catalog|python|native|combined|helper|qa|draft|full' >&2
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
  native-builds)
    [[ "$#" -eq 2 || "$#" -eq 3 ]] || usage
    mode="$2"
    ;;
  python|native|tests)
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
    test_args+=(--cov --cov-config=pyproject.toml --cov-report=term
      "--cov-report=xml:$output/coverage.xml" "--cov-report=json:$output/coverage.json")
  fi
  # Keep module fixtures on one worker and bound concurrency on large hosts.
  uv run pytest -q -n auto --maxprocesses=4 --dist loadscope "${test_args[@]}" \
    --durations=30 --durations-min=1.0 "--junitxml=$output/pytest-$mode.xml"
}

run_python() {
  uv run python scripts/public-release-audit.py --strict
  uv run ruff format --check .
  uv run ruff check .
  npm --prefix node-cli ci --ignore-scripts --no-audit --no-fund
  npm --prefix node-cli test
  uv run python scripts/stage-clack.py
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

# XCTest's suite summary must immediately account for all expected cases.
check_suite() {
  local suite="${1%:*}" count="${1#*:}"
  awk -v suite="$suite" -v count="$count" '
    /Test Suite / {
      summary = index($0, "Test Suite \047" suite "\047 passed")
      if (summary) found++
    }
    summary && /Executed/ {
      passed = $0 ~ ("Executed " count " tests?, with 0 failures") && !/skipped/
      summary = 0
    }
    END { exit !(found == 1 && passed) }
  ' "$2" || { printf 'Missing or incomplete %s\n' "$suite" >&2; exit 1; }
}

# These exact methods are shared with SwiftPM. Require a passing Core result for
# each hosted exclusion while keeping the local unfiltered app target intact.
core_cases=(
  MailboxReceiverCapabilitiesTests/testPythonGoldenAndUnknownFieldSignatureBinding
  MailboxReceiverCapabilitiesTests/testRejectsSignedWrongWrapperAndRequiredFields
  MailboxReceiverCapabilitiesTests/testFalseDeclarationAndMalformedBounds
  MailboxReceiverCapabilitiesTests/testTrustedKeyCannotBeReplacedByWrapper
  NutritionCompatibilityTests/testMailboxCapabilitiesGoldenPrimitivesAndUnknownFieldTamper
  NutritionCompatibilityTests/testCancelledNutritionPreparationCannotPublishPlan
  NutritionCompatibilityTests/testPreparedSelectionCannotCreateProjection
  NutritionCompatibilityTests/testChangedNutritionPayloadCannotPublishPlan
  NutritionCompatibilityTests/testResetDuringNutritionPreparationCannotPublishPlan
  NutritionCompatibilityTests/testChangedNutritionOwnerCannotPublishPlan
  NutritionCompatibilityTests/testCapabilityRequiresBothSchemasAndJSONBoolean
  NutritionCompatibilityTests/testCatalogOnlyNutritionIsWithheldWithoutDroppingSupportedCatalog
  NutritionCompatibilityTests/testFutureNutritionDoesNotInheritFiveTypeCapability
  NutritionCompatibilityTests/testHeldOriginalSurvivesProjectionACKAndReopen
  NutritionCompatibilityTests/testSupportedCheckpointCanFinalizePastHeldNutrition
  NutritionOrderingTests/testUncertainMixedParentFencesNewerWorkoutThroughReopenAndReselection
  NutritionOrderingTests/testCapabilityUpgradeDoesNotReplayAcknowledgedOlderWorkout
  NutritionOrderingTests/testSplitCheckpointWaitsForBothChildAcceptances
  NutritionOrderingTests/testOrdinaryFinalEntryCompletesTransactionAfterSplitAcceptance
  NutritionOrderingTests/testLegacyMixedQueueIsHeldWithoutDeletingOriginal
  ReceiverCapabilityResolverTests/testMailboxNeverFallsBackToRetainedHTTP
  ReceiverCapabilityResolverTests/testDirectUsesAuthenticatedConfiguration
  ReceiverCapabilityResolverTests/testReplacementAndClosedAdmissionFenceLateSuccessAndFailure
  ReceiverCapabilityResolverTests/testCancellationFencesLateSupportedResult
  ReceiverCapabilityResolverTests/testLegacyHTTPRecordUsesDirectConfigurationWithoutRewritingPairing
)

run_app_tests() (
  local lane="$1" suite method simulator selection device runtime total=0
  # Balance by XCTest duration. Keep storage, actor and provider tests on iOS.
  local first=(
    HealthBridgeCompanionResetAdmissionTests:201 AutomaticReaderEvidenceAppTests:1
    BackgroundAcceptedTransferObservationAppTests:15
    CompanionConnectionPresentationAppTests:14 CompanionPairingInputAppTests:21
    NutritionMailboxBackgroundStoreAppTests:1
  )
  local shared=(
    MailboxReceiverCapabilitiesTests:5 NutritionCompatibilityTests:4 NutritionOrderingTests:5
  )
  local second=(
    CompanionSyncPresentationAppTests:49 CompanionDurabilityAppTests:3 NutritionCompatibilityAppTests:24
    MailboxForegroundLaunchCatchUpTests:42
  )
  local suites=() filters=()
  local app_args=(
    -project HealthBridgeCompanion.xcodeproj -scheme HealthBridgeCompanion
    -derivedDataPath "$output/$lane" -parallel-testing-enabled NO
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO
    OTHER_SWIFT_FLAGS='$(inherited) -D HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST'
  )
  selection="$(xcrun simctl list devices available -j | python3 -c '
import json, sys
phones = [
    (tuple(map(int, runtime.split("iOS-")[1].split("-"))), device["udid"],
     device["deviceTypeIdentifier"], runtime)
    for runtime, devices in json.load(sys.stdin)["devices"].items()
    if ".iOS-" in runtime
    for device in devices if device["isAvailable"] and device["name"].startswith("iPhone")
]
if not phones or max(phones)[0] < (18,):
    sys.exit("App tests require an available iPhone simulator with iOS 18 or later")
print(*max(phones)[1:])
')"
  read -r simulator device runtime < <(printf '%s\n' "$selection")
  case "$lane" in
    shard-1)
      suites=("${first[@]}" "${shared[@]}")
      for suite in "${suites[@]}"; do
        filters+=("-only-testing:HealthBridgeCompanionAppTests/${suite%:*}")
      done
      for method in "${core_cases[@]}"; do
        [[ "$method" == ReceiverCapabilityResolverTests/* ]] && continue
        filters+=("-skip-testing:HealthBridgeCompanionAppTests/$method")
      done ;;
    shard-2)
      # Run the complement so a newly added suite cannot silently disappear.
      suites=("${second[@]}")
      for suite in "${first[@]}" "${shared[@]}" ReceiverCapabilitiesTests ReceiverCapabilityResolverTests; do
        filters+=("-skip-testing:HealthBridgeCompanionAppTests/${suite%:*}")
      done ;;
    all)
      # Local and release fallback runs exercise the unfiltered target.
      suites=("${first[@]}" "${second[@]}" ReceiverCapabilitiesTests:3
        MailboxReceiverCapabilitiesTests:9 NutritionCompatibilityTests:15
        NutritionOrderingTests:10 ReceiverCapabilityResolverTests:5)
      filters=(-only-testing:HealthBridgeCompanionAppTests test) ;;
    *) usage ;;
  esac
  if [[ "$lane" != all ]]; then
    # Only ever boot or delete the disposable device created by this shard.
    simulator="$(xcrun simctl create "HealthBridge-$lane-$$" "$device" "$runtime")"
    [[ "$simulator" =~ ^[0-9A-Fa-f-]{36}$ ]] || exit 1
    trap 'xcrun simctl delete "$simulator"' EXIT
    local booted=yes
    if ! xcrun simctl boot "$simulator" || ! xcrun simctl bootstatus "$simulator" -b; then
      booted=no
    fi
    # Give cold Xcode launches two full windows plus backoff. Keep polling
    # successful listings separately while the new device becomes eligible.
    if ! python3 -c '
import re, subprocess, sys, time
device, booted, *args = sys.argv[1:]
command = ["xcodebuild", *args, "-showdestinations"]
launch_timeout = 120
deadline = time.monotonic() + 2 * launch_timeout + 10
timeouts = 0
output = ""
for attempt in range(12):
    if attempt:
        time.sleep(max(0, min(2, deadline - time.monotonic())))
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        break
    try:
        listing = subprocess.run(command, text=True, stdout=subprocess.PIPE,
                                 stderr=subprocess.STDOUT, timeout=min(launch_timeout, remaining))
    except subprocess.TimeoutExpired as error:
        timeouts += 1
        output = (error.stdout or b"").decode(errors="replace")
        print(f"Timed out listing scheme destinations (attempt {attempt + 1})", file=sys.stderr)
        if timeouts == 2:
            print(output, file=sys.stderr)
            sys.exit("xcodebuild -showdestinations timed out twice for " + device)
    else:
        output = listing.stdout
        if listing.returncode and booted == "yes":
            print(output, file=sys.stderr)
            sys.exit(f"xcodebuild -showdestinations failed (exit {listing.returncode})")
        available = output.split("Ineligible destinations")[0]
        if booted == "yes" and re.search(r"\bid:\s*" + re.escape(device) + r"\b", available, re.I):
            sys.exit(0)
        # A cold Xcode can return only the generic simulator placeholder on
        # every snapshot. Let one process wait for the exact destination.
        simulators = [line for line in available.splitlines() if "platform:iOS Simulator" in line]
        if booted == "yes" and simulators and all(":placeholder" in line for line in simulators):
            remaining = int(deadline - time.monotonic())
            if remaining <= 0:
                break
            try:
                settings = subprocess.run(
                    ["xcodebuild", *args, "-destination", "platform=iOS Simulator,id=" + device,
                     "-destination-timeout", str(remaining), "-showBuildSettings"],
                    text=True, stdout=subprocess.PIPE, timeout=remaining,
                )
            except subprocess.TimeoutExpired:
                sys.exit("Timed out resolving simulator " + device)
            if settings.returncode:
                sys.exit(f"Simulator resolution failed (exit {settings.returncode})")
            identifiers = re.findall(r"^\s*TARGET_DEVICE_IDENTIFIER = (\S+)", settings.stdout, re.M)
            if set(identifiers) != {device}:
                sys.exit("Unexpected simulator in build settings for " + device)
            sys.exit(0)
    if booted != "yes":
        break
print(output, file=sys.stderr)
sys.exit(("Simulator boot failed: " if booted != "yes" else "Simulator missing from scheme destinations: ") + device)
' "$simulator" "$booted" "${app_args[@]}"; then
      xcrun simctl list runtimes >&2 || true
      xcrun simctl list devices available >&2 || true
      exit 1
    fi
    filters+=(test)
  fi
  xcodebuild "${app_args[@]}" -destination "platform=iOS Simulator,id=$simulator" \
    "${filters[@]}" | tee "$output/$lane.log"
  for suite in "${suites[@]}"; do
    check_suite "$suite" "$output/$lane.log"
    total=$((total + ${suite#*:}))
  done
  check_suite "HealthBridgeCompanionAppTests.xctest:$total" "$output/$lane.log"
)

run_native_lane() (
  local lane="$1"
  if [[ "$lane" == helper ]]; then
    run_helper
    shasum -a 256 "${helper_sources[@]}" > "$helper/sources-after.sha256"
    cmp "$helper/sources-before.sha256" "$helper/sources-after.sha256"
    exit 0
  fi
  cd ios/HealthBridgeCompanion
  build_paths=(
    "SYMROOT=$output/xcode"
    "OBJROOT=$output/xcode-objects"
    "CLANG_MODULE_CACHE_PATH=$output/module-cache"
  )
  case "$lane" in
    all|shard-1|shard-2) run_app_tests "$lane" ;;
    swift)
      local parity method
      parity="$(mktemp -d "${TMPDIR:-/tmp}/bridge-replay.XXXXXXXX")"
      trap 'rm -r -- "$parity"' EXIT
      export HEALTH_BRIDGE_SYNTHETIC_REPLAY="$parity"
      swift test --scratch-path "$output/swift" --cache-path "$output/swift-cache" | tee "$output/swift.log"
      # These pure HTTP decoding cases are SwiftPM-only on hosted CI.
      check_suite ReceiverCapabilitiesTests:3 "$output/swift.log"
      for method in "${core_cases[@]}"; do
        grep -Fq "HealthBridgeCompanionCoreTests.${method/\// }]' passed" "$output/swift.log" ||
          { printf 'Missing Core proof for %s\n' "$method" >&2; exit 1; }
      done
      for stream in single packed control reset; do
        [[ -s "$parity/$stream-0.json" ]] || { echo "Missing Swift $stream export" >&2; exit 1; }
      done
      cd "$root"
      mkdir "$parity/home"
      HOME="$parity/home" uv run pytest -q \
        tests/receiver/test_receiver_source_binding.py::test_native_imported_token_cannot_prove_source_continuity \
        tests/receiver/test_receiver_source_binding.py::test_native_private_reset_preserves_tombstone_order \
        tests/receiver/test_receiver_source_binding.py::test_native_direct_packing_parity_and_retry \
        | tee "$output/receiver-replay.log"
      grep -Eq "^3 passed" "$output/receiver-replay.log" ;;
    shipping-simulator)
      xcodebuild -project HealthBridgeCompanion.xcodeproj \
        -target HealthBridgeCompanion -sdk iphonesimulator -configuration Debug \
        CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO "ARCHS=arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
        "${build_paths[@]}" build ;;
    shipping-device)
      xcodebuild -project HealthBridgeCompanion.xcodeproj \
        -target HealthBridgeCompanion -sdk iphoneos -configuration Debug \
        CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO ARCHS=arm64 "${build_paths[@]}" build ;;
    qa-simulator)
      xcodebuild -project HealthBridgeCompanion.xcodeproj \
        -target HealthBridgeCompanionPublicDocumentsQA -sdk iphonesimulator -configuration Debug \
        CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO "${build_paths[@]}" build ;;
    qa-device)
      xcodebuild -project HealthBridgeCompanion.xcodeproj \
        -target HealthBridgeCompanionPublicDocumentsQA -sdk iphoneos -configuration Debug \
        CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO "${build_paths[@]}" build ;;
    *) usage ;;
  esac
)

run_native() {
  case "$mode" in
    maintenance|catalog|python|draft)
      [[ "$#" -eq 1 ]] || usage
      return 0 ;;
  esac
  if [[ "$(uname -s)" != Darwin ]]; then
    printf 'Selected native checks require macOS with Xcode\n' >&2
    exit 1
  fi
  if [[ "$mode" == full ]]; then export HEALTH_BRIDGE_FIFO_STRESS=1; fi
  if [[ "$#" -eq 2 ]]; then
    [[ "$2" != all ]] || usage
    run_native_lane "$2"
    return
  fi
  if [[ "$1" == all ]]; then bash scripts/swift-analysis.sh; fi
  if [[ "$mode" == full || "$mode" == helper ]]; then run_native_lane helper; fi
  run_native_lane all
  run_native_lane swift
  if [[ "$mode" == full ]]; then run_native_lane shipping-simulator; fi
  run_native_lane shipping-device
  if [[ "$mode" == full || "$mode" == qa ]]; then
    run_native_lane qa-simulator
    run_native_lane qa-device
  fi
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
    mkdir -m 700 "$scratch/home" "$scratch/tmp" "$scratch/cache"
    export TMPDIR="$scratch/tmp" XDG_CACHE_HOME="$scratch/cache"
    (
      export HOME="$scratch/home"
      run_python
    )
    run_native all
    printf 'Selected local checks passed; hosted CodeQL and native fuzzing remain CI checks.\n'
    ;;
  python) run_python ;;
  native) run_native all ;;
  native-builds) run_native builds "${@:3}" ;;
  tests)
    uv run python scripts/public-release-audit.py --strict
    run_tests ;;
esac
