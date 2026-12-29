# ruff: noqa: INP001
"""Render the tap from a verified Receiver wheel, PyPI record and release sources."""

import argparse
import hashlib
import sys
import tomllib
from dataclasses import dataclass
from pathlib import Path
from string import Template
from textwrap import indent
from typing import Literal
from zipfile import BadZipFile, ZipFile

from packaging.markers import Marker
from packaging.requirements import Requirement
from packaging.tags import Tag, compatible_tags, cpython_tags
from packaging.utils import canonicalize_name, parse_wheel_filename
from packaging.version import Version
from pydantic import BaseModel, Field, TypeAdapter

PYTHON = (3, 13)
MAC = ("macosx_11_0_arm64", "macosx_11_0_universal2")
ARM = ("manylinux_2_17_aarch64", "manylinux2014_aarch64")
INTEL = ("manylinux_2_17_x86_64", "manylinux2014_x86_64")


class Identity(BaseModel):
    name: Literal["apple-health-ai-bridge"]
    version: str = Field(pattern=r"^[0-9]+\.[0-9]+\.[0-9]+$")


class Project(Identity):
    dependencies: tuple[str, ...]


class File(BaseModel):
    filename: str
    url: str
    digests: dict[str, str]
    yanked: bool


class Release(BaseModel):
    info: Identity
    urls: tuple[File, ...]


class Bundle(BaseModel):
    version: str
    files: dict[str, str]


class Wheel(BaseModel, frozen=True):
    url: str = Field(
        pattern=r"^https://files\.pythonhosted\.org/packages/[a-f0-9/]+/[a-zA-Z0-9_.+-]+\.whl$"
    )
    hash: str = Field(pattern=r"^sha256:[a-f0-9]{64}$")

    @property
    def filename(self) -> str:
        return self.url.rsplit("/", 1)[1]

    def source(self) -> str:
        return f'url "{self.url}", using: :nounzip\nsha256 "{self.hash[7:]}"'


class Dependency(BaseModel):
    name: str
    marker: str = ""
    extra: tuple[str, ...] = ()


class Package(BaseModel):
    name: str
    version: str
    dependencies: tuple[Dependency, ...] = ()
    wheels: tuple[Wheel, ...] = ()


def release_wheel(project: Project, release: Release, path: Path) -> Wheel:
    filename = f"apple_health_ai_bridge-{project.version}-py3-none-any.whl"
    files = [f for f in release.urls if f.filename == filename and not f.yanked]
    if (
        release.info.version != project.version
        or path.name != filename
        or len(files) != 1
    ):
        msg = f"Expected one matching, unyanked PyPI wheel for {filename}"
        raise ValueError(msg)
    file = files[0]
    wheel = Wheel(url=file.url, hash="sha256:" + file.digests["sha256"])
    with path.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
        if wheel.filename != filename or wheel.hash != "sha256:" + digest:
            msg = "PyPI URL or SHA-256 differs from the verified release wheel"
            raise ValueError(msg)
        with ZipFile(stream) as archive:
            check_bundle(archive, project.version)
    return wheel


def check_bundle(archive: ZipFile, version: str) -> None:
    root = "health_bridge/_clack/"
    bundle = Bundle.model_validate_json(archive.read(root + "manifest.json"))
    if bundle.version != version or "health-bridge.mjs" not in bundle.files:
        msg = "Missing or mismatched _clack bundle"
        raise ValueError(msg)
    for name, digest in bundle.files.items():
        if hashlib.sha256(archive.read(root + name)).hexdigest() != digest:
            msg = f"Invalid _clack digest for {name}"
            raise ValueError(msg)


@dataclass(frozen=True)
class Target:
    system: str
    machine: str
    platforms: tuple[str, ...]

    def matches(self, dependency: Dependency) -> bool:
        return not dependency.marker or Marker(dependency.marker).evaluate(
            {
                "implementation_name": "cpython",
                "implementation_version": "3.13.0",
                "os_name": "posix",
                "platform_machine": self.machine,
                "platform_python_implementation": "CPython",
                "platform_system": self.system,
                "platform_release": "",
                "platform_version": "",
                "python_version": "3.13",
                "python_full_version": "3.13.0",
                "sys_platform": self.system.lower(),
            }
        )

    def tags(self) -> list[Tag]:
        return [
            *cpython_tags(PYTHON, ["cp313"], self.platforms),
            *compatible_tags(PYTHON, "cp313", self.platforms),
        ]


def select_wheel(package: Package, tags: list[Tag]) -> Wheel:
    candidates: dict[Tag, list[Wheel]] = {}
    for wheel in package.wheels:
        name, version, _, supported = parse_wheel_filename(wheel.filename)
        if name != package.name or version != Version(package.version):
            msg = f"Wrong locked wheel for {package.name}: {wheel.filename}"
            raise ValueError(msg)
        for tag in supported:
            candidates.setdefault(tag, []).append(wheel)
    for tag in tags:
        if tag in candidates:
            if len(candidates[tag]) != 1:
                msg = f"Ambiguous {tag} wheel for {package.name}"
                raise ValueError(msg)
            return candidates[tag][0]
    msg = f"No locked {tags[0]} compatible wheel for {package.name}"
    raise ValueError(msg)


def resources(
    project: Project, packages: list[Package], target: Target
) -> dict[str, Wheel]:
    def locked(name: str) -> Package:
        matches = [pkg for pkg in packages if pkg.name == name]
        if len(matches) != 1:
            msg = f"Expected one locked package for {name}"
            raise ValueError(msg)
        return matches[0]

    root = locked(project.name)
    requirements = [Requirement(spec) for spec in project.dependencies]
    names = {canonicalize_name(req.name) for req in requirements}
    if root.version != project.version or names != {
        dep.name for dep in root.dependencies
    }:
        msg = "uv.lock does not match the Receiver version or dependencies"
        raise ValueError(msg)
    for req in requirements:
        if locked(canonicalize_name(req.name)).version not in req.specifier:
            msg = f"Locked package does not satisfy {req}"
            raise ValueError(msg)

    tags = target.tags()
    result: dict[str, Wheel] = {}
    pending = list(root.dependencies)
    while pending:
        dep = pending.pop()
        if not target.matches(dep):
            continue
        if dep.extra:
            msg = f"Review runtime extras for {dep.name}"
            raise ValueError(msg)
        if dep.name not in result:
            package = locked(dep.name)
            result[dep.name] = select_wheel(package, tags)
            pending.extend(package.dependencies)
    return result


def blocks(wheels: dict[str, Wheel]) -> str:
    return "\n\n".join(
        f'resource "{name}" do\n{indent(wheel.source(), "  ")}\nend'
        for name, wheel in sorted(wheels.items())
    )


def render(repo: Path, wheel: Path, pypi_json: Path) -> str:
    project = Project.model_validate(
        tomllib.loads((repo / "pyproject.toml").read_text())["project"]
    )
    lock = tomllib.loads((repo / "uv.lock").read_text())
    packages = TypeAdapter(list[Package]).validate_python(lock["package"])
    release = release_wheel(
        project, Release.model_validate_json(pypi_json.read_bytes()), wheel
    )
    mac, arm, intel = [
        resources(project, packages, target)
        for target in (
            Target("Darwin", "arm64", MAC),
            Target("Linux", "aarch64", ARM),
            Target("Linux", "x86_64", INTEL),
        )
    ]
    common = dict(mac.items() & arm.items() & intel.items())
    for name in common:
        for platform in (mac, arm, intel):
            del platform[name]
    template = Template(Path(__file__).with_name("health-bridge.rb.in").read_text())
    return template.substitute(
        version=project.version,
        release=indent(release.source(), "  "),
        mac=indent(blocks(mac), "    "),
        arm=indent(blocks(arm), "      "),
        intel=indent(blocks(intel), "      "),
        common=indent(blocks(common), "  "),
    )


class Arguments(BaseModel):
    repo: Path
    wheel: Path
    pypi_json: Path
    output: Path | None


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    _ = parser.add_argument("--repo", type=Path, default=Path.cwd())
    _ = parser.add_argument("--wheel", type=Path, required=True)
    _ = parser.add_argument("--pypi-json", type=Path, required=True)
    _ = parser.add_argument("--output", type=Path)
    args = Arguments.model_validate(parser.parse_args(), from_attributes=True)
    try:
        formula = render(args.repo, args.wheel, args.pypi_json)
        if args.output:
            _ = args.output.write_text(formula, encoding="utf-8", newline="\n")
        else:
            _ = sys.stdout.write(formula)
    except (BadZipFile, KeyError, OSError, ValueError) as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    main()
