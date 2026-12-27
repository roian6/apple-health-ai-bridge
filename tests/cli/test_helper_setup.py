from pathlib import Path
from unittest.mock import Mock

import pytest

from health_bridge import __version__
from health_bridge import cli_helper_setup as setup
from health_bridge.cli_ui_protocol import HelperCheck, HelperInstall
from health_bridge.mailbox import helper_lifecycle as lifecycle
from tests.cli.test_native_pairing_cli import ipc_publisher
from tests.mailbox.test_helper_lifecycle import (
    _release,  # pyright: ignore[reportPrivateUsage] - reuse synthetic zip fixture
)


@pytest.fixture
def mac(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    tmp_path.chmod(0o700)
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.delenv("XDG_CONFIG_HOME", raising=False)
    monkeypatch.setattr(setup, "supported", lambda: True)
    monkeypatch.setattr(lifecycle, "require_approved_helper_distribution", Mock())
    monkeypatch.setattr(
        lifecycle,
        "read_helper_status",
        Mock(
            return_value=lifecycle.HelperResult(
                code=lifecycle.HelperStatusCode.NOT_INSTALLED
            )
        ),
    )
    return tmp_path


def test_explicit_packet(mac: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    verify = Mock()
    install = Mock()
    monkeypatch.setattr(lifecycle, "verify_local_packet", verify)
    monkeypatch.setattr(lifecycle, "install_helper", install)
    assert setup.helper(HelperCheck()).state == "missing"
    archive, manifest = _release(mac)
    plan = setup.helper(HelperCheck(folder=str(mac)))
    assert plan.state == "consent"
    request = HelperInstall(folder=str(mac), snapshot=plan.snapshot, confirmed=False)
    assert setup.helper(request).state == "declined"
    yes = request.model_copy(update={"confirmed": True})
    assert (
        setup.helper(yes.model_copy(update={"snapshot": "f" * 64})).state == "declined"
    )
    verify.assert_not_called()
    install.assert_not_called()
    verify.side_effect = ValueError
    assert setup.helper(yes).state == "incompatible"
    install.assert_not_called()
    verify.side_effect = None
    assert setup.helper(yes).state == "missing"
    install.assert_called_once()
    assert install.call_args.args == (archive, manifest)
    _ = archive.write_bytes(b"changed")
    assert setup.helper(yes).state == "incompatible"
    install.assert_called_once()


@pytest.mark.parametrize(
    ("failure", "state"),
    [
        (None, "ready"),
        ("access", "denied"),
        ("busy", "busy"),
        ("old", "obsolete"),
        ("protocol", "incompatible"),
        ("drift", "incompatible"),
    ],
)
def test_ipc_only(
    mac: Path, monkeypatch: pytest.MonkeyPatch, failure: str | None, state: str
) -> None:
    version = {"old": "1.2.0", "drift": "0.0.0"}.get(failure or "", __version__)
    packet = Mock(
        bundle=Mock(version=version), release=Mock(tag=f"receiver-v{__version__}")
    )
    monkeypatch.setattr(
        lifecycle,
        "read_helper_status",
        Mock(
            return_value=lifecycle.HelperResult(code=lifecycle.HelperStatusCode.READY)
        ),
    )
    monkeypatch.setattr(lifecycle, "installed_manifest", Mock(return_value=packet))
    failure_code = {"access": "storage_access_denied", "protocol": "upgrade"}.get(
        failure or ""
    )
    publisher, operations = ipc_publisher(mac, monkeypatch, failure=failure_code)
    if failure == "busy":
        monkeypatch.setattr(
            publisher, "probe_protocol_storage", Mock(side_effect=BlockingIOError)
        )
    monkeypatch.setattr(
        setup, "default_native_ack_publisher", Mock(return_value=publisher)
    )
    result = setup.helper(HelperCheck())
    assert result.state == state
    assert "TCC" not in result.message
    assert str(mac) not in result.message
    if failure in {"old", "drift", "busy"}:
        assert not operations
    elif failure == "protocol":
        assert operations == ["discovery"]
    else:
        assert operations == ["discovery", "storage_probe"]
    assert list(mac.iterdir()) == [mac / "synthetic-helper"]
