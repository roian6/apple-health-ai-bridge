from __future__ import annotations

import base64
import hashlib
import json
import subprocess
import sys
import zipfile
from typing import TYPE_CHECKING

import pytest
from pydantic import JsonValue, TypeAdapter

from tests.guardrails.release_policy_fixtures import (
    REPOSITORY,
    TAG,
    obj,
    policy_document,
    release_graph,
)
from tests.guardrails.release_version_fixtures import ROOT, git_output
from tests.guardrails.test_release_candidate import (
    SignedCandidate,
    download,
    download_release,
    freeze_candidate,
    prepare,
    sign_candidate,
)
from tests.guardrails.test_release_maintenance_policy import publish_policy

if TYPE_CHECKING:
    from pathlib import Path

    from tests.guardrails.test_release_candidate import CandidateFactory


@pytest.fixture(scope="module")
def packet_template(tmp_path_factory: pytest.TempPathFactory) -> CandidateFactory:
    root = tmp_path_factory.mktemp("packet")
    with pytest.MonkeyPatch.context() as patch:
        signed = sign_candidate(release_graph(root, patch))
        return freeze_candidate(build_packet(root, signed))


@pytest.fixture
def candidate_packet(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, packet_template: CandidateFactory
) -> SignedCandidate:
    return packet_template(tmp_path, monkeypatch)


def build_packet(
    tmp_path: Path,
    signed: SignedCandidate,
) -> SignedCandidate:
    graph = signed.graph
    prepared = prepare(signed)
    assert prepared.returncode == 0, prepared.stderr
    core = tmp_path / "core"
    core.mkdir()
    for name in (
        "apple_health_ai_bridge-1.1.4-py3-none-any.whl",
        "apple_health_ai_bridge-1.1.4.tar.gz",
    ):
        _ = (core / name).write_bytes(b"synthetic package transport only")
    manifest = subprocess.run(
        [
            sys.executable,
            str(ROOT / "scripts/release_tools.py"),
            "manifest",
            "--candidate",
            "--repo",
            str(graph.repo),
            "--dist-dir",
            str(core),
            "--tag",
            TAG,
            "--tag-object",
            graph.tag_object,
            "--commit",
            graph.target,
            "--tree",
            git_output(graph.repo, "rev-parse", "HEAD^{tree}"),
            "--output",
            str(core / "release-metadata.json"),
        ],
        env=signed.environment,
        capture_output=True,
        text=True,
        check=False,
    )
    assert manifest.returncode == 0, manifest.stderr
    payload = graph.read()
    subjects: list[JsonValue] = [
        {
            "name": path.name,
            "digest": {"sha256": hashlib.sha256(path.read_bytes()).hexdigest()},
        }
        for path in sorted(core.iterdir())
    ]
    payload["verify"] = [
        {
            "verificationResult": {
                "statement": {
                    "_type": "https://in-toto.io/Statement/v1",
                    "predicateType": "https://slsa.dev/provenance/v1",
                    "subject": subjects,
                    "predicate": {
                        "runDetails": {
                            "metadata": {
                                "invocationId": f"https://github.com/{REPOSITORY}/actions/runs/1234/attempts/2"
                            }
                        }
                    },
                }
            }
        }
    ]
    graph.write(payload)
    _ = (core / "receiver-build-provenance.intoto.jsonl").write_text(
        "synthetic native transport fixture\n"
    )
    sealed = tmp_path / "sealed.json"
    seal = subprocess.run(
        [
            sys.executable,
            str(ROOT / "scripts/release_candidate.py"),
            "--phase",
            "seal",
            "--repo",
            str(graph.repo),
            "--record",
            str(tmp_path / "candidate.json"),
            "--dist-dir",
            str(core),
            "--output",
            str(sealed),
        ],
        env=signed.environment,
        capture_output=True,
        text=True,
        check=False,
    )
    assert seal.returncode == 0, seal.stderr
    archive = tmp_path / "candidate.zip"
    with zipfile.ZipFile(archive, "w") as bundle:
        for path in core.iterdir():
            bundle.write(path, path.name)
        bundle.write(sealed, "candidate.json")
    prefix = f"/repos/{REPOSITORY}"
    payload[prefix + "/actions/runs/1234/attempts/2"] = {
        "id": 1234,
        "run_attempt": 2,
        "head_sha": graph.target,
        "head_branch": "main",
        "event": "workflow_dispatch",
        "path": ".github/workflows/release.yml",
        "status": "completed",
        "conclusion": "success",
        "repository": {"full_name": REPOSITORY},
    }
    payload[prefix + "/actions/runs/1234/artifacts?per_page=100&page=1"] = {
        "artifacts": [
            {
                "id": 456,
                "name": "candidate-1234-2",
                "expired": False,
                "workflow_run": {"head_sha": graph.target},
                "digest": "sha256:" + hashlib.sha256(archive.read_bytes()).hexdigest(),
            }
        ],
    }
    payload[prefix + "/actions/artifacts/456/zip"] = {
        "synthetic_binary": base64.b64encode(archive.read_bytes()).decode(),
    }
    graph.write(payload)
    return signed


@pytest.mark.parametrize("mode", ["local", "local-missing-ref", "draft", "published"])
def test_original_candidate_packet_round_trip(
    tmp_path: Path, candidate_packet: SignedCandidate, mode: str
) -> None:
    signed = candidate_packet
    graph = signed.graph
    sealed = tmp_path / "sealed.json"
    core = tmp_path / "core"
    payload = graph.read()
    local = mode.startswith("local")
    if mode == "local-missing-ref":
        _ = git_output(graph.repo, "tag", "-d", TAG)
    if not local:
        prefix = f"/repos/{REPOSITORY}"
        releases = payload[prefix + "/releases?per_page=100&page=1"]
        assert isinstance(releases, list)
        releases.append(download_release(graph, published=mode == "published"))
        ref = obj(obj(payload[prefix + f"/git/ref/tags/{TAG}"])["object"])
        original = obj(payload[prefix + f"/git/tags/{ref['sha']}"])
        ref["sha"] = graph.tag_object
        payload[prefix + f"/git/tags/{graph.tag_object}"] = original | {
            "sha": graph.tag_object
        }
        graph.write(payload)
    output = tmp_path / "downloaded.json"
    downloaded = tmp_path / "downloaded"
    environment = signed.environment
    if not local:
        environment = environment | {
            "GITHUB_ACTIONS": "true",
            "GITHUB_REF": f"refs/tags/{TAG}",
            "GITHUB_WORKFLOW_REF": (
                f"{REPOSITORY}/.github/workflows/publish-release.yml@refs/tags/{TAG}"
            ),
        }
    pins = (
        ("--local", "--tag-object", graph.tag_object)
        if local
        else ("--release-id", "17")
    )
    result = download(
        graph.repo, downloaded, output, "--tag", TAG, *pins, environment=environment
    )
    assert result.returncode == 0, result.stderr
    assert output.read_bytes() == sealed.read_bytes()
    assert {path.name: path.read_bytes() for path in downloaded.iterdir()} == {
        path.name: path.read_bytes() for path in core.iterdir()
    }
    checker = tmp_path / "receipt.py"
    _ = checker.write_text(f"""import sys
from pathlib import Path
sys.path.insert(0, {str(ROOT / "scripts")!r})
from release_candidate_model import CandidateRecord
from release_packet import verify_candidate_artifact_receipt
record = CandidateRecord.model_validate_json(Path(sys.argv[2]).read_bytes())
verify_candidate_artifact_receipt(Path(sys.argv[1]), record, 456)
""")
    verified = subprocess.run(
        [sys.executable, str(checker), str(graph.repo), str(output)],
        env=signed.environment,
        capture_output=True,
        text=True,
        check=False,
    )
    assert verified.returncode == 0, verified.stderr
    changed = TypeAdapter(dict[str, JsonValue]).validate_json(output.read_bytes())
    source = changed["source"]
    assert isinstance(source, dict)
    source["default_main_commit"] = "a" * 40
    _ = output.write_text(json.dumps(changed))
    rejected = subprocess.run(
        [sys.executable, str(checker), str(graph.repo), str(output)],
        env=signed.environment,
        capture_output=True,
        text=True,
        check=False,
    )
    assert rejected.returncode == 1
    assert "differs from immutable execution artifact" in rejected.stderr


@pytest.mark.parametrize("signature", ["invalid", "untrusted", "revoked", "trusted"])
def test_local_download_verifies_signer_before_artifacts(
    tmp_path: Path, candidate_packet: SignedCandidate, signature: str
) -> None:
    graph = candidate_packet.graph
    oid = graph.tag_object
    if signature == "invalid":
        raw = base64.b64decode(candidate_packet.encoded)
        changed = raw.replace(b"Synthetic signing test", b"Changed signing test")
        assert changed != raw
        oid = (
            subprocess.run(
                ["git", "hash-object", "-w", "-t", "tag", "--stdin"],
                cwd=graph.repo,
                input=changed,
                capture_output=True,
                check=True,
            )
            .stdout.decode()
            .strip()
        )
        _ = git_output(graph.repo, "tag", "-d", TAG)
    elif signature == "untrusted":
        other = tmp_path / "other-synthetic-key"
        _ = subprocess.run(
            ["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(other)],
            capture_output=True,
            check=True,
        )
        payload = graph.read()
        payload["/users/roian6/ssh_signing_keys?per_page=100"] = [
            {"key": " ".join(other.with_suffix(".pub").read_text().split()[:2])}
        ]
        graph.write(payload)
    elif signature == "revoked":
        policy = policy_document()
        policy["revoked_tag_objects"] = [oid]
        graph = publish_policy(graph, json.dumps(policy))
    calls_file = graph.transport.with_suffix(".calls")
    _ = calls_file.write_text("")
    refs = git_output(graph.repo, "show-ref")
    dist, output = tmp_path / "downloaded", tmp_path / "downloaded.json"
    result = download(
        graph.repo,
        dist,
        output,
        "--tag",
        TAG,
        "--local",
        "--tag-object",
        oid,
        environment=candidate_packet.environment,
    )
    calls = calls_file.read_text().splitlines()
    listing = f"/repos/{REPOSITORY}/actions/runs/1234/artifacts?per_page=100&page=1"
    archive = f"/repos/{REPOSITORY}/actions/artifacts/456/zip"
    assert git_output(graph.repo, "show-ref") == refs
    if signature == "trusted":
        assert result.returncode == 0, result.stderr
        assert calls.index("/users/roian6/ssh_signing_keys?per_page=100") < calls.index(
            listing
        )
        assert archive in calls
        assert output.is_file()
        assert dist.is_dir()
    else:
        assert result.returncode == 1
        assert listing not in calls
        assert archive not in calls
        if signature == "revoked":
            assert "revoked or retired" in result.stderr
        else:
            assert "/users/roian6/ssh_signing_keys?per_page=100" in calls
            assert "release git failed" in result.stderr
        assert not output.exists()
        assert not dist.exists()


@pytest.mark.parametrize(
    "wrong",
    ["tag", "commit", "tree", "helper_tree", "tag_object", "run_id", "run_attempt"],
)
def test_archive_identity_holds_before_extraction(
    tmp_path: Path, candidate_packet: SignedCandidate, wrong: str
) -> None:
    graph = candidate_packet.graph
    archive = tmp_path / "candidate.zip"
    modified = tmp_path / "modified.zip"
    with zipfile.ZipFile(archive) as source, zipfile.ZipFile(modified, "w") as target:
        record = TypeAdapter(dict[str, JsonValue]).validate_json(
            source.read("candidate.json")
        )
        if wrong in {"run_attempt", "run_id"}:
            record[wrong] = 3
        else:
            value = "receiver-v9.9.9" if wrong == "tag" else "9" * 40
            obj(record["identity"])[wrong] = value
            fields = {
                "tag": "source_tag",
                "commit": "source_commit",
                "tree": "source_tree",
                "tag_object": "tag_object",
            }
            if wrong in fields:
                obj(record["source"])[fields[wrong]] = value
        for name in source.namelist():
            target.writestr(
                name,
                json.dumps(record).encode()
                if name == "candidate.json"
                else source.read(name),
            )
    archive_bytes = modified.read_bytes()
    prefix = f"/repos/{REPOSITORY}"
    payload = graph.read()
    artifacts = obj(
        payload[prefix + "/actions/runs/1234/artifacts?per_page=100&page=1"]
    )["artifacts"]
    assert isinstance(artifacts, list)
    obj(artifacts[0])["digest"] = "sha256:" + hashlib.sha256(archive_bytes).hexdigest()
    payload[prefix + "/actions/artifacts/456/zip"] = {
        "synthetic_binary": base64.b64encode(archive_bytes).decode()
    }
    graph.write(payload)
    result = download(
        graph.repo,
        tmp_path / "dist",
        tmp_path / "result.json",
        "--local",
        "--tag",
        TAG,
        "--tag-object",
        graph.tag_object,
        environment=candidate_packet.environment,
    )
    assert result.returncode == 1, result.stderr
    assert (
        prefix + "/actions/artifacts/456/zip"
        in graph.transport.with_suffix(".calls").read_text().splitlines()
    )
    assert not (tmp_path / "dist").exists()
    assert not (tmp_path / "result.json").exists()
