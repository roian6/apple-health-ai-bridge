// Exercise the installed public entry in a real controlling PTY, outside the checkout.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readdirSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { stripVTControlCharacters } from "node:util";
import { verifyStoppedTransfers } from "./transfer.integration.mjs";

const cli = process.argv[2];
const python = join(dirname(cli), "python");
const root = mkdtempSync(join(tmpdir(), "bridge-"));
const home = join(root, "home ' α");
const bin = join(home, ".local/bin");
const entry = join(bin, "health-bridge");
const node = join(bin, "node");
const env = { HOME: home, PATH: bin, TERM: "xterm-256color", LANG: "C.UTF-8" };

const harness = String.raw`
import errno, os, pty, signal, sys, termios, time
cli, cols, interrupt, *args = sys.argv[1:]
pid, fd = pty.fork()
if not pid:
    termios.tcsetwinsize(0, (24, int(cols)))
    os.execv(cli, [cli, *args])
before = termios.tcgetattr(fd)
data = bytearray()
steps = [(b"How should your iPhone send health data?", b"\x03")]
if interrupt=="PROMPT":
    steps=[(b"How should your iPhone send health data?", b"\x03")]
    interrupt=""
if interrupt=="SAVED_MANUAL":
    steps=[(b"Check the receiver",b"\x1b[B\r")]
    interrupt=""
if interrupt=="MANUAL":
    steps=[(b"How should your iPhone send health data?",b"\r"),(b"Set up private HTTPS",b"\x1b[B\r"),
           (b"Private HTTPS upload URL",b"https://receiver.internal/team/v1/batches\r"),
           (b"How should receiving run",b"\r"),(b"Check the receiver",b"\x1b[B\r")]
    interrupt=""
if interrupt: steps=[]
while True:
    try:
        chunk = os.read(fd, 4096)
    except OSError as error:
        if error.errno != errno.EIO: raise
        break
    if not chunk: break
    data.extend(chunk)
    if steps and steps[0][0] in data:
        os.write(fd,steps.pop(0)[1])
    if interrupt and b"\x1b[?25l" in data:
        if interrupt == "INT": os.write(fd, b"\x03")
        else: os.kill(pid, signal.SIGTERM)
        interrupt = ""
_, status = os.waitpid(pid, 0)
assert termios.tcgetattr(fd) == before
sys.stdout.buffer.write(data)
sys.exit(os.waitstatus_to_exitcode(status))
`;

function session(columns, code, interrupt = "", overrides = {}, executable = entry, args = ["setup", "--guided"]) {
  const result = spawnSync(python, ["-I", "-c", harness, executable, String(columns), interrupt, ...args], {
    cwd: root, timeout: 15000, encoding: "utf8",
    env: { ...env, NODE_OPTIONS: "--invalid-option", PYTHONPATH: root, ...overrides },
  });
  if (interrupt === "MANUAL" && result.status === 1) {
    assert.match(result.stdout, /Port 8765 is busy/);
    assert.doesNotMatch(result.stdout, /Setup saved|Receiving is ready/);
    return { raw: result.stdout, text: result.stdout };
  }
  assert.equal(result.status, code, result.stderr + result.stdout);
  const raw = result.stdout;
  if ((code === 0 && args[0] === "setup") || raw.includes("\x1b[?25l")) {
    assert.ok(raw.includes("\x1b[?25l"));
    assert.ok(raw.lastIndexOf("\x1b[?25h") > raw.lastIndexOf("\x1b[?25l"));
  }
  return { raw, text: stripVTControlCharacters(raw).replaceAll("\r", "") };
}

// Replay cursor movement and erase-down in the controlling PTY. Raw text
// contains both frames, so stripping ANSI cannot detect a stale prompt.
function visibleMarkers(raw) {
  let row = 0;
  const markers = new Map();
  for (const [token, count, op] of raw.matchAll(/\x1b\[(\d*)([ABJ])|\n|[◆■]/g)) {
    if (op === "A") row -= Number(count || 1);
    else if (op === "B") row += Number(count || 1);
    else if (op === "J") {
      for (const key of markers.keys()) if (key >= row) markers.delete(key);
    } else if (token === "\n") row++;
    else markers.set(row, token);
  }
  return [...markers.values()];
}

function replay(command, path) {
  const other = join(root, "second");
  const result = spawnSync("/bin/sh", ["-c", command + " --help"], {
    cwd: other, env: { HOME: other, PATH: path }, encoding: "utf8", timeout: 10000,
  });
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, /--receiver-url/);
}

try {
  mkdirSync(bin, { recursive: true, mode: 0o700 });
  mkdirSync(join(root, "second"), { mode: 0o700 });
  symlinkSync(cli, entry);
  const doctor = (width, code = 0, signal = "", overrides = {}, ...args) =>
    session(width, code, signal, overrides, entry, ["doctor", ...args]);
  assert.match(doctor(80).raw, /^Not set up yet/);
  assert.match(session(80, 0, "", {}, entry, ["devices"]).text, /^No phones paired yet/);
  assert.deepEqual(JSON.parse(session(80, 0, "", {}, entry, ["devices", "list", "--json"]).raw).devices, []);
  const bare = session(80, 1, "", { NO_COLOR: "1" }, entry, ["setup"]);
  assert.doesNotMatch(bare.text, /Missing option/);
  const fallback = "Install Node 22+ and retry, or run 'health-bridge setup --help' for options.";
  assert.equal(bare.raw.trim(), "Guided setup needs Node.js 22 or newer. " + fallback);
  assert.equal(session(80, 1).raw.trim(), bare.raw.trim());
  for (const args of [["devices", "add"]]) {
    const { raw } = session(80, 1, "", {}, entry, args);
    assert.ok(raw.includes("health-bridge " + args.join(" ") + " --help"));
    assert.doesNotMatch(raw, /setup --help|stage-clack/);
  }
  writeFileSync(node, "#!/bin/sh\necho v18.19.1\n", { mode: 0o700 });
  const old = "Guided setup needs Node.js 22 or newer (found 18.19.1). " + fallback;
  assert.equal(session(80, 1).raw.trim(), old);
  assert.equal(session(80, 1, "", {}, entry, ["setup"]).raw.trim(), old);
  assert.match(doctor(80).raw, /^Not set up yet/);
  rmSync(node);
  symlinkSync(process.execPath, node);
  assert.equal(JSON.parse(doctor(80, 0, "", {}, "--json").raw).installation, "fresh");
  assert.doesNotMatch(doctor(52, 0, "", { NO_COLOR: "1" }).raw, /\x1b\[[0-9;]*m/);
  assert.match(doctor(80, 130, "INT").raw, /\x1b\[\?25h/);
  const failed = doctor(80, 1, "", {}, "--db", join(home, "missing.sqlite"));
  assert.match(failed.raw, /\x1b\[31m✗/);
  assert.match(failed.text, /Cannot read/);
  assert.match(failed.text, /Action needed above\./);
  for (const cols of [52, 80]) {
    for (const args of [["devices", "add"]]) {
      const blocked = session(cols, 1, "", {}, entry, args);
      assert.match(blocked.text, /health-bridge setup/);
      assert.doesNotMatch(blocked.text, /another iPhone/);
    }
    const fresh = doctor(cols);
    assert.match(fresh.raw, /\x1b\[7m Apple Health AI Bridge /);
    assert.match(fresh.raw, /\x1b\[36mhealth-bridge setup/);
    assert.match(fresh.text, /Not set up yet/);
    assert.match(fresh.text, /Read-only check complete\./);
    assert.ok(fresh.text.split("\n").length <= 24);
    for (const line of fresh.text.split("\n")) {
      if (!line.includes("Checking local receiver")) assert.ok(line.length <= cols, line);
    }
    const { text, raw } = session(cols, 130, "", {}, entry, ["setup"]);
    assert.match(raw, /\x1b\[7m Apple Health AI Bridge \x1b\[27m/);
    assert.match(text, /Direct connection/);
    assert.match(raw, /\x1b\[2mv\d+\.\d+\.\d+/);
    assert.match(text, /Connect your iPhone to this computer/);
    assert.match(text, /Apple Health AI Bridge/);
    assert.doesNotMatch(text, /Not set up yet|Computer checked|Interactive terminal/);
    assert.match(text, /Checking this computer/);
    assert.deepEqual(visibleMarkers(raw), ["■"]);
    assert.doesNotMatch(text, /Python \d|No SSH/);
    assert.match(text, /No changes made/);
    assert.doesNotMatch(text, /Exit setup/);
    if (process.platform === "linux") assert.doesNotMatch(text, /Cloud sync/);
    if (cols === 80) assert.match(text, /Recommended · private HTTPS, works home & away/);
    const lines = text.split("\n");
    assert.ok(text.split("How should your iPhone send health data?")[0].split("\n").length <= 24);
    for (const line of lines) {
      if (!line.includes("Checking this computer")) assert.ok(line.length <= cols, line);
    }
    const command = fresh.text.match(/health-bridge setup/)?.[0];
    assert.ok(command);
    replay(command, bin);
  }
  const plain = session(80, 130, "", { NO_COLOR: "1", SSH_TTY: "tty" });
  assert.doesNotMatch(plain.raw, /\x1b\[[0-9;]*m/);
  assert.deepEqual(visibleMarkers(plain.raw), ["■"]);
  assert.match(plain.text, /How should your iPhone send health data?/);
  session(52, 130, "PROMPT");
  session(80, 130, "INT");
  session(80, 143, "TERM");
  const shadow = join(root, "second");
  writeFileSync(join(shadow, "health-bridge"), "#!/bin/sh\nexit 42\n", { mode: 0o700 });
  const absolute = session(80, 0, "", { PATH: shadow + ":" + bin }, cli, ["doctor"]);
  const line = absolute.text.split("\n").find(value => value.includes(" setup") && !value.includes("Run setup"));
  assert.ok(line);
  replay(line.replace(/^│  | +│$/g, ""), shadow);
  assert.deepEqual(readdirSync(home), [".local"]);
  assert.deepEqual(readdirSync(join(home, ".local")), ["bin"]);
  const manual = session(52, 0, "MANUAL");
  if (manual.text.includes("Port 8765 is busy")) {
    assert.deepEqual(readdirSync(home), [".local"]);
  } else {
    assert.match(manual.text, /Run manually in a terminal/);
    assert.match(manual.text, /health-bridge receiver start --db/);
    assert.match(manual.text, /Setup paused\. Run health-bridge setup\s+to continue/);
  }
  assert.doesNotMatch(manual.text, /Receiving is ready/);

  // An earlier setup saved the receiver, then issued a separate CLI invitation.
  const prior = join(root, "prior");
  const priorBin = join(prior, ".local/bin");
  mkdirSync(priorBin, { recursive: true, mode: 0o700 });
  const priorCli = join(priorBin, "health-bridge");
  symlinkSync(cli, priorCli);
  symlinkSync(process.execPath, join(priorBin, "node"));
  const priorEnv = { HOME: prior, PATH: priorBin };
  const fixture = String.raw`
import os, re, secrets, sqlite3, subprocess, sys, uuid
from pathlib import Path
from health_bridge.cli_installation import Installation, Receiving, executable_identity, database_identity
from health_bridge.cli_setup_lock import setup_transaction
from health_bridge.receiver.invitations import redeem_pairing_invitation
from health_bridge.storage import initialize_database
home = Path.home()
db = home / "receiver.sqlite"
if sys.argv[1] == "create":
    url = "https://receiver.internal/team/v1/batches"
    with setup_transaction(db) as tx:
        initialize_database(db)
        tx.checkpoint(Installation(canonical_home=str(home), uid=os.getuid(),
            installation_id=secrets.token_hex(16), executable=executable_identity(),
            db_identity=database_identity(db), transport="direct", phase="saved",
            receiving=Receiving(host="127.0.0.1", upload=url, route="https", background=False)))
    page = home / "previous.html"
    subprocess.run(["health-bridge","receiver","create-pairing","--db",str(db),"--label","iPhone",
        "--receiver-url",url,"--setup-page",str(page)], check=True, capture_output=True)
    code = re.search(r"<code>([A-Z2-9-]+)</code>", page.read_text())[1]
    redeem_pairing_invitation(db, installation_id=str(uuid.uuid4()), device_credential="hb_"+secrets.token_urlsafe(48),
        platform="ios",invitation_code=code)
if sys.argv[1] == "interrupt":
    with setup_transaction(db) as tx:
        tx.checkpoint(tx.saved.model_copy(update={
            "transport":"icloud-mailbox", "phase":"interrupted", "receiving":None}))
with sqlite3.connect(db.as_uri()+"?mode=ro", uri=True) as connection:
    assert connection.execute("select count(*) from pairing_invitations").fetchone() == (1,)
`;
  const verifyCount = mode => {
    const run = spawnSync(python, ["-I", "-c", fixture, mode], {
      cwd: root, env: { ...env, ...priorEnv }, encoding: "utf8", timeout: 15000,
    });
    assert.equal(run.status, 0, run.stderr);
  };
  verifyStoppedTransfers(cli, python, root);
  verifyCount("create");
  const rerun = session(80, 0, "SAVED_MANUAL", priorEnv, priorCli, ["setup"]);
  assert.match(rerun.text, /✓  Saved setup on this computer/);
  assert.match(rerun.text, /Check again/);
  assert.match(rerun.text, /Finish later/);
  assert.match(rerun.text, /health-bridge receiver start --db/);
  assert.doesNotMatch(rerun.text, /All set!|First health data received/);
  assert.doesNotMatch(rerun.text, /How should your iPhone send health data?|this iPhone|Received a batch/);
  verifyCount("verify");
  const listed = session(52, 0, "", priorEnv, priorCli, ["devices", "list"]);
  assert.match(listed.text, /Paired phones/);
  assert.doesNotMatch(listed.text, /\n│\n│\n/);
  assert.match(listed.text, /iPhone +\([a-f0-9]{12}\)/);
  if (process.platform === "linux") {
    verifyCount("interrupt");
    const interrupted = session(52, 1, "", priorEnv, priorCli, ["setup"]);
    assert.match(interrupted.text, /Resume setup on the original computer/);
    assert.doesNotMatch(interrupted.text, /Cloud|Mac|helper/);
  }
} finally {
  rmSync(root, { recursive: true, force: true });
}
