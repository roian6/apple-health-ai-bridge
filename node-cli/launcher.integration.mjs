// Exercise the installed public entry in a real controlling PTY, outside the checkout.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, symlinkSync, writeFileSync } from "node:fs";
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
import errno, os, pty, shlex, shutil, signal, sys, termios
from pathlib import Path

# For SSH_EDIT only, interpose on the installed backend's real MCP probe.
# Launch a separate editor after the probe and wait for its successful
# atomic save before returning control to the final verification read.
editor = """
import json, os
from pathlib import Path
path = Path.home() / ".claude.json"
profile = json.loads(path.read_text())
assert "health-bridge" in profile["mcpServers"]
profile["theme"] = "dark"
edited = path.with_suffix(".edited")
with edited.open("x") as stream:
    os.fchmod(stream.fileno(), 0o600)
    json.dump(profile, stream)
edited.replace(path)
"""
backend = """
import subprocess, sys
from health_bridge import cli_ui, connect_probe
probe = connect_probe.smoke
def verify(origin):
    result = probe(origin)
    subprocess.run([sys.executable, "-I", "-c", %r], check=True, timeout=5)
    return result
connect_probe.smoke = verify
sys.exit(cli_ui.main())
""" % editor

def use_editor():
    folder = Path.cwd() / "editor"
    folder.mkdir(mode=0o700, exist_ok=True)
    python = folder / "backend"
    python.write_text("#!/bin/sh\nexec " + shlex.join([sys.executable, "-I", "-B", "-c", backend]) + "\n")
    python.chmod(0o700)
    node = folder / "node"
    real = shlex.quote(shutil.which("node"))
    node.write_text(f"""#!/bin/sh
if [ "$1" = --version ]; then exec {real} "$@"; fi
module=$1
shift 2
exec {real} "$module" {shlex.quote(str(python))} "$@"
""")
    node.chmod(0o700)
    os.environ["PATH"] = str(folder) + os.pathsep + os.environ["PATH"]

cli, cols, interrupt, *args = sys.argv[1:]
edit = interrupt == "SSH_EDIT"
if edit:
    use_editor()
    interrupt = "SSH_LOCAL"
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
if interrupt=="PROFILE":
    steps=[(b"Connect a local AI app",b"\x1b[B"*5+b"\r"),
           (b"Where should Health Bridge be configured?",b"\x1b[B\r"),(b"Exact profile path",b"relative.json\r"),
           (b"Use an absolute path",b"\x03")]
    interrupt=""
if interrupt in ("WARP_LOCAL", "WARP_OTHER"):
    steps=[(b"Connect a local AI app",b"\x1b[B"*8+b"\r"),
           (b"ChatGPT Desktop",b"\x1b[B"*9+b"\r"),
           (b"Where does Warp run?",b"\x1b[B\r" if interrupt=="WARP_LOCAL" else b"\r")]
    interrupt=""
if interrupt.startswith("SSH_"):
    connect=args[0]=="connect"
    host_key={"SSH_OTHER":b"\r","SSH_LOCAL":b"\x1b[B\r","SSH_CTRL_C":b"\x03","SSH_ESC":b"\x1b"}[interrupt]
    steps=[(b"Connect a local AI app" if connect else b"Disconnect a local AI app",b"\x1b[B\r"),
           (b"Where should Health Bridge be configured?" if connect else b"Which config file do you want to disconnect?",b"\r"),(b"Where does Claude Code run?",host_key)]
    if interrupt=="SSH_LOCAL":
        steps.append((b"Save on this computer" if connect else b"Remove this entry",b"\r"))
    interrupt=""
if interrupt.startswith("MAINT_"):
    label = {"update":b"Apply update", "uninstall":b"Remove owned setup", "setup":b"Restore receiving setup"}[args[0]]
    key={"MAINT_APPLY":b"\x1b[B\r","MAINT_KEEP":b"\r","MAINT_CANCEL":b"\x03"}[interrupt]
    steps=[(label,key)]
    if interrupt == "MAINT_APPLY" and args[0] == "setup":
        steps.append((b"Finish later", b"\x1b[B\r"))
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
  if (interrupt === "MAINT_APPLY" && args[0] === "setup" && result.status === 1) {
    // The manual receiver cannot resume while another listener owns the port.
    assert.match(result.stdout, /Waiting for this receiver to check in/);
  } else assert.equal(result.status, code, result.stderr + result.stdout);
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

function assertSavePreview(text, executable, database) {
  const start = text.indexOf("◇  Planned change");
  const prompt = text.indexOf("Save this read-only connection?");
  assert.ok(start >= 0 && prompt > start);
  // Join wrapped Clack rows, including long isolated installation paths.
  const rows = text.slice(start, prompt).split("\n").slice(1)
    .filter(line => line.startsWith("│  ") && line.endsWith("│"))
    .map(line => line.slice(3, -1).trimEnd());
  const command = rows.findIndex(line => line.startsWith("Command:"));
  const args = rows.findIndex(line => line.startsWith("Args:"));
  const end = rows.indexOf("", args);
  assert.ok(command >= 0 && args > command && end > args);
  assert.equal(rows.slice(command, args).join("").slice("Command:".length).trim(), executable);
  assert.equal(rows[args], "Args:     mcp start");
  assert.ok(rows[args + 1].startsWith("Database: --db"));
  assert.equal(rows.slice(args + 1, end).join("").slice("Database: --db".length).trim(), database);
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
  for (const args of [["connect"], ["disconnect"], ["devices", "add"]]) {
    const { raw } = session(80, 1, "", {}, entry, args);
    assert.ok(raw.includes("health-bridge " + args.join(" ") + " --help"));
    assert.doesNotMatch(raw, /setup --help|stage-clack/);
  }
  writeFileSync(node, "#!/bin/sh\necho v18.19.1\n", { mode: 0o700 });
  const old = "Guided setup needs Node.js 22 or newer (found 18.19.1). " + fallback;
  assert.equal(session(80, 1).raw.trim(), old);
  assert.equal(session(80, 1, "", {}, entry, ["setup"]).raw.trim(), old);
  assert.match(doctor(80).raw, /^Not set up yet/);
  assert.match(session(80, 1, "", {}, entry, ["connect"]).raw, /found 18.19.1.*health-bridge connect --help/);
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
    for (const args of [["connect"], ["devices", "add"]]) {
      const blocked = session(cols, 1, "", {}, entry, args);
      assert.match(blocked.text, /health-bridge setup/);
      assert.doesNotMatch(blocked.text, /Connect a local AI app|Claude Code|another iPhone/);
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
  // The package smoke supplies two independent installations of the wheel.
  // With the checkout alone the other integration scenarios still run.
  const upgraded = process.argv[3];
  if (upgraded) {
    const folder = join(root, "upgrade");
    const localBin = join(folder, ".local/bin");
    mkdirSync(localBin, { recursive: true, mode: 0o700 });
    symlinkSync(process.execPath, join(localBin, "node"));
    const local = join(localBin, "health-bridge");
    symlinkSync(cli, local);
    const isolated = { HOME: folder, PATH: localBin, LANG: "C.UTF-8" };
    const seed = spawnSync(python, ["-I", "-c", fixture, "create"], { cwd: folder, env: isolated });
    assert.equal(seed.status, 0, seed.stderr.toString());
    const runFlags = (executable, directory, expected, ...args) => {
      const result = spawnSync(executable, [...args, "--json"], {
        cwd: directory, env: { ...isolated, HOME: directory, PATH: "" }, timeout: 15000, encoding: "utf8",
      });
      assert.equal(result.status, 0, result.stderr + result.stdout);
      const data = JSON.parse(result.stdout);
      assert.equal(data.schema_version, 1);
      assert.equal(data.state, expected);
    };
    const flags = (...args) => runFlags(local, folder, ...args);
    const profile = join(folder, ".claude.json");
    flags("saved", "connect", "claude-code", "--scope", "user", "--apply");
    flags("up_to_date", "update");
    rmSync(local);
    symlinkSync(upgraded, local);
    const database = join(folder, "receiver.sqlite");
    const retained = readFileSync(database);
    const interactive = (action, choice, columns) => session(columns, choice === "CANCEL" ? 130 : 0,
      "MAINT_" + choice, isolated, local, [action]);
    for (const action of ["update", "uninstall"]) {
      const manifest = join(folder, ".config/health-bridge/installation.json");
      const before = [profile, manifest].map(file => readFileSync(file));
      flags("preview", action);
      for (const width of [52, 80]) {
        const cancelled = interactive(action, "CANCEL", width);
        assert.deepEqual(visibleMarkers(cancelled.raw), ["■"]);
        assert.match(cancelled.text, /No changes made/);
        assert.doesNotMatch(cancelled.text, /^│   [^ │].*│$/mu);
      }
      assert.match(interactive(action, "KEEP", 80).text, /No changes made/);
      assert.deepEqual([profile, manifest].map(file => readFileSync(file)), before);
      const approved = interactive(action, "APPLY", 80);
      assert.match(approved.text, /Done\./);
      const entry = JSON.parse(readFileSync(profile, "utf8")).mcpServers?.["health-bridge"];
      if (action === "update") {
        assert.match(approved.text, /Apply this update to Health Bridge [^?]+\?/);
        if (process.platform !== "darwin") assert.doesNotMatch(approved.text, /Mac helper/);
        assert.equal(entry.command, upgraded);
        flags("up_to_date", "update", "--apply");
        flags("matching", "connect", "claude-code", "--scope", "user");
      } else {
        assert.match(approved.text, /Your health database and paired phones were kept\./);
        assert.equal(entry, undefined);
        flags("nothing_to_remove", "uninstall", "--apply");
        const kept = interactive("setup", "KEEP", 52);
        assert.match(kept.text, /Keep uninstalled for now/);
        assert.match(kept.text, /No changes made/);
        assert.equal(JSON.parse(readFileSync(manifest, "utf8")).phase, "retained");
      }
      assert.deepEqual(readFileSync(database), retained);
    }

    // Uninstall in A before replacing it. Both restore and update must
    // recognize A's retained records, and neither may rebind on Enter.
    for (const action of ["setup", "update"]) {
      const directory = join(root, "retained-" + action);
      mkdirSync(directory, { mode: 0o700 });
      const seed = spawnSync(python, ["-I", "-c", fixture, "create"], {
        cwd: directory, env: { ...isolated, HOME: directory, PATH: dirname(cli) }, timeout: 15000,
      });
      assert.equal(seed.status, 0, seed.stderr.toString());
      const db = join(directory, "receiver.sqlite");
      const original = readFileSync(db);
      runFlags(cli, directory, "removed", "uninstall", "--apply");
      const file = join(directory, ".config/health-bridge/installation.json");
      const before = readFileSync(file);
      assert.equal(JSON.parse(before).executable.path, cli);
      runFlags(upgraded, directory, "nothing_to_remove", "uninstall", "--apply");
      runFlags(upgraded, directory, "preview", "update");
      const host = { ...isolated, HOME: directory };
      const keep = session(52, 0, "MAINT_KEEP", host, upgraded, ["setup"]);
      assert.match(keep.text, /No changes made/);
      assert.doesNotMatch(keep.text, /Restore automatic receiving|◇  Restore receiving (?!on this computer\?)/);
      assert.deepEqual(readFileSync(file), before);
      session(80, 0, "MAINT_APPLY", host, upgraded, [action]);
      const after = JSON.parse(readFileSync(file));
      assert.equal(after.executable.path, upgraded);
      assert.equal(after.phase, action === "setup" ? "interrupted" : "retained");
      assert.deepEqual(readFileSync(db), original);
    }

    const scripted = join(root, "scripted");
    mkdirSync(scripted, { mode: 0o700 });
    const init = spawnSync(python, ["-I", "-c", fixture, "create"], {
      cwd: scripted, env: { ...isolated, HOME: scripted, PATH: dirname(cli) }, timeout: 15000,
    });
    assert.equal(init.status, 0, init.stderr.toString());
    for (const [action, state] of [["update", "updated"], ["uninstall", "removed"]]) {
      runFlags(upgraded, scripted, "preview", action);
      runFlags(upgraded, scripted, state, action, "--apply");
    }
  }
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
  for (const width of [52, 80]) {
    const result = session(width, 130, "PROFILE", priorEnv, priorCli, ["connect"]);
    assert.match(result.text, /Use an absolute path/);
    assert.match(result.text, /work\/\.vscode\/mcp\.json/);
  }
  const profile = join(prior, "client.json");
  for (const [action, expected] of [["connect", "saved"], ["connect", "matching"], ["disconnect", "removed"]]) {
    const result = spawnSync(priorCli, [action, "vscode", "--config", profile, "--apply", "--json"], {
      cwd: root, env: { HOME: prior, PATH: "" }, encoding: "utf8", timeout: 15000,
    });
    assert.equal(result.status, 0, result.stderr);
    const view = JSON.parse(result.stdout);
    assert.equal(view.state, expected);
    if (expected === "saved") {
      assert.equal(view.readable, true);
      assert.equal(view.empty, true);
      assert.equal(JSON.parse(view.entry).command, cli);
    }
  }
  const sshEnv = { ...priorEnv, SSH_CONNECTION: "synthetic" };
  const settings = join(prior, ".config/health-bridge");
  const beforeManual = readdirSync(settings).sort();
  const other = session(52, 0, "WARP_OTHER", sshEnv, priorCli, ["connect"]);
  assert.match(other.text, /On my laptop or another computer/);
  assert.doesNotMatch(other.text, /mcpServers|Verified —/);
  const manualApp = session(52, 0, "WARP_LOCAL", sshEnv, priorCli, ["connect"]);
  assert.match(manualApp.text, /Manual setup steps shown\./);
  assert.match(manualApp.text, /Verified — local health database is readable/);
  const snippet = manualApp.text.split("\n").find(line => line.startsWith('{"mcpServers"'));
  assert.ok(snippet);
  assert.equal(JSON.parse(snippet).mcpServers["health-bridge"].command, cli);
  assert.deepEqual(readdirSync(settings).sort(), beforeManual);
  const userFile = join(prior, ".claude.json");
  const original = '{"projects":{"other":{}}}';
  writeFileSync(userFile, original, { mode: 0o600 });
  const snapshot = () => {
    const stat = statSync(userFile, { bigint: true });
    return [stat.ino, stat.mtimeNs, readFileSync(userFile, "utf8"),
      readdirSync(join(prior, ".config/health-bridge")).sort()];
  };
  for (const action of ["connect", "disconnect"]) {
    const before = snapshot();
    for (const key of ["SSH_OTHER", "SSH_CTRL_C", "SSH_ESC"]) {
      const declined = session(52, key === "SSH_OTHER" ? 0 : 130, key, sshEnv, priorCli, [action]);
      assert.match(declined.text, /Where does Claude Code run/);
      assert.doesNotMatch(declined.text, /Save on this computer|Remove this entry/);
      assert.match(declined.text, /No changes made/);
      if (key !== "SSH_OTHER") assert.deepEqual(visibleMarkers(declined.raw), ["■"]);
      assert.deepEqual(snapshot(), before);
    }
    const accepted = session(action === "connect" ? 80 : 52, 0, "SSH_LOCAL", sshEnv, priorCli, [action]);
    assert.match(accepted.text, /On this SSH computer/);
    assert.match(accepted.text, action === "connect" ? /◇  Planned change/ : /◇  Removal preview/);
    assert.match(accepted.text, /◇  Next step/);
    assert.doesNotMatch(accepted.text, /^│   [^ │].*│$/mu);
    if (action === "connect") {
      assertSavePreview(accepted.text, cli, join(prior, "receiver.sqlite"));
      // Deep temporary roots can wrap the profile path across multiple rows.
      const lines = accepted.text.split("\n");
      const saved = lines.indexOf("✓  Settings saved.");
      const backup = lines.findIndex(line => line.startsWith("│  Private backup:"));
      assert.ok(saved >= 0 && backup > saved + 1);
      const parts = lines.slice(saved + 1, backup).map(line => {
        assert.ok(line.startsWith("│  "));
        const part = line.slice(3);
        assert.ok(accepted.raw.includes("\x1b[2m" + part + "\x1b[22m"));
        return part;
      });
      assert.equal(parts.join(""), userFile);
    }
    assert.match(accepted.text, action === "connect" ? /Connected!/ : /Disconnected\./);
    if (action === "connect") assert.equal(JSON.parse(readFileSync(userFile, "utf8")).mcpServers["health-bridge"].command, cli);
    else assert.equal(readFileSync(userFile, "utf8"), original);
  }
  for (const width of [80, 52]) {
    writeFileSync(userFile, original);
    const conflict = session(width, 1, "SSH_EDIT", sshEnv, priorCli, ["connect"]);
    assertSavePreview(conflict.text, cli, join(prior, "receiver.sqlite"));
    const warning = conflict.text.replace(/\n[│ ]*/gu, " ");
    assert.match(warning, /Verification failed\. Check the profile before restoring it\./);
    assert.match(warning, /Check the selected profile — changes may still be present\./);
    assert.doesNotMatch(warning, /No changes applied/);
    const retained = JSON.parse(readFileSync(userFile, "utf8"));
    assert.equal(retained.theme, "dark");
    assert.deepEqual(retained.mcpServers["health-bridge"], {
      type: "stdio", command: cli, args: ["mcp", "start", "--db", join(prior, "receiver.sqlite")],
    });
    const afterEdit = snapshot();
    assert.ok(!afterEdit[3].some(name => name.startsWith("connection-")));
    const removal = session(80, 1, "", priorEnv, priorCli, ["disconnect", "claude-code", "--scope", "user", "--json"]);
    assert.equal(JSON.parse(removal.raw).state, "conflict");
    assert.deepEqual(snapshot(), afterEdit);
  }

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
