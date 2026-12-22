from __future__ import annotations

import re
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from typing import TYPE_CHECKING, Final, TypeAlias, cast

if TYPE_CHECKING:
    from collections.abc import Callable

REPO: Final = "roian6/apple-health-ai-bridge"
LIMIT: Final = 20
NATIVE_WORKERS: Final = {
    "Simulator App Tests — Shard 1": {"Run simulator app tests shard 1"},
    "Simulator App Tests — Shard 2": {"Run simulator app tests shard 2"},
    "SwiftPM Core + macOS Helper + Darwin Python + SwiftLint": {
        "Analyze production Swift with pinned SwiftLint",
        "Set up uv for Darwin tests",
        "Run Darwin storage and importer tests",
        "Test and build unsigned macOS helper",
        "Run Swift package tests",
    },
    "Unsigned Shipping & QA App Builds": {
        "Build unsigned iPhone simulator app",
        "Build unsigned generic iPhone app",
        "Build unsigned QA simulator app",
        "Build unsigned QA generic iPhone app",
    },
}

Row: TypeAlias = dict[str, object]
Reader: TypeAlias = "Callable[[str], object]"


class EvidenceError(ValueError):
    pass


def require(condition: bool) -> None:
    if not condition:
        raise EvidenceError


def obj(value: object) -> Row:
    if not isinstance(value, dict):
        raise EvidenceError
    return cast("Row", value)


def rows(value: object) -> list[Row]:
    if not isinstance(value, list):
        raise EvidenceError
    return [obj(item) for item in cast("list[object]", value)]


def integer(value: object) -> int:
    if type(value) is not int or value < 1:
        raise EvidenceError
    return value


def sha(value: object) -> str:
    if not isinstance(value, str) or not re.fullmatch("[0-9a-f]{40}", value):
        raise EvidenceError
    return value


def one(items: list[Row]) -> Row:
    if len(items) != 1:
        raise EvidenceError
    return items[0]


def require_full_push(steps: object, ref: str, commit: str, attempt: int) -> None:
    """Bind release qualification to one successful, full CI gate marker."""
    markers = [s for s in rows(steps) if str(s.get("name")).startswith("CI-v1 ")]
    marker = one(markers)
    require(
        complete(marker)
        and marker["name"] == f"CI-v1 {ref} {commit} full {attempt} release"
    )


def collection(value: object, key: str) -> list[Row]:
    page = obj(value)
    items = rows(page[key])
    require(len(items) == page["total_count"] and 0 < len(items) <= LIMIT)
    return items


def complete(item: Row, result: str = "success") -> bool:
    return item.get("status") == "completed" and item.get("conclusion") == result


@dataclass(frozen=True)
class SourceRun:
    workflow: str
    event: str
    head: str
    branch: str

    def latest(self, read: Reader) -> Row:
        workflow = obj(read(f"/actions/workflows/{self.workflow}.yml"))
        path = f".github/workflows/{self.workflow}.yml"
        require(workflow["state"] == "active" and workflow["path"] == path)
        route = f"/actions/workflows/{self.workflow}.yml/runs"
        runs = collection(
            read(f"{route}?event={self.event}&head_sha={self.head}&per_page={LIMIT}"),
            "workflow_runs",
        )
        require(len({integer(item["run_number"]) for item in runs}) == len(runs))
        latest = max(runs, key=lambda item: integer(item["run_number"]))
        run = obj(read(f"/actions/runs/{integer(latest['id'])}"))
        require(
            all(run[key] == latest[key] for key in ("id", "run_number", "run_attempt"))
        )
        require(complete(run))
        age = datetime.now(UTC) - datetime.fromisoformat(str(run["created_at"]))
        require(timedelta() <= age <= timedelta(days=7))
        require(
            run["event"] == self.event
            and run["head_sha"] == self.head
            and run["head_branch"] == self.branch
            and run["path"] == path
            and integer(run["workflow_id"]) == integer(workflow["id"])
            and obj(run["repository"])["full_name"] == REPO
            and obj(run["head_repository"])["full_name"] == REPO
        )
        return run


@dataclass(frozen=True)
class Attempt:
    run: Row
    jobs: list[Row]

    @classmethod
    def load(cls, read: Reader, source: SourceRun) -> Attempt:
        run = source.latest(read)
        run_id, number = integer(run["id"]), integer(run["run_attempt"])
        jobs = collection(
            read(f"/actions/runs/{run_id}/attempts/{number}/jobs?per_page={LIMIT}"),
            "jobs",
        )
        require(
            all(
                job["run_id"] == run_id
                and job["head_sha"] == source.head
                and job.get("run_attempt", number) == number
                for job in jobs
            )
        )
        return cls(run, jobs)

    @property
    def link(self) -> str:
        return f"https://github.com/{REPO}/actions/runs/{self.run['id']}/attempts/{self.run['run_attempt']}"

    def steps(self, name: str, *, skipped: bool = False) -> list[str]:
        job = one([item for item in self.jobs if item["name"] == name])
        require(complete(job, "skipped" if skipped else "success"))
        if skipped:
            require(
                all(complete(step, "skipped") for step in rows(job.get("steps", [])))
            )
            return []
        steps = rows(job["steps"])
        require(len({str(step["name"]) for step in steps}) == len(steps))
        require(all(complete(step) or complete(step, "skipped") for step in steps))
        return [str(step["name"]) for step in steps if complete(step)]

    def candidate(self, ref: str, mode: str, policy: str) -> str:
        prefix = f"CI-v1 {ref} "
        suffix = f" {self.run['run_attempt']} {policy}"
        native = self.run["path"] == ".github/workflows/ios.yml"
        scope = self.steps("Select native checks" if native else "Select Python checks")
        require("Classify changed files" in scope)
        gate = (
            "Swift tests and unsigned app builds"
            if native
            else "Python quality and package checks"
        )
        verdict = self.steps(gate)
        require("Verify required result" in verdict)
        if self.run["event"] == "push":
            job = one([item for item in self.jobs if item["name"] == gate])
            require_full_push(
                job["steps"],
                ref,
                sha(self.run["head_sha"]),
                integer(self.run["run_attempt"]),
            )
        names = [s for s in verdict if s.startswith(prefix) and s.endswith(suffix)]
        require(len(names) == 1)
        candidate_sha, declared = names[0][len(prefix) : -len(suffix)].split()
        candidate = sha(candidate_sha)
        require(declared in {mode, "full"})
        mode = declared
        worker_source = f"Source-v1 {candidate} {self.run['run_attempt']}"
        if native:
            skip = mode in {"catalog", "maintenance", "python"}
            for name, required in NATIVE_WORKERS.items():
                steps = self.steps(name, skipped=skip)
                if not skip:
                    require({worker_source, *required} <= set(steps))
        else:
            require("Verify fuzz result" in verdict)
            require(
                {
                    worker_source,
                    "Scan Git history for credentials",
                    "Run selected Python checks",
                }
                <= set(self.steps("Run Python quality and package checks"))
            )
            fuzz = mode in {"full", "combined", "python"}
            steps = self.steps("Coverage-guided input fuzzing", skipped=not fuzz)
            if fuzz:
                require(
                    {worker_source, "Replay synthetic seeds and run mutation campaigns"}
                    <= set(steps)
                )
        return candidate
