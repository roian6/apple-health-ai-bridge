import assert from "node:assert/strict";
import test from "node:test";
import { onboard, tailscaleChoice, connections } from "./onboarding.mjs";
import { decode, OperationError } from "./operations.mjs";

const link = "https://receiver.internal/team/v1/batches";
const ready = { state: "ready", message: "Receiving is ready on this computer",
  health: "https://receiver.internal/team/health", command: "health-bridge receiver create-pairing ..." };
const plan = { state: "plan", message: "", background: true, snapshot: "a".repeat(64) };
const ts = { state: "route_required", snapshot: "b".repeat(64) };

async function flow(choices, responses, installation = "fresh", host = "Linux") {
  const lines = [], calls = [], prompts = [], session = { started: false };
  const show = value => lines.push(value);
  if (responses.at(-1) === ready) {
    responses.push({ state: "empty", desktop: true }, { state: "pending", desktop: true, expires: "2026-12-26T12:00:00Z" });
    choices.push("pause");
  }
  const ui = {
    note: show, pairingHeader: show, pause: (code = 0) => { show("Setup paused."); return code; },
    info: show, warn: show, success: (...rows) => lines.push(...rows), command: show,
    nextStep: (hint, command) => lines.push(hint, command),
    folder: () => choices.shift(),
    address: previous => { show("edit " + previous); return choices.shift(); },
    pick: (question, options) => {
      show(question);
      prompts.push(options);
      if (question?.startsWith("Enable private")) assert.deepEqual(options.map(([key]) => key), ["back", "grant"]);
      const answer = choices.shift();
      assert.ok(options.some(([value]) => value === answer), question + " " + answer);
      return answer;
    },
    end: (message, code) => { show(message); return code; },
  };
  const code = await onboard({ installation, host }, ui, async (name, params) => {
    calls.push([name, params]);
    assert.ok(responses.length, name);
    return responses.shift();
  }, session);
  assert.deepEqual(choices, []);
  assert.deepEqual(responses, []);
  return { code, calls, lines, prompts, started: session.started };
}

test("bad HTTPS input edits only the address and retains the full corrected mount", async () => {
  const result = await flow(["direct", "https", "bad", link, "auto"], [
    ts, { state: "invalid", message: "Edit this URL" }, plan, ready,
  ]);
  assert.equal(result.code, 0);
  assert.ok(result.lines.includes("edit bad"));
  assert.ok(result.lines.every(line => line !== ready.health));
  assert.doesNotMatch(result.lines.join(" "), /Safari/);
  assert.deepEqual(result.calls.map(([op]) => op), ["tailscale_preflight", "receiving_plan", "receiving_plan", "receiving_prepare", "pairing_observe", "pairing_prepare"]);
  assert.equal(result.calls.findLast(([op]) => op === "receiving_prepare")[1].value, link);
  const prompt = result.lines.indexOf("How should receiving run?");
  assert.match(result.lines[prompt - 2], /terminal.*sleep/);
  assert.match(result.lines[prompt - 1], /health-bridge stop/);
});

test("missing Tailscale teaches, retries in place and requires precise Serve approval", async () => {
  const { calls, lines } = await flow(["direct", "check", "retry", "tailscale", "auto", "grant"], [
    { state: "missing" }, ts, { ...plan, serve: "synthetic.demo.ts.net", linger: "optional command" }, ready,
  ]);
  assert.ok(lines.some(line => line.includes("MagicDNS")));
  assert.ok(lines.indexOf("optional command") > lines.indexOf("How should receiving run?"));
  const approval = lines.indexOf("Enable private Tailscale Serve on this computer?");
  assert.equal(lines[approval - 1],
    "Expose local receiver at https://synthetic.demo.ts.net:8443 over your private Tailscale network only — never public.\n" +
    "Allow only your devices on TCP 8443. Certificate logs publish the hostname.");
  assert.equal(calls.findLast(([op]) => op === "receiving_prepare")[1].serve_confirmed, true);
  assert.equal(calls.findLast(([op]) => op === "receiving_prepare")[1].grant_confirmed, true);
  assert.equal(calls.findLast(([op]) => op === "receiving_prepare")[1].value, ts.snapshot);
});

for (const [state, choice] of [["missing", "learn"], ["missing", "check"], ["signed_out", "check"]]) {
  test(`Tailscale ${state} via ${choice} explains access, rechecks and offers Finish later`, async () => {
    const preflight = { state, guidance: "Sign in to Tailscale." };
    const { code, calls, lines, prompts, started } = await flow(
      ["direct", choice, "retry", "check", "later"], [preflight, preflight]);
    assert.equal(code, 0);
    assert.equal(started, false);
    assert.deepEqual(calls, [
      ["tailscale_preflight", { receiver_port: 8765 }],
      ["tailscale_preflight", { receiver_port: 8765 }],
    ]);
    const guidance = lines.join(" ");
    assert.match(guidance, /same Tailscale account/i);
    assert.match(guidance, /shared tailnet/i);
    assert.ok(lines.some(line => line === "https://login.tailscale.com/admin/dns"));
    assert.match(guidance, /MagicDNS/);
    const feedback = lines.findIndex(line => /Still waiting for Tailscale/i.test(line));
    assert.ok(feedback > lines.indexOf("Check this computer again?"));
    assert.ok(feedback < lines.lastIndexOf("Set up private HTTPS"));
    assert.match(lines[feedback], state === "missing" ? /install/i : /sign in/i);
    assert.doesNotMatch(guidance, /same network|Setup saved/i);
    assert.equal(lines.at(-1), "No changes made.");
    const actions = prompts.at(-1).map(([, label]) => label);
    for (const label of ["Retry Tailscale", "Finish later", "Back"]) assert.ok(actions.includes(label));
  });
}

test("Back from Tailscale help returns directly to the private HTTPS choices", async () => {
  const choices = ["direct", "learn", "back", "check", "back", "learn", "later"];
  const prompts = [];
  const ui = {
    pick: (question, options) => {
      const answer = choices.shift();
      assert.ok(options.some(([id]) => id === answer), question + " " + answer);
      prompts.push(question);
      return answer;
    },
    info() {}, warn() {}, command() {}, end: (_, code) => code, pause: () => 0,
  };
  const session = { started: false };
  const code = await onboard({ installation: "fresh" }, ui, async operation => {
    assert.equal(operation, "tailscale_preflight");
    return { state: "missing" };
  }, session);
  assert.equal(code, 0);
  assert.equal(session.started, false);
  assert.deepEqual(choices, []);
  assert.deepEqual([prompts[1], prompts[3], prompts[5]], Array(3).fill("Set up private HTTPS"));
});

test("Back returns to two hinted connections without a persistence step", async () => {
  const session = { started: false };
  const choices = ["direct", "back"];
  const ui = { pick: (_, options) => {
    if (choices.length) return choices.shift();
    assert.deepEqual(options.map(([value]) => value), ["direct", "lan"]);
    assert.match(options[0][2], /private HTTPS/);
    assert.match(options[1][2], /Local network only/);
    throw new Error("cancel");
  }};
  await assert.rejects(onboard({ installation: "fresh" }, ui, async name => {
    assert.equal(name, "tailscale_preflight");
    return ts;
  }, session), /cancel/);
  assert.equal(session.started, false);
});

test("manual setup checks the saved receiver and never repeats a route choice", async () => {
  const { calls, lines } = await flow(["direct", "https", link, "manual", "retry"], [
    ts, { ...plan, background: false }, { state: "manual", message: "Run in terminal", command: "receiver start" },
    { ...plan, state: "resume", background: false }, ready,
  ]);
  assert.equal(calls.findLast(([op]) => op === "receiving_prepare")[1].route, "resume");
  assert.equal(calls.findLast(([op]) => op === "receiving_prepare")[1].background, false);
  assert.equal(lines.filter(line => line === "How should your iPhone send health data?").length, 1);
});

test("Home Wi-Fi names the exposed data before explicit address selection", async () => {
  const device = { name: "en0", address: "synthetic" };
  const { lines, calls } = await flow(["lan", device.address, "manual", "exit"], [
    { interfaces: [device] }, plan,
    { state: "manual", message: "Run in terminal", command: "receiver start" },
  ]);
  const selection = lines.findIndex(line => line.includes("Which local Wi-Fi address"));
  assert.ok(selection > 0);
  const notice = lines.slice(0, selection).join(" ");
  assert.match(notice, /HTTP/);
  assert.match(notice, /unencrypted/i);
  assert.match(notice, /health records/i);
  assert.match(notice, /device credential/i);
  assert.match(notice, /Wi-Fi adapter.*same network/i);
  assert.equal(calls.findLast(([op]) => op === "receiving_prepare")[1].value, device.address);
  assert.ok(!lines.includes(ready.message));
});

test("no supported IPv4 explains why and lets the user switch to private HTTPS", async () => {
  const { lines, calls } = await flow(["lan", "direct", "https", link, "auto"], [
    { interfaces: [] }, ts, plan, ready,
  ]);
  assert.match(lines.join(" "), /IPv4/);
  assert.ok(!lines.some(line => line.includes("Which local Wi-Fi address")));
  assert.deepEqual(calls.slice(0, 3), [
    ["lan_interfaces", undefined],
    ["tailscale_preflight", { receiver_port: 8765 }],
    ["receiving_plan", { route: "https", value: link }],
  ]);
});

test("an unmanaged receiver is left alone and a stopped receiver stays stopped", async () => {
  for (const state of ["ambiguous", "retained", "unowned_existing", "historical_preview", "incompatible"]) {
    const { calls, started } = await flow([], [], state);
    assert.deepEqual(calls, []);
    assert.equal(started, false);
  }
  const stopped = await flow([], [{ state: "stopped", message: "Receiving is currently stopped.", command: "health-bridge start" }], "saved");
  assert.deepEqual(stopped.calls.map(([op]) => op), ["receiving_status"]);
  assert.equal(stopped.started, false);
  assert.ok(stopped.lines.includes("health-bridge start"));
});

test("Tailscale choices distinguish reuse, installation and actionable checks", () => {
  for (const [state, title] of [["borrowed","Already active"], ["owned","Already active"], ["route_required","Detected"], ["missing","Private VPN"], ["signed_out","Private VPN"]]) {
    assert.equal(tailscaleChoice({ state })[3], title);
  }
});

test("guided protocol rejects forged state, extra fields and control characters", () => {
  const operation = "receiving_plan";
  const read = result => decode(Buffer.from(JSON.stringify({ schema_version: 1, operation, result })), 0, operation, "test");
  const result = { state: "plan", message: "", command: "", snapshot: plan.snapshot,
    background: true, linger: "", serve: "", health: "" };
  assert.deepEqual(read(result), result);
  for (const changes of [{ state: "ready" }, { snapshot: "" }, { extra: 1 }, { message: "\x1b[2J" }]) {
    assert.throws(() => read({ ...result, ...changes }), OperationError);
  }
});

test("manual receiving defers Serve until the local receiver is running", async () => {
  const { calls } = await flow(["direct", "tailscale", "manual", "retry", "grant"], [
    ts, { ...plan, serve: "synthetic.demo.ts.net" },
    { state: "manual", message: "Run in terminal", command: "receiver start" },
    { ...plan, state: "resume", background: false, serve: "synthetic.demo.ts.net" }, ready,
  ]);
  const commits = calls.filter(([name]) => name === "receiving_prepare");
  assert.equal(commits[0][1].serve_confirmed, false);
  assert.equal(commits[0][1].grant_confirmed, false);
  assert.equal(commits[1][1].serve_confirmed, true);
});

test("long addresses stay in the same field and never reach Python", async () => {
  const long = "x".repeat(2049);
  const { calls, lines } = await flow(["direct", "https", long, link, "auto"], [ts, plan, ready]);
  assert.equal(calls.filter(([op]) => op === "receiving_plan").length, 1);
  assert.equal(calls.findLast(([op]) => op === "receiving_prepare")[1].value, link);
  assert.ok(lines.some(line => line.includes("2,048")));
});

test("Back at Serve confirmation acknowledges the saved manual checkpoint", async () => {
  const { lines, calls } = await flow(["direct", "tailscale", "manual", "retry", "back"], [
    ts, { ...plan, serve: "synthetic.demo.ts.net" },
    { state: "manual", message: "Run in terminal", command: "receiver start" },
    { ...plan, state: "resume", background: false, serve: "synthetic.demo.ts.net" },
  ]);
  assert.match(lines.at(-1), /Setup paused/);
  assert.ok(!lines.includes("No changes made."));
  assert.equal(calls.filter(([op]) => op === "receiving_prepare").length, 1);
});

test("Back also preserves the saved message in a later guided session", async () => {
  const { lines, calls } = await flow(["back"], [
    { ...plan, state: "resume", background: false, serve: "synthetic.demo.ts.net" },
  ], "interrupted");
  assert.match(lines.at(-1), /Setup paused/);
  assert.deepEqual(calls.map(([name]) => name), ["receiving_plan"]);
});

test("a saved receiver with existing devices gets only receiver-level status", async () => {
  const status = {
    state: "running", message: "Receiving is running", details: ["Paired phones · 1", "Last sync · just now"],
    doctor: "health-bridge doctor", add: "health-bridge devices add", connect: "health-bridge connect",
  };
  const { lines, calls } = await flow([], [status, { state: "existing_devices", command: status.doctor }], "saved");
  assert.deepEqual(calls.map(([name]) => name), ["receiving_status", "pairing_observe"]);
  for (const line of [status.message, ...status.details, status.doctor, status.add, status.connect]) {
    assert.ok(lines.includes(line), line);
  }
  assert.doesNotMatch(lines.join(" "), /this iPhone|Received a batch|You're paired/);
});

test("a QR capacity error stays at the HTTPS field and only prepares the corrected path", async () => {
  const long = "https://receiver.internal" + "/abcde".repeat(120) + "/v1/batches";
  const { lines, calls } = await flow(["direct", "https", long, link, "auto"], [
    ts, { state: "invalid", message: "URL too long for a QR code." }, plan, ready,
  ]);
  assert.ok(lines.some(line => line === "edit " + long));
  assert.deepEqual(calls.filter(([op]) => op === "receiving_prepare").map(([, params]) => params.value), [link]);
});

test("only a Mac offers the opt-in Cloud choice", () => {
  for (const host of ["Linux", "Other"]) assert.equal(connections(host).length, 2);
  assert.deepEqual(connections("macOS").map(([value]) => value), ["direct", "cloud", "lan"]);
  assert.deepEqual(connections("macOS")[1], ["cloud", "Cloud sync (Beta)",
    "iCloud relay via signed Mac helper", "iCloud Beta"]);
});

test("Cloud consent is scoped separately for the local helper and LaunchAgent", async () => {
  const consent = { state: "consent", message: "Confirm", snapshot: "c".repeat(64) };
  const helper = { state: "ready", message: "Helper ready" };
  const cloud = { state: "ready", message: "Cloud receiving ready" };
  const { calls, lines } = await flow(["cloud", "/packet", "install", "start", "pause"], [
    { state: "missing" }, consent, helper, { ...consent, snapshot: plan.snapshot }, cloud,
    { state: "empty", native: true, desktop: true }, { state: "pending", desktop: true, native: true, expires: "2026-12-26T12:00:00Z" },
  ], "fresh", "macOS");
  assert.deepEqual(calls.map(([name]) => name), ["helper_check", "helper_check", "helper_install",
    "cloud_plan", "cloud_prepare", "pairing_observe", "pairing_prepare"]);
  assert.deepEqual(calls[2][1], { folder: "/packet", snapshot: consent.snapshot, confirmed: true });
  assert.deepEqual(calls[4][1], { snapshot: plan.snapshot, confirmed: true });
  assert.doesNotMatch(lines.join(" "), /Safari|manual code|batch URL/);
});

test("declining a helper does not install or prepare a receiver", async () => {
  const { calls } = await flow(["/packet", "back"], [
    { state: "cloud" }, { state: "missing" }, { state: "consent" },
  ], "interrupted", "macOS");
  assert.deepEqual(calls.map(([name]) => name), ["receiving_plan", "helper_check", "helper_check"]);
});

test("an interrupted Mac setup never offers Cloud or runs a helper on Linux", async () => {
  const { lines, calls, code } = await flow([], [
    { state: "cloud", message: "Resume Cloud sync on this Mac." },
  ], "interrupted", "Linux");
  assert.equal(code, 1);
  assert.deepEqual(calls.map(([op]) => op), ["receiving_plan"]);
  assert.match(lines.join(" "), /original computer/);
  assert.doesNotMatch(lines.join(" "), /Cloud|Mac/);
});

test("reuse bypasses activation consent, manual receiving never suggests linger", async () => {
  for (const state of ["owned", "borrowed"]) {
    const target = "http://127.0.0.1:8765";
    const { calls, lines } = await flow(["direct", "tailscale", "manual"], [
      { ...ts, state, target }, { ...plan, linger: "optional command" }, ready,
    ]);
    assert.ok(!lines.includes("optional command"));
    assert.ok(!lines.some(line => line.startsWith("Enable private")));
    assert.equal(calls.find(([op]) => op === "receiving_prepare")[1].serve_confirmed, false);
    if (state === "borrowed") {
      const beforeChoice = lines.slice(0, lines.indexOf("How should receiving run?"));
      assert.equal(beforeChoice.find(line => line.startsWith("Using existing private Tailscale Serve")),
        `Using existing private Tailscale Serve (${target}) — stays under its current owner. ` +
        "Ensure TCP 8443 is restricted to your devices.");
    } else assert.doesNotMatch(lines.join(" "), /current owner/i);
  }
});

test("a changed borrowed listener never gets a success message or a setup write", async () => {
  const { code, calls, lines, started } = await flow(["direct", "tailscale"], [
    { ...ts, state: "borrowed", target: "http://127.0.0.1:8765" },
    { state: "conflict", message: "Route changed." },
  ]);
  assert.equal(code, 1);
  assert.equal(started, false);
  assert.ok(lines.includes("Route changed."));
  assert.doesNotMatch(lines.join(" "), /Using existing private Tailscale Serve/);
  assert.deepEqual(calls.map(([op]) => op), ["tailscale_preflight", "receiving_plan"]);
});

test("saved manual receiver offers exact command before opening any invitation", async () => {
  const command = "'/tmp/Bridge CLI/bin/health-bridge' receiver start --db '/tmp/my db' --host 127.0.0.1 --port 8765";
  const manual = { state: "manual", message: "Keep it open. Press Ctrl+C there to stop.", command };
  const result = await flow(["retry", "exit"], [manual, manual], "saved");
  assert.deepEqual(result.calls.map(([op]) => op), ["receiving_status", "receiving_status"]);
  assert.equal(result.lines.filter(line => line === command).length, 2);
  assert.match(result.lines.join(" "), /Ctrl\+C/);
  assert.equal(result.code, 0);
});
