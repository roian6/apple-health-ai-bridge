from __future__ import annotations

import hashlib
import os
import re
import subprocess
from pathlib import Path
from typing import TYPE_CHECKING, Final

import pytest

if TYPE_CHECKING:
    from collections.abc import Mapping

ROOT: Final = Path(__file__).resolve().parents[2]
RUNNER: Final = ROOT / "scripts/run-checks.sh"
APP_CASES: Final = {
    "AutomaticReaderEvidenceAppTests": 1,
    "BackgroundAcceptedTransferObservationAppTests": 15,
    "CompanionConnectionPresentationAppTests": 14,
    "CompanionDurabilityAppTests": 3,
    "CompanionPairingInputAppTests": 21,
    "CompanionSyncPresentationAppTests": 49,
    "HealthBridgeCompanionResetAdmissionTests": 201,
    "MailboxForegroundLaunchCatchUpTests": 42,
    "MailboxReceiverCapabilitiesTests": 9,
    "NutritionCompatibilityAppTests": 24,
    "NutritionCompatibilityTests": 15,
    "NutritionMailboxBackgroundStoreAppTests": 1,
    "NutritionOrderingTests": 10,
    "ReceiverCapabilitiesTests": 3,
    "ReceiverCapabilityResolverTests": 5,
}
PHONE: Final = "11111111-1111-1111-1111-111111111111"
RECORDER: Final = """#!/bin/bash
set -eu
program="${0##*/}"
printf '%s\\0' "$program" "$PWD" "$@" >> "$CHECK_CALLS"
printf '\\n' >> "$CHECK_CALLS"
printf '%s\\0' "$program" "$HOME" "${TMPDIR:-}" "$@" >> "$CHECK_ENVS"
printf '\\n' >> "$CHECK_ENVS"
if [[ "$program" == bash && "${1:-}" == scripts/ci-scope.sh ]]; then
  printf '%s\\n' "$FAKE_SCOPE"
  exit 0
fi
if [[ "$program" == npm && "${3:-}" == "$FAIL_ON" ]]; then exit 23; fi
if [[ "$program" == uname ]]; then printf 'Darwin\\n'; fi
if [[ "$program" == xcrun && "$*" == "simctl list devices available -j" ]]; then
  if [[ "${FAIL_ON:-}" == no-phone ]]; then printf '{"devices":{}}'; exit 0; fi
  printf '%s' '{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-18-2":[
    {"name":"iPad Pro","udid":"tablet","isAvailable":true},
    {"name":"iPhone 16","udid":"phone","deviceTypeIdentifier":"type",
     "isAvailable":true}]}}'
fi
if [[ "$program" == xcrun && "$1" == simctl ]]; then
  if [[ "$2" == create ]]; then echo "$PHONE"; fi
  if [[ "$2" == "$FAIL_ON" ]]; then exit 28; fi
fi
if [[ "$program" == swift && "$1" == test && "$FAIL_ON" != swift-missing ]]; then
  if [[ "$FAIL_ON" != swift-no-export ]]; then
    echo "{}" > "$HEALTH_BRIDGE_SYNTHETIC_REPLAY/single-0.json"
    echo "{}" > "$HEALTH_BRIDGE_SYNTHETIC_REPLAY/packed-0.json"
    echo "{}" > "$HEALTH_BRIDGE_SYNTHETIC_REPLAY/control-0.json"
    echo "{}" > "$HEALTH_BRIDGE_SYNTHETIC_REPLAY/reset-0.json"
  fi
  echo "Test Suite 'ReceiverCapabilitiesTests' passed at 2026-01-01"
  echo 'Executed 3 tests, with 0 failures'
  for method in $CORE_CASES; do
    if [[ "$FAIL_ON" == missing-core-case ]]; then break; fi
    echo "Test Case '-[HealthBridgeCompanionCoreTests.${method/\\// }]' passed"
  done
fi
if [[ "$program" == xcodebuild && " $* " == *" -showdestinations "* ]]; then
  if [[ "$FAIL_ON" == placeholder-* ]]; then
    echo "Available destinations for the scheme:"
    echo "  { platform:iOS Simulator, id:dvtdevice-simulator:placeholder, name:Any }"
    exit 0
  fi
  if [[ "$FAIL_ON" == discovery-error ]]; then
    echo "Scheme unavailable" >&2
    exit 65
  fi
  if [[ "$FAIL_ON" == hung-discovery ||
        ( "$FAIL_ON" == cold-timeout && ! -e "$CHECK_CALLS.cold" ) ||
        ( "$FAIL_ON" == timeout-then-ineligible && ! -e "$CHECK_CALLS.cold" ) ]]; then
    touch "$CHECK_CALLS.cold"
    echo "Waiting for CoreSimulator"
    exec sleep 30
  fi
  if [[ ( "$FAIL_ON" == cold-destination || "$FAIL_ON" == timeout-then-ineligible ) &&
        ! -e "$CHECK_CALLS.ineligible" ]]; then
    touch "$CHECK_CALLS.ineligible"
    echo "Ineligible destinations for the scheme: { platform:iOS Simulator, id:$PHONE }"
    exit 0
  fi
  echo "Available destinations: { platform:iOS Simulator, id:$PHONE, name:iPhone }"
fi
if [[ "$program" == xcodebuild && " $* " == *" -showBuildSettings "* ]]; then
  if [[ "$FAIL_ON" == placeholder-hung ]]; then exec sleep 30; fi
  if [[ "$FAIL_ON" == placeholder-empty ]]; then exit 0; fi
  echo "    TARGET_DEVICE_IDENTIFIER = $PHONE"
  if [[ "$FAIL_ON" == placeholder-error ]]; then exit 64; fi
  if [[ "$FAIL_ON" == placeholder-other ]]; then
    echo "    TARGET_DEVICE_IDENTIFIER = 22222222-2222-2222-2222-222222222222"
  fi
fi
if [[ "$program" == uv && "$*" == *test_native_direct_packing_parity_and_retry* ]]; then
  [[ -d "$HEALTH_BRIDGE_SYNTHETIC_REPLAY" ]] || exit 1
  echo "3 passed"
fi
if [[ "$program" == xcodebuild && " $* " == *" test "* ]]; then
  total=0
  for entry in $APP_CASES; do
    suite="${entry%:*}"
    count="${entry#*:}"
    id="HealthBridgeCompanionAppTests/$suite"
    if [[ " $* " == *" -only-testing:HealthBridgeCompanionAppTests/"* &&
          " $* " != *" -only-testing:$id "* ]]; then continue; fi
    if [[ " $* " == *" -skip-testing:$id "* ]]; then continue; fi
    for filter in "$@"; do
      if [[ "$filter" == "-skip-testing:$id/"* ]]; then count=$((count - 1)); fi
    done
    printf "Test Suite '%s' passed at 2026-01-01\\n" "$suite"
    if [[ "$FAIL_ON" == app-missing-count &&
          "$suite" == CompanionConnectionPresentationAppTests ]]; then
      continue
    fi
    case "$FAIL_ON" in
      app-zero) count=0 ;;
      app-partial) count=1 ;;
      app-skip) echo 'Executed 1 test, with 1 test skipped and 0 failures'; continue ;;
    esac
    echo "Executed $count tests, with 0 failures (0 unexpected)"
    total=$((total + count))
    if [[ "$FAIL_ON" == app-missing ]]; then break; fi
  done
  if [[ "$FAIL_ON" == app-extra ]]; then total=$((total + 1)); fi
  echo "Test Suite 'HealthBridgeCompanionAppTests.xctest' passed at 2026-01-01"
  echo "Executed $total tests, with 0 failures"
  if [[ "${FAIL_ON:-}" == app-failure ]]; then exit 27; fi
fi
if [[ "$program" == uv && "${1:-}" == run && "${2:-}" == "${FAIL_ON:-}" ]]; then
  exit 23
fi
if [[ "$program" == xcodebuild && "${FAIL_ON:-}" == xcodebuild &&
      " $* " == *" build "* && " $* " != *" -sdk macosx "* ]]; then
  exit 23
fi
if [[ "$program" == native-tests ]]; then
  if [[ "${FAIL_ON:-}" == native-tests ]]; then exit 24; fi
  case "${FAIL_ON:-}" in
    missing-summary) exit 0 ;;
    zero-cases) printf 'CASES=0 PASSED=0 FAILED=0 SKIPPED=0\\n' ;;
    skipped) printf 'CASES=3 PASSED=2 FAILED=0 SKIPPED=1\\n' ;;
    failed-cases) printf 'CASES=3 PASSED=2 FAILED=1 SKIPPED=0\\n' ;;
    *) printf 'CASES=3 PASSED=3 FAILED=0 SKIPPED=0\\n' ;;
  esac
fi
if [[ "$program" == xcrun && "${1:-}" == swiftc && " $* " == *" -o "* ]]; then
  if [[ "${FAIL_ON:-}" == compile ]]; then exit 25; fi
  while [[ "$#" -gt 0 ]]; do
    if [[ "$1" == -o ]]; then
      if [[ "${FAIL_ON:-}" != missing-binary ]]; then cp "$0" "$2"; fi
      break
    fi
    shift
  done
fi
if [[ "$program" == xcrun && "${1:-}" == lipo ]]; then printf 'arm64\\n'; fi
if [[ "$program" == xcodebuild && " $* " == *" -sdk macosx "* ]]; then
  if [[ "${FAIL_ON:-}" == helper-build ]]; then exit 26; fi
  for arg in "$@"; do
    if [[ "$arg" == CONFIGURATION_BUILD_DIR=* && "${FAIL_ON:-}" != missing-app ]]; then
      app="${arg#*=}/HealthBridgeMailboxAckPublisher.app/Contents/MacOS"
      mkdir -p "$app"
      cp /bin/echo "$app/HealthBridgeMailboxAckPublisher"
    fi
  done
fi
"""


@pytest.fixture
def tools(tmp_path: Path) -> tuple[Mapping[str, str], Path]:
    directory = tmp_path / "bin"
    directory.mkdir()
    calls = tmp_path / "calls"
    for name in ("uv", "npm", "bash", "uname", "swift", "xcodebuild", "xcrun"):
        script = directory / name
        _ = script.write_text(RECORDER)
        script.chmod(0o755)
    return {
        **os.environ,
        "PATH": f"{directory}{os.pathsep}{os.environ['PATH']}",
        "CHECK_CALLS": str(calls),
        "PHONE": PHONE,
        "CORE_CASES": " ".join(
            f"{file.stem}/{match.group(1)}"
            for file in (
                ROOT / "ios/HealthBridgeCompanion/Tests/HealthBridgeCompanionCoreTests"
            ).glob("*.swift")
            if file.stem in APP_CASES
            for match in re.finditer(r"func (test\w+)\(", file.read_text())
        ),
        "APP_CASES": " ".join(f"{name}:{count}" for name, count in APP_CASES.items()),
        "FAIL_ON": "",
        "CHECK_ENVS": str(tmp_path / "environments"),
        "CHECKS_OUTPUT_DIR": str(tmp_path / "output"),
    }, calls


def _calls(path: Path) -> list[list[str]]:
    return [line.rstrip("\0").split("\0") for line in path.read_text().splitlines()]


@pytest.mark.parametrize(
    ("profile", "coverage_setting", "records_coverage"),
    [
        ("maintenance", "1", False),
        ("python", "1", False),
        ("native", "1", False),
        pytest.param("full", None, True, id="full-default"),
        pytest.param("full", "1", True, id="full-instrumented"),
        pytest.param("full", "0", False, id="full-ready"),
    ],
)
def test_actual_runner_selects_component_tests_and_preserves_coverage(
    tools: tuple[Mapping[str, str], Path],
    profile: str,
    coverage_setting: str | None,
    records_coverage: bool,
) -> None:
    # Given: real runner control flow with only its external test executable recorded.
    environment, calls = tools
    env = dict(environment)
    _ = env.pop("CI_COVERAGE", None)
    if coverage_setting is not None:
        env["CI_COVERAGE"] = coverage_setting
    # When: it selects a concrete profile.
    result = subprocess.run(
        ["/bin/bash", str(RUNNER), "tests", profile],
        env=env,
        check=False,
        capture_output=True,
        text=True,
        timeout=10,
    )
    # Then: commands cover the selected consumers without falsely reporting full tests.
    assert result.returncode == 0, result.stdout + result.stderr
    audit, command = _calls(calls)
    assert audit[2:] == ["run", "python", "scripts/public-release-audit.py", "--strict"]
    assert command[:4] == ["uv", str(ROOT), "run", "pytest"]
    args = command[4:]
    if records_coverage:
        assert {
            "--cov",
            "--cov-config=pyproject.toml",
            "--cov-report=term",
            f"--cov-report=xml:{env['CHECKS_OUTPUT_DIR']}/coverage.xml",
            f"--cov-report=json:{env['CHECKS_OUTPUT_DIR']}/coverage.json",
        } <= set(args)
    else:
        assert not any(arg.startswith("--cov") for arg in args)
    assert f"--junitxml={environment['CHECKS_OUTPUT_DIR']}/pytest-{profile}.xml" in args
    if profile == "full":
        assert "tests" in args
    elif profile == "python":
        assert "tests/queries/test_date_boundaries.py" in args
        assert "tests/receiver/test_mailbox_keys_reopened.py" in args
        assert "tests/guardrails/test_release_provenance.py" not in args
        assert "tests/guardrails/test_release_maintenance_policy.py" not in args
    else:
        assert "tests/guardrails/test_repository_automation.py" in args
        assert "tests/guardrails/test_ios_app_privacy.py" in args
        assert "tests/guardrails/test_public_release_audit.py" in args
        assert "tests/guardrails/test_public_language.py" in args
        assert "tests/guardrails/test_governance_surfaces.py" in args
        assert "tests/mcp/test_reference_examples.py" in args
        assert "tests" not in args
        assert "tests/receiver/test_mailbox_keys_reopened.py" not in args
        assert ("tests/contract" in args) is (profile == "native")
    if profile != "full":
        for name in (
            "test_install_commands_require_one_verified_local_wheel",
            "test_installation_guides_point_to_stable_releases",
        ):
            assert f"tests/guardrails/test_release_management.py::{name}" in args


@pytest.mark.parametrize("failure", ["pytest", "ruff", "ci", "test"])
def test_selected_python_failure_stops_before_package_success(
    tools: tuple[Mapping[str, str], Path], failure: str
) -> None:
    # Given: a selected test or static-check command fails at its process boundary.
    environment, calls = tools
    # When: the complete Python runner executes the maintenance profile.
    result = subprocess.run(
        ["/bin/bash", str(RUNNER), "python", "maintenance"],
        env={**environment, "FAIL_ON": failure},
        check=False,
        capture_output=True,
        text=True,
        timeout=10,
    )
    # Then: its real exit code propagates and later success cannot mask it.
    assert result.returncode == 23
    assert not any(call[2:3] == ["build"] for call in _calls(calls))


def test_native_runner_preserves_both_targets_and_unsigned_sdks(
    tools: tuple[Mapping[str, str], Path],
) -> None:
    # Given: platform tools are recorded without requiring Xcode on Python CI.
    environment, calls = tools
    # When: the actual native runner schedules its commands.
    result = subprocess.run(
        ["/bin/bash", str(RUNNER), "native", "full"],
        env=environment,
        check=False,
        capture_output=True,
        text=True,
        timeout=10,
    )
    # Then: lint, package tests and all four unsigned app configurations remain.
    assert result.returncode == 0, result.stdout + result.stderr
    recorded = _calls(calls)
    assert any(
        call[0] == "bash" and call[2:] == ["scripts/swift-analysis.sh"]
        for call in recorded
    )
    assert any(call[0] == "swift" and call[2] == "test" for call in recorded)
    assert any(
        "test_native_direct_packing_parity_and_retry" in call[-1] for call in recorded
    )
    assert any(
        call[0] == "uv"
        and len(call) >= 3
        and "test_native_imported_token_cannot_prove_source_continuity" in call[-3]
        and "test_native_private_reset_preserves_tombstone_order" in call[-2]
        for call in recorded
    )
    builds = [
        call
        for call in recorded
        if call[0] == "xcodebuild" and "-target" in call and "macosx" not in call
    ]
    assert {
        (call[call.index("-target") + 1], call[call.index("-sdk") + 1])
        for call in builds
    } == {
        (target, sdk)
        for target in (
            "HealthBridgeCompanion",
            "HealthBridgeCompanionPublicDocumentsQA",
        )
        for sdk in ("iphonesimulator", "iphoneos")
    }
    assert len(builds) == 4
    for call in recorded:
        if call[0] == "xcodebuild" and call[2:] != ["-version"]:
            assert "CODE_SIGNING_ALLOWED=NO" in call
            assert "CODE_SIGNING_REQUIRED=NO" in call
    assert all(call[1] == str(ROOT / "ios/HealthBridgeCompanion") for call in builds)


def test_hosted_shards_cover_every_suite_once_on_disposable_devices(
    tools: tuple[Mapping[str, str], Path],
) -> None:
    environment, calls = tools
    covered: set[str] = set()
    for shard, count in ((1, 267), (2, 118)):
        _ = subprocess.run(
            ["/bin/bash", str(RUNNER), "native-builds", "full", f"shard-{shard}"],
            env=environment,
            check=True,
            timeout=10,
        )
        _, listing, create, boot, ready, discovery, app, delete = _calls(calls)
        calls.unlink()
        assert listing[2:] == ["simctl", "list", "devices", "available", "-j"]
        assert create[2:4] == ["simctl", "create"]
        assert create[-2:] == ["type", "com.apple.CoreSimulator.SimRuntime.iOS-18-2"]
        assert boot[2:] == ["simctl", "boot", PHONE]
        assert ready[2:] == ["simctl", "bootstatus", PHONE, "-b"]
        assert discovery[-1] == "-showdestinations"
        assert discovery[:-1] == app[: app.index("-destination")]
        assert "CODE_SIGNING_ALLOWED=NO" in discovery
        assert delete[2:] == ["simctl", "delete", PHONE]
        assert app[0] == "xcodebuild"
        assert app[-1] == "test"
        assert (
            app[app.index("-destination") + 1] == f"platform=iOS Simulator,id={PHONE}"
        )
        assert app[app.index("-parallel-testing-enabled") + 1] == "NO"
        assert (
            "OTHER_SWIFT_FLAGS=$(inherited) -D HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST"
            in app
        )
        selected = {
            arg.split("/")[-1] for arg in app if arg.startswith("-only-testing:")
        }
        excluded = {
            arg.split("/")[-1]
            for arg in app
            if arg.startswith("-skip-testing:") and arg.count("/") == 1
        }
        suites = (selected or set(APP_CASES)) - excluded
        methods = {
            arg
            for arg in app
            if arg.startswith("-skip-testing:") and arg.count("/") == 2
        }
        assert len(methods) == (20 if shard == 1 else 0)
        assert sum(APP_CASES[name] for name in suites) - len(methods) == count
        assert suites.isdisjoint(covered)
        covered.update(suites)
    assert covered == set(APP_CASES) - {
        "ReceiverCapabilitiesTests",
        "ReceiverCapabilityResolverTests",
    }


@pytest.mark.parametrize("resolution", ["ready", "other", "empty", "error", "hung"])
def test_placeholder_listing_requires_exact_target_resolution_before_testing(
    tools: tuple[Mapping[str, str], Path], tmp_path: Path, resolution: str
) -> None:
    environment, calls = tools
    _ = (tmp_path / "sitecustomize.py").write_text(
        """import subprocess
run = subprocess.run
def short_run(command, **kwargs):
    if "-showBuildSettings" in command:
        assert kwargs["timeout"] == int(command[-2])
        kwargs["timeout"] = 0.5
    return run(command, **kwargs)
subprocess.run = short_run
"""
    )
    result = subprocess.run(
        ["/bin/bash", str(RUNNER), "native-builds", "full", "shard-1"],
        env={
            **environment,
            "FAIL_ON": f"placeholder-{resolution}",
            "PYTHONPATH": str(tmp_path),
        },
        check=False,
        timeout=10,
    )
    _, _, _, _, ready, listing, probe, *following, delete = _calls(calls)
    assert ready[2:] == ["simctl", "bootstatus", PHONE, "-b"]
    assert listing[-1] == "-showdestinations"
    assert probe[:-5] == listing[:-1]
    assert probe[-5:-2] == [
        "-destination",
        f"platform=iOS Simulator,id={PHONE}",
        "-destination-timeout",
    ]
    assert 0 < int(probe[-2]) <= 250
    assert probe[-1] == "-showBuildSettings"
    assert delete[2:] == ["simctl", "delete", PHONE]
    if resolution == "ready":
        assert result.returncode == 0
        assert len(following) == 1
        assert following[0][-1] == "test"
        assert f"platform=iOS Simulator,id={PHONE}" in following[0]
    else:
        assert result.returncode == 1
        assert [call[2:] for call in following] == [
            ["simctl", "list", "runtimes"],
            ["simctl", "list", "devices", "available"],
        ]


def test_cold_destination_retries_until_the_booted_device_is_eligible(
    tools: tuple[Mapping[str, str], Path],
) -> None:
    environment, calls = tools
    _ = subprocess.run(
        ["/bin/bash", str(RUNNER), "native-builds", "native", "shard-1"],
        env={**environment, "FAIL_ON": "cold-destination"},
        check=True,
        timeout=10,
    )
    _, _, _, _, ready, first, retry, app, delete = _calls(calls)
    assert ready[2:] == ["simctl", "bootstatus", PHONE, "-b"]
    assert first == retry
    assert first[-1] == "-showdestinations"
    assert app[-1] == "test"
    assert delete[2:] == ["simctl", "delete", PHONE]


@pytest.mark.parametrize(
    ("failure", "attempts", "diagnostic"),
    [
        ("cold-timeout", 2, "Timed out listing scheme destinations (attempt 1)"),
        (
            "timeout-then-ineligible",
            3,
            "Timed out listing scheme destinations (attempt 1)",
        ),
        ("hung-discovery", 2, "xcodebuild -showdestinations timed out twice"),
        ("discovery-error", 1, "xcodebuild -showdestinations failed (exit 65)"),
    ],
)
def test_shard_discovery_retries_only_transient_timeouts(
    tools: tuple[Mapping[str, str], Path],
    tmp_path: Path,
    failure: str,
    attempts: int,
    diagnostic: str,
) -> None:
    environment, calls = tools
    # Exercise real subprocess timeout and cleanup with a shorter clock in the child.
    _ = (tmp_path / "sitecustomize.py").write_text(
        """import subprocess
run = subprocess.run
def short_run(command, **kwargs):
    if "-showdestinations" in command:
        assert 90 <= kwargs["timeout"] <= 120
        kwargs["timeout"] = 0.5
    return run(command, **kwargs)
subprocess.run = short_run
"""
    )
    result = subprocess.run(
        ["/bin/bash", str(RUNNER), "native-builds", "native", "shard-2"],
        env={**environment, "FAIL_ON": failure, "PYTHONPATH": str(tmp_path)},
        capture_output=True,
        text=True,
        check=False,
        timeout=10,
    )
    assert diagnostic in result.stderr
    recorded = _calls(calls)
    discoveries = [call for call in recorded if "-showdestinations" in call]
    assert len(discoveries) == attempts
    assert all(call == discoveries[0] for call in discoveries)
    assert recorded[-1][2:] == ["simctl", "delete", PHONE]
    tests = [call for call in recorded if "test" in call]
    if failure in {"cold-timeout", "timeout-then-ineligible"}:
        assert result.returncode == 0
        assert len(tests) == 1
        assert f"platform=iOS Simulator,id={PHONE}" in tests[0]
    else:
        assert result.returncode == 1
        assert not tests
        assert recorded[-3][2:] == ["simctl", "list", "runtimes"]
        assert (
            "Scheme unavailable"
            if failure == "discovery-error"
            else "Waiting for CoreSimulator"
        ) in result.stderr


@pytest.mark.parametrize("lane", ["shard-1", "shard-2"])
@pytest.mark.parametrize(
    "failure",
    [
        "boot",
        "bootstatus",
        "app-zero",
        "app-partial",
        "app-skip",
        "app-extra",
        "app-missing",
        "app-failure",
    ],
)
def test_shard_failure_is_fatal_and_only_deletes_its_own_device(
    tools: tuple[Mapping[str, str], Path],
    lane: str,
    failure: str,
) -> None:
    environment, calls = tools
    result = subprocess.run(
        ["/bin/bash", str(RUNNER), "native-builds", "native", lane],
        env={**environment, "FAIL_ON": failure},
        check=False,
        timeout=10,
    )
    assert result.returncode == {"app-failure": 27}.get(failure, 1)
    recorded = _calls(calls)
    assert recorded[-1][2:] == ["simctl", "delete", PHONE]
    if failure in {"boot", "bootstatus"}:
        assert any("-showdestinations" in call for call in recorded)
        assert not any("test" in call for call in recorded)


@pytest.mark.parametrize(
    ("lane", "failure"),
    [
        ("shard-3", ""),
        ("swift", "swift-missing"),
        ("swift", "missing-core-case"),
        ("swift", "swift-no-export"),
    ],
)
def test_unknown_shard_or_missing_swiftpm_output_fails(
    tools: tuple[Mapping[str, str], Path],
    lane: str,
    failure: str,
) -> None:
    environment, _ = tools
    result = subprocess.run(
        ["/bin/bash", str(RUNNER), "native-builds", "full", lane],
        env={**environment, "FAIL_ON": failure},
        check=False,
        timeout=10,
    )
    assert result.returncode == (1 if lane == "swift" else 2)


@pytest.mark.parametrize("flavor", ["shipping", "qa"])
@pytest.mark.parametrize("platform", ["simulator", "device"])
def test_hosted_app_build_runs_one_unsigned_configuration(
    tools: tuple[Mapping[str, str], Path],
    flavor: str,
    platform: str,
) -> None:
    environment, calls = tools
    _ = subprocess.run(
        ["/bin/bash", str(RUNNER), "native-builds", "native", f"{flavor}-{platform}"],
        env=environment,
        check=True,
        timeout=10,
    )
    _, build = _calls(calls)
    assert build[0] == "xcodebuild"
    assert build[-1] == "build"
    assert build[build.index("-target") + 1] == (
        "HealthBridgeCompanion"
        if flavor == "shipping"
        else "HealthBridgeCompanionPublicDocumentsQA"
    )
    assert build[build.index("-sdk") + 1] == (
        "iphonesimulator" if platform == "simulator" else "iphoneos"
    )
    assert build[build.index("-configuration") + 1] == "Debug"
    assert "CODE_SIGNING_ALLOWED=NO" in build
    assert "CODE_SIGNING_REQUIRED=NO" in build
    if flavor == "shipping":
        assert (
            "ARCHS=arm64 x86_64" if platform == "simulator" else "ARCHS=arm64"
        ) in build


def test_ordinary_ios_builds_only_the_shipping_device_app(
    tools: tuple[Mapping[str, str], Path],
) -> None:
    environment, calls = tools
    _ = subprocess.run(
        ["/bin/bash", str(RUNNER), "native-builds", "native"],
        env=environment,
        check=True,
        timeout=10,
    )
    commands = _calls(calls)
    builds = [call for call in commands if call[0] == "xcodebuild" and "build" in call]
    assert len(builds) == 1
    assert builds[0][builds[0].index("-target") + 1] == "HealthBridgeCompanion"
    assert builds[0][builds[0].index("-sdk") + 1] == "iphoneos"
    assert any(call[0] == "swift" and call[2] == "test" for call in commands)
    [app] = [call for call in commands if call[0] == "xcodebuild" and "test" in call]
    assert app[app.index("-scheme") + 1] == "HealthBridgeCompanion"
    assert app[app.index("-destination") + 1] == "platform=iOS Simulator,id=phone"
    assert (
        "OTHER_SWIFT_FLAGS=$(inherited) -D HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST" in app
    )
    assert "CODE_SIGNING_ALLOWED=NO" in app
    assert "CODE_SIGNING_REQUIRED=NO" in app
    assert app[app.index("-parallel-testing-enabled") + 1] == "NO"
    assert [arg for arg in app if arg.startswith("-only-testing:")] == [
        "-only-testing:HealthBridgeCompanionAppTests"
    ]
    assert not any(arg.startswith("-skip-testing:") for arg in app)


@pytest.mark.parametrize(
    "failure",
    [
        "no-phone",
        "app-zero",
        "app-skip",
        "app-missing",
        "app-missing-count",
        "app-failure",
    ],
)
def test_all_app_checks_fail_closed(
    tools: tuple[Mapping[str, str], Path], failure: str
) -> None:
    environment, _ = tools
    result = subprocess.run(
        ["/bin/bash", str(RUNNER), "native-builds", "combined"],
        env={**environment, "FAIL_ON": failure},
        capture_output=True,
        text=True,
        check=False,
        timeout=10,
    )
    assert result.returncode == (27 if failure == "app-failure" else 1)
    if failure == "app-missing-count":
        assert (
            "Missing or incomplete CompanionConnectionPresentationAppTests"
            in result.stderr
        )


def test_native_build_failure_cannot_become_success(
    tools: tuple[Mapping[str, str], Path],
) -> None:
    # Given: the first iOS configuration fails after the helper gates succeed.
    environment, calls = tools
    # When: the CI-facing native-build command runs.
    result = subprocess.run(
        ["/bin/bash", str(RUNNER), "native-builds", "full"],
        env={**environment, "FAIL_ON": "xcodebuild"},
        check=False,
        capture_output=True,
        text=True,
        timeout=10,
    )
    # Then: it stops with the compiler's nonzero status, not a later successful build.
    assert result.returncode == 23
    builds = [
        call
        for call in _calls(calls)
        if call[0] == "xcodebuild" and "-target" in call and "macosx" not in call
    ]
    assert len(builds) == 1
    assert builds[0][builds[0].index("-target") + 1] == "HealthBridgeCompanion"
    assert builds[0][builds[0].index("-sdk") + 1] == "iphonesimulator"


@pytest.mark.parametrize(
    "route", [("native", "helper"), ("native-builds", "full"), ("full",)]
)
def test_helper_gate_executes_fresh_binary_and_retains_identity(
    tools: tuple[Mapping[str, str], Path], route: tuple[str, ...]
) -> None:
    # Given: compiler/build recorders produce runnable artifacts at the requested paths.
    environment, calls = tools
    helper = Path(environment["CHECKS_OUTPUT_DIR"]) / "helper"
    helper.mkdir(parents=True)
    (helper / "stale").touch()
    # When: a native-capable route runs the real orchestration.
    result = subprocess.run(
        ["/bin/bash", str(RUNNER), *route],
        env=environment,
        check=False,
        capture_output=True,
        text=True,
        timeout=30,
    )
    # Then: the new host actually ran and receipts identify those fresh artifacts.
    assert result.returncode == 0, result.stdout + result.stderr
    assert not (helper / "stale").exists()
    assert any(call[:2] == ["native-tests", str(ROOT)] for call in _calls(calls))
    binary = helper / "native-tests"
    app = helper / "build/HealthBridgeMailboxAckPublisher.app/Contents/MacOS"
    assert (app / "HealthBridgeMailboxAckPublisher").is_file()
    assert (helper / "sources-before.sha256").read_bytes() == (
        helper / "sources-after.sha256"
    ).read_bytes()
    digest = hashlib.sha256(binary.read_bytes()).hexdigest()
    assert digest in (helper / "native-tests-before.sha256").read_text()
    assert digest in (helper / "native-tests-after.sha256").read_text()
    assert (helper / "test.log").read_text() == "CASES=3 PASSED=3 FAILED=0 SKIPPED=0\n"
    receipt = (helper / "commands.log").read_text()
    assert f"argv: {binary}" in receipt
    assert "exit: 0" in receipt
    assert (helper / "app.sha256").is_file()
    assert (helper / "architectures.log").read_text().splitlines() == ["arm64", "arm64"]


@pytest.mark.parametrize(
    ("failure", "exit_code"),
    [
        ("compile", 25),
        ("native-tests", 24),
        ("helper-build", 26),
        ("missing-binary", 1),
        ("missing-summary", 1),
        ("zero-cases", 1),
        ("skipped", 1),
        ("failed-cases", 1),
        ("missing-app", 1),
    ],
)
def test_helper_gate_rejects_missing_artifacts_and_failed_work(
    tools: tuple[Mapping[str, str], Path], failure: str, exit_code: int
) -> None:
    # Given: one actual subprocess or required artifact violates the native gate.
    environment, calls = tools
    # When: the CI-facing route executes the selected failure.
    result = subprocess.run(
        ["/bin/bash", str(RUNNER), "native-builds", "full"],
        env={**environment, "FAIL_ON": failure},
        check=False,
        capture_output=True,
        text=True,
        timeout=10,
    )
    # Then: failures stop the gate before any iOS build can mask them.
    assert result.returncode == exit_code, result.stdout + result.stderr
    assert not any("iphonesimulator" in call for call in _calls(calls))
    if exit_code > 1:
        receipt = Path(environment["CHECKS_OUTPUT_DIR"]) / "helper/commands.log"
        assert receipt.read_text().endswith(f"exit: {exit_code}\n")


@pytest.mark.parametrize("fail_on", ["", "pytest"])
def test_local_checks_isolate_python_without_replacing_native_home(
    tools: tuple[Mapping[str, str], Path], tmp_path: Path, fail_on: str
) -> None:
    # Given: local checks need file isolation and the caller's native login context.
    environment, _ = tools
    original_home = tmp_path / "original-home"
    scratch = tmp_path / "scratch"
    original_home.mkdir()
    scratch.mkdir()
    # When: actual local orchestration runs a full selection with recorded executables.
    result = subprocess.run(
        ["/bin/bash", str(RUNNER), "local", "HEAD"],
        env={
            **environment,
            "HOME": str(original_home),
            "TMPDIR": str(scratch),
            "FAKE_SCOPE": "full",
            "FAIL_ON": fail_on,
        },
        check=False,
        capture_output=True,
        text=True,
        timeout=30,
    )
    # Then: Python is private, native keeps its login context, and scratch is removed.
    assert result.returncode == (23 if fail_on else 0), result.stdout + result.stderr
    records = _calls(Path(environment["CHECK_ENVS"]))
    python = [
        row for row in records if row[0] == "uv" and row[3:4] in (["run"], ["build"])
    ]
    native = [row for row in records if row[0] in {"swift", "xcodebuild"}]
    assert python
    assert all(row[1] != str(original_home) for row in python)
    if fail_on:
        assert not native
    else:
        assert native
        assert all(row[1] == str(original_home) for row in native)
    assert all(not Path(row[2]).exists() for row in (*python, *native))
