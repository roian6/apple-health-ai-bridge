// The installed renderer and backend run in a controlling PTY. Use an ephemeral
// loopback port and a simulated user service, never a real service manager.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdirSync, symlinkSync } from "node:fs";
import { join } from "node:path";

const exercise = String.raw`
import errno, json, os, pty, re, secrets, shlex, signal, subprocess, sys, termios, uuid
from http.client import HTTPConnection
from pathlib import Path
from health_bridge import __version__, cli_lifecycle, cli_service
from health_bridge.cli_installation import FileIdentity, Installation, Receiving, database_identity, executable_identity, inspect_installation
from health_bridge.cli_setup_lock import setup_transaction
from health_bridge.cli_ui_launcher import ASSETS, verify_assets
from health_bridge.storage import initialize_database

node, fixture, mode = sys.argv[1:]
home = Path.home()
db = home / "phone store.sqlite"
background = mode == "background"
verify_assets(ASSETS)
with setup_transaction(db) as tx:
    initialize_database(db)
    unit = home / "synthetic.service"
    unit.write_bytes(b"synthetic")
    unit.chmod(0o600)
    tx.checkpoint(Installation(canonical_home=str(home), uid=os.getuid(),
        installation_id=secrets.token_hex(16), executable=executable_identity(),
        db_identity=database_identity(db), transport="direct", phase="saved",
        service_receipt=secrets.token_hex(16) if background else None,
        receiving=Receiving(host="127.0.0.1", route="https", background=background,
            service_file=FileIdentity.capture(unit) if background else None,
            upload="https://receiver.internal/v1/batches")))

serve = """
from pathlib import Path
from health_bridge.receiver.server import build_receiver_server, server_port
with build_receiver_server(Path.home() / 'phone store.sqlite', '127.0.0.1', 0) as server:
    print(server_port(server), flush=True)
    try:
        server.serve_forever(poll_interval=0.02)
    except KeyboardInterrupt:
        pass
"""

def post(path, payload, headers):
    connection = HTTPConnection("127.0.0.1", port, timeout=10)
    try:
        connection.request("POST", path, json.dumps(payload),
                           {"Content-Type": "application/json", **headers})
        response = connection.getresponse()
        response.read()
        return response.status
    finally:
        connection.close()

def transfer(code):
    credential = "hb_" + secrets.token_urlsafe(48)
    assert post("/v1/pairing/redeem", {"invitation_code": code, "platform": "ios",
        "installation_id": str(uuid.uuid4()), "device_credential": credential}, {}) == 200
    batch = json.loads(Path(fixture).read_bytes())
    for group in ("sources", "samples", "workouts", "sleep_sessions", "deleted_records"):
        for item in batch[group]:
            item["source_key"] = "apple_health.phone"
    for item in batch["sync"]["cursors"]:
        item["source_key"] = "apple_health.phone"
    assert post("/v1/batches", batch, {"Authorization": "Bearer " + credential}) == 202

class Manager:
    path = unit
    def content(self): return b"synthetic"
    def inspect(self):
        return cli_service.Job(loaded=receiver.poll() is None, scheduled=self.enabled,
                               pid=receiver.pid if receiver.poll() is None else 0)
    enabled = True
    def schedule(self, *, enabled):
        assert not enabled
        self.enabled = enabled
    def run(self, job, *, start):
        assert not start and job.pid == receiver.pid
        stop()

def stop():
    receiver.send_signal(signal.SIGINT)
    assert receiver.wait(timeout=10) == 0

def stop_after_acceptance():
    # Freeze only the renderer, so no observation can race the shutdown.
    os.kill(pid, signal.SIGSTOP)
    assert os.WIFSTOPPED(os.waitpid(pid, os.WUNTRACED)[1])
    transfer(re.search(rb"  Code    ([A-Z2-9-]+)", output)[1].decode())
    if background:
        manager = Manager()
        cli_lifecycle.manager = lambda record: manager
        assert cli_lifecycle.control("stop").ok
        assert inspect_installation().installation.receiving.stopped
    else:
        stop()
    assert receiver.poll() == 0
    os.kill(pid, signal.SIGCONT)

def run():
    # Only the private proxy is simulated. Both live listener checks use
    # the installed implementation and the selected database's challenge.
    adapter = f"""
from health_bridge import cli_service, cli_setup_pairing, cli_setup_runtime, cli_ui
cli_service.PORT = cli_setup_runtime.PORT = {port}
cli_setup_pairing.route_verified = lambda record: cli_setup_runtime.check_installation_listener(record, {port})
raise SystemExit(cli_ui.main())
"""
    backend = home / "backend"
    backend.write_text("#!/bin/sh\nexec " + shlex.join([sys.executable, "-I", "-B", "-c", adapter]) + "\n")
    backend.chmod(0o700)
    termios.tcsetwinsize(0, (24, 80))
    os.execv(node, [node, str(ASSETS / "health-bridge.mjs"), str(backend), __version__,
                    "health-bridge setup --help", "health-bridge setup"])

def timeout(*_):
    raise TimeoutError("Pairing did not complete")

signal.signal(signal.SIGALRM, timeout)
signal.alarm(50)
receiver = subprocess.Popen([sys.executable, "-I", "-c", serve], stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL)
try:
    port = int(receiver.stdout.readline())
    pid, fd = pty.fork()
    if not pid:
        run()
    output = bytearray()
    selected = stopped = False
    before = termios.tcgetattr(fd)
    try:
        while True:
            try:
                chunk = os.read(fd, 4096)
            except OSError as exc:
                if exc.errno != errno.EIO: raise
                break
            if not chunk: break
            output.extend(chunk)
            if not selected and b"Enter a pairing code" in output:
                os.write(fd, b"\r")
                selected = True
            if not stopped and b"Waiting for your iPhone to connect" in output:
                stop_after_acceptance()
                stopped = True
    except BaseException:
        os.kill(pid, signal.SIGKILL)
        raise
    finally:
        _, status = os.waitpid(pid, 0)
        assert termios.tcgetattr(fd) == before
        os.close(fd)
    assert selected and stopped
    assert output.rfind(b"\x1b[?25h") > output.rfind(b"\x1b[?25l")
    assert b"First health data received from your iPhone!" in output
    assert b"Receiving has stopped" in output and b"future syncs" in output
    assert b"All set!" not in output and b"health-bridge connect" not in output
    assert os.waitstatus_to_exitcode(status) == 1
    assert b"First sync saved. Restart receiving to continue." in output
    expected = "health-bridge start" if background else shlex.join(
        ["health-bridge", "receiver", "start", "--db", str(db), "--host", "127.0.0.1", "--port", str(port)])
    assert expected.encode() in output
finally:
    if receiver.poll() is None:
        receiver.kill()
        receiver.wait()
`;

export function verifyStoppedTransfers(cli, python, root) {
  const fixture = join(import.meta.dirname, "../fixtures/health_bridge_batch_v1.synthetic.json");
  for (const mode of ["foreground", "background"]) {
    const home = join(root, mode);
    const bin = join(home, ".local/bin");
    mkdirSync(bin, { recursive: true, mode: 0o700 });
    symlinkSync(cli, join(bin, "health-bridge"));
    const result = spawnSync(python, ["-I", "-c", exercise, process.execPath, fixture, mode], {
      env: { HOME: home, PATH: bin, TERM: "xterm-256color", LANG: "C.UTF-8" },
      cwd: home, encoding: "utf8", timeout: 60000,
    });
    // Never forward the raw PTY (it contains the synthetic invitation).
    assert.equal(result.status, 0, mode + ": " + (result.error ?? result.stderr));
  }
}
