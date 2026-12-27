import io
import json
import sys
from pathlib import Path
from typing import final

import pytest

from health_bridge.cli_setup_network import CommandOutput, local_command
from health_bridge.cli_tailscale import ServeState, discover, valid_approval_url
from health_bridge.cli_ui import exchange

HOST = "synthetic.demo.ts.net"
TARGET = "http://127.0.0.1:8765"
STATUS = {
    "BackendState": "Running",
    "Self": {"DNSName": HOST + ".", "ID": "synthetic"},
    "CurrentTailnet": {"MagicDNSEnabled": True},
    "CertDomains": [HOST],
}
LISTENER = {
    "TCP": {"8443": {"HTTPS": True}},
    "Web": {HOST + ":8443": {"Handlers": {"/": {"Proxy": TARGET}}}},
}
APPROVAL = "https://login.tailscale.com/admin/dns/synthetic-approval"

# Only the five named commands can succeed. Files are confined to tmp_path.
FAKE = r"""
import json,sys,time
from pathlib import Path
root=Path(__file__).parent
args=" ".join(sys.argv[1:])
with (root/"calls").open("a") as file:
    print(args,file=file)
for name,cmd in [("status","status --json"),("serve","serve status --json"),
                 ("catalog","serve get-config --all")]:
    if args==cmd:
        print((root/name).read_text())
        sys.exit()
if args not in ("serve --bg --https=8443 http://127.0.0.1:8765",
                "serve --https=8443 off"):
    sys.exit(9)
if (root/"fail").exists():
    stream=sys.stdout if (root/"stdout").exists() else sys.stderr
    print((root/"fail").read_text(),file=stream,flush=True)
    if (root/"wait").exists():
        time.sleep(15)
    sys.exit(1)
if (root/"ignore").exists(): sys.exit()
conf=json.loads((root/"serve").read_text())
for key,items in json.loads((root/"listener").read_text()).items():
    if args.endswith(" off"):
        for item in items: del conf[key][item]
        if not conf[key]: del conf[key]
    else:
        conf.setdefault(key,{}).update(items)
(root/"serve").write_text(json.dumps(conf))
"""


@final
class Fake:
    def __init__(self, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
        self.bin = tmp_path / "tools"
        self.bin.mkdir(mode=0o700)
        self.home = tmp_path / "home"
        self.home.mkdir(mode=0o700)
        monkeypatch.setattr(
            "health_bridge.cli_tailscale._MAC_CLI", self.bin / "missing"
        )
        self.exe = self.bin / "tailscale"
        _ = self.exe.write_text(f"#!{sys.executable} -I\n" + FAKE)
        self.exe.chmod(0o700)
        self.set("status", STATUS)
        self.set("serve", {})
        self.set("listener", LISTENER)
        self.set("catalog", {"version": "0.0.1"})
        monkeypatch.setenv("HOME", str(self.home))
        monkeypatch.delenv("XDG_CONFIG_HOME", raising=False)
        monkeypatch.setenv("PATH", str(self.bin))

    def set(self, name: str, data: object) -> None:
        _ = (self.bin / name).write_text(json.dumps(data))

    def calls(self) -> list[str]:
        path = self.bin / "calls"
        return path.read_text().splitlines() if path.exists() else []

    def writes(self) -> list[str]:
        return [call for call in self.calls() if "--https" in call]


def rpc(operation: str, **options: object) -> tuple[int, bytes]:
    data = {"schema_version": 1, "operation": operation, **options}
    return exchange(io.BytesIO(json.dumps(data).encode()))


@pytest.mark.parametrize(
    ("updates", "expected"),
    [
        ({"BackendState": "NeedsLogin"}, ServeState.SIGNED_OUT),
        ({"BackendState": "Stopped"}, ServeState.STOPPED),
        ({"CurrentTailnet": {"MagicDNSEnabled": False}}, ServeState.MAGICDNS_DISABLED),
        ({"Self": {"DNSName": ""}}, ServeState.MAGICDNS_DISABLED),
        ({"Self": {"DNSName": "bad\nname.ts.net."}}, ServeState.UNSUPPORTED),
        ({"Self": {"DNSName": "host.invalid"}}, ServeState.UNSUPPORTED),
        ({"CertDomains": []}, ServeState.HTTPS_DISABLED),
        ({"BackendState": "unknown"}, ServeState.UNSUPPORTED),
    ],
)
def test_account_preflight(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    updates: dict[str, object],
    expected: ServeState,
) -> None:
    fake = Fake(tmp_path, monkeypatch)
    fake.set("status", {**STATUS, **updates})
    assert discover(8765).state is expected
    assert fake.calls() == ["status --json"]
    assert not list(fake.home.iterdir())


def test_missing_and_read_only_discovery(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    fake = Fake(tmp_path, monkeypatch)
    result = discover(8765)
    assert result.state is ServeState.REQUIRED
    assert result.hostname == HOST
    assert result.target == TARGET
    assert sorted(fake.calls()) == sorted(
        ["status --json", "serve status --json", "serve get-config --all"]
    )
    assert not list(fake.home.iterdir())
    fake.exe.unlink()
    assert discover(8765).state is ServeState.MISSING


@pytest.mark.parametrize(
    ("catalog", "state"),
    [
        ({"version": "0.0.1"}, ServeState.REQUIRED),
        ({"version": "0.0.1", "services": {}}, ServeState.REQUIRED),
        ({"version": "0.0.1", "services": None}, ServeState.UNSUPPORTED),
        ({"version": "0.0.1", "services": []}, ServeState.UNSUPPORTED),
        ({"version": "0.0.2"}, ServeState.UNSUPPORTED),
        ({}, ServeState.UNSUPPORTED),
        (None, ServeState.UNSUPPORTED),
    ],
)
def test_catalog_omission_only_for_known_version(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, catalog: object, state: ServeState
) -> None:
    fake = Fake(tmp_path, monkeypatch)
    fake.set("catalog", catalog)
    assert discover(8765).state is state
    assert not fake.writes()


@pytest.mark.parametrize("endpoint", ["tcp:8443", "tcp:8000-9000", "*"])
def test_overlapping_service_prevents_listener(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, endpoint: str
) -> None:
    fake = Fake(tmp_path, monkeypatch)
    fake.set(
        "catalog",
        {
            "version": "0.0.1",
            "services": {
                "svc:other": {"endpoints": {endpoint: "tcp://localhost:8080"}}
            },
        },
    )
    assert discover(8765).state is ServeState.PORT_OCCUPIED


@pytest.mark.parametrize("name", ["serve", "status", "catalog"])
@pytest.mark.parametrize("value", ["{", '{"x":1,"x":2}', '{"x":NaN}'])
def test_malformed_output_is_not_an_empty_config(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, name: str, value: str
) -> None:
    fake = Fake(tmp_path, monkeypatch)
    _ = (fake.bin / name).write_text(value)
    assert discover(8765).state is ServeState.UNSUPPORTED


@pytest.mark.parametrize(
    "url",
    [
        "http://login.tailscale.com/a",
        "https://login.tailscale.com.evil.invalid/a",
        APPROVAL.replace("://", "://synthetic@"),
        APPROVAL.replace(".com/", "@evil.invalid/"),
        "https://login.tailscale.com:8443/a",
        "https://login.tailscale.com/a#",
        "https://login.tailscale.com/a#x",
        "https://login.tailscale.com//other",
        "https://login.tailscale.com/a\n",
        "https://login.tailscale.com\\@evil.invalid/a",
    ],
)
def test_approval_requires_an_exact_https_origin(url: str) -> None:
    assert valid_approval_url(APPROVAL)
    assert not valid_approval_url(url)


def test_default_observations_cannot_invoke_tailscale(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    fake = Fake(tmp_path, monkeypatch)
    for operation in ("doctor", "computer_readiness", "capabilities"):
        assert rpc(operation)[0] == 0
    assert rpc("tailscale_preflight", receiver_port=True)[0] == 2
    assert rpc("tailscale_preflight", receiver_port=8765, extra=True)[0] == 2
    assert not fake.calls()


@pytest.mark.parametrize(
    "command", ["status --json", "serve status --json", "serve get-config --all"]
)
def test_read_timeout_does_not_advise_certificate_approval(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, command: str
) -> None:
    fake = Fake(tmp_path, monkeypatch)

    def timeout(argv: list[str]) -> CommandOutput:
        if " ".join(argv[1:]) == command:
            return CommandOutput(-1, b"", b"", timed_out=True)
        return local_command(argv)

    monkeypatch.setattr("health_bridge.cli_tailscale.local_command", timeout)
    code, data = rpc("tailscale_preflight", receiver_port=8765)
    assert code == 0
    assert b"cli_timeout" in data
    assert b"retry" in data
    assert b"approval" not in data
    assert b"Certificates" not in data
    assert not fake.writes()
