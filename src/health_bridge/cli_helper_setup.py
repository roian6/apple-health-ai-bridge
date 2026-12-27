"""Selected Mac setup only. The publication helper owns its storage probe."""

import os
import sys
from dataclasses import dataclass
from pathlib import Path

from health_bridge import __version__
from health_bridge.cli_installation import config_directory, home_directory
from health_bridge.cli_tailscale import fingerprint
from health_bridge.cli_ui_protocol import HelperCheck, HelperInstall
from health_bridge.mailbox import helper_lifecycle as lifecycle
from health_bridge.mailbox.helper_distribution_contract import HelperReleaseManifest
from health_bridge.mailbox.native_ack_publication import (
    NativePairingPublicationError,
    NativePairingPublicationErrorCode,
    default_native_ack_publisher,
)


@dataclass(frozen=True, slots=True)
class Check:
    state: str
    message: str
    snapshot: str = ""


def supported() -> bool:
    return sys.platform == "darwin"


def _packet(folder: str) -> tuple[Path, Path]:
    directory = Path(folder).expanduser()
    if (
        not directory.is_absolute()
        or not folder.isprintable()
        or directory.resolve(strict=True) != directory
        or not directory.is_dir()
    ):
        raise ValueError
    name = f"{lifecycle.HELPER_COMPONENT}-{__version__}"
    return directory / f"{name}.zip", directory / f"{name}.manifest.json"


def _local(inputs: HelperCheck, home: Path) -> Check:
    if not inputs.folder:
        return Check(
            "missing",
            f"Choose the verified Receiver {__version__} release folder.",
        )
    archive, manifest = _packet(inputs.folder)
    packet = lifecycle.validate_general_distribution_helper_release(
        archive, manifest, expected_version=__version__
    )
    if (
        packet.release.tag != f"receiver-v{__version__}"
        or packet.distribution_identity is None
    ):
        raise ValueError
    scope = fingerprint(
        str(home),
        os.getuid(),
        str(config_directory()),
        str(archive),
        packet.model_dump(mode="json"),
    )
    if not isinstance(inputs, HelperInstall):
        return Check(
            "consent",
            f"Install the signed Mailbox helper {__version__} for this Mac user?",
            scope,
        )
    if not inputs.confirmed or scope != inputs.snapshot:
        return Check(
            "declined", "Helper installation was not confirmed for this packet."
        )
    lifecycle.verify_local_packet(archive, manifest, packet)
    _ = lifecycle.install_helper(archive, manifest, home=home, expected_manifest=packet)
    return helper(HelperCheck())


def verified_helper() -> HelperReleaseManifest:
    if not supported():
        raise ValueError
    home = home_directory()
    manifest = lifecycle.installed_manifest(home)
    if (
        manifest.bundle.version != __version__
        or manifest.distribution_identity is None
        or manifest.release.tag != f"receiver-v{__version__}"
        or lifecycle.read_helper_status(home=home).code
        != lifecycle.HelperStatusCode.READY
        or lifecycle.installed_manifest(home) != manifest
    ):
        raise ValueError
    default_native_ack_publisher().probe_protocol_storage()
    return manifest


def helper(inputs: HelperCheck) -> Check:
    if not supported():
        return Check("unsupported", "Cloud sync requires a Mac.")
    if isinstance(inputs, HelperInstall) and not inputs.confirmed:
        return Check("declined", "Helper installation declined.")
    try:
        return _check(inputs)
    except NativePairingPublicationError as exc:
        return _failure(exc)
    except (BlockingIOError, TimeoutError):
        return Check("busy", "The helper is busy. Wait a moment and retry.")
    except (lifecycle.HelperError, OSError, ValueError, RuntimeError):
        return Check(
            "incompatible",
            f"Use the signed, notarized Receiver {__version__} helper packet.",
        )


def _check(inputs: HelperCheck) -> Check:
    home = home_directory()
    status = lifecycle.read_helper_status(home=home)
    if status.code == lifecycle.HelperStatusCode.NOT_INSTALLED:
        return _local(inputs, home)
    if (
        status.code != lifecycle.HelperStatusCode.FOREIGN_HELPER
        and lifecycle.installed_manifest(home).bundle.version == "1.2.0"
    ):
        return Check(
            "obsolete",
            "Helper 1.2.0 uses the old file handoff. Use the matching signed release.",
        )
    if status.code != lifecycle.HelperStatusCode.READY:
        raise ValueError
    _ = verified_helper()
    return Check("ready", "Mailbox helper and storage check passed.")


def _failure(exc: NativePairingPublicationError) -> Check:
    if exc.code == NativePairingPublicationErrorCode.ACCESS_DENIED:
        return Check(
            "denied",
            "Helper storage access denied. Check Mailbox access and retry.",
        )
    if exc.code == NativePairingPublicationErrorCode.UPGRADE_REQUIRED:
        return Check(
            "incompatible",
            "This helper lacks the current protocol. Use the matching release.",
        )
    return Check(
        "unavailable",
        "The helper did not complete its storage check. Retry when available.",
    )
