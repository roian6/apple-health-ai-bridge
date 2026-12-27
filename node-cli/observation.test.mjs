import assert from "node:assert/strict";
import test from "node:test";
import { observeTransfer, pair } from "./pairing.mjs";

const view = { state: "shown", snapshot: "a".repeat(64), command: "health-bridge doctor" };
async function observe(states) {
  let clock = 0;
  const lines = [];
  const log = line => lines.push(line);
  const ui = { pairingHeader() {}, pause: (code = 0) => code, safari() {}, wait: line => { log(line); return () => {}; }, info: log, success: log };
  const result = await observeTransfer(view, ui, async key => {
    assert.equal(key, "pairing_observe");
    assert.ok(states.length);
    return { ...view, state: states.shift() };
  }, { now: () => clock, sleep: async () => { clock += 1000; }, budget: 2000 });
  return { result, lines };
}

test("redemption starts a new full observation budget and reports once", async () => {
  const { result, lines } = await observe(["pending", "paired", "paired", "received"]);
  assert.equal(result.state, "received");
  assert.equal(lines.filter(line => line === "iPhone paired! Waiting for first health data…  (P pause)").length, 1);
  assert.ok(lines.some(line => line.includes("Allow Health Access")));
  assert.ok(lines.some(line => line.includes("Waiting for first health data")));
});

test("silence never resets a phone or diagnoses permissions", async () => {
  assert.equal((await observe(["pending", "pending"])).result.state, "timeout");
  assert.equal((await observe(["paired", "paired", "paired"])).result.state, "paired");
  assert.equal((await observe(["pending", "inactive"])).result.state, "inactive");
});

const status = { state: "running", message: "Receiving is running", phones: 1,
  details: ["Last sync · 5m ago", "Paired phones · 1"],
  doctor: "health-bridge doctor", add: "health-bridge devices add", connect: "health-bridge connect" };

test("returning after pairing or restore shows labelled actions, never a first-transfer celebration", async () => {
  for (const state of ["paired", "received", "existing_devices", "inactive"]) {
    const lines = [], calls = [];
    const show = (...rows) => lines.push(...rows);
    const ui = { info: show, command: show, success: show, end: (_, code) => code };
    const result = await pair({ ...view, state }, ui, async (name, args) => {
      calls.push(name);
      if (name === "receiving_status") return status;
      assert.deepEqual(args, { snapshot: view.snapshot, confirmed: true });
      return { ...view, state };
    });
    assert.equal(result, 0);
    assert.deepEqual(calls, state === "received" ? ["receiving_status", "pairing_finish", "receiving_status"] : ["receiving_status"]);
    assert.deepEqual(lines.slice(0, 3), [status.message, ...status.details]);
    assert.deepEqual(lines.slice(-6), ["Check status", status.doctor, "Add another iPhone", status.add, "Connect an AI client", status.connect]);
    assert.doesNotMatch(lines.join(" "), /All set!|First health data|AI client setup is separate|denied|HTTP 202/);
  }
});

test("a live receipt revoked before cleanup cannot produce a paired outro", async () => {
  const lines = [], calls = [];
  const log = message => lines.push(message);
  const ui = { pairingHeader() {}, pause: (code = 0) => code, safari() {}, info: log, warn: log, success: log, wait: () => () => {}, end: (title, code) => { log(title); return code; } };
  const code = await pair({ ...view, state: "pending" }, ui, async name => {
    calls.push(name);
    return { ...view, state: { pairing_present: "shown", pairing_observe: "received", pairing_finish: "inactive" }[name] };
  });
  assert.deepEqual(calls, ["pairing_present", "pairing_observe", "pairing_finish"]);
  assert.equal(code, 1);
  assert.match(lines.join(" "), /no longer active/);
  assert.doesNotMatch(lines.join(" "), /First health data|You're paired|iPhone paired!/);
});

test("a changed scope or lost evidence invalidates success on rerun", async () => {
  for (const update of [{ snapshot: "b".repeat(64) }, { state: "unavailable" }, { state: "paired" }]) {
    const lines = [];
    const ui = { pairingHeader() {}, pause: (code = 0) => code, safari() {}, warn: message => lines.push(message), end: (title, code) => { lines.push(title); return code; } };
    const received = { ...view, state: "received" };
    assert.equal(await pair(received, ui, async () => ({ ...received, ...update }), { status }), 1);
    assert.match(lines.join(" "), /cannot verify|could not be verified/i);
    assert.doesNotMatch(lines.join(" "), /You're paired/);
  }
});

test("new pairing offers connect without starting a client picker", async () => {
  const steps = [];
  const ui = { pairingHeader() {}, pause: (code = 0) => code, safari() {}, info() {}, success() {}, wait: () => () => {}, nextStep: (hint, command) => steps.push(hint, command), end: (_, code) => code };
  const calls = [];
  const check = async name => {
    calls.push(name);
    if (name === "receiving_status") return status;
    return { ...view, connect: "health-bridge connect", state: name === "pairing_present" ? "shown" : "received" };
  };
  assert.equal(await pair({ ...view, state: "pending" }, ui, check), 0);
  assert.deepEqual(calls, ["pairing_present", "pairing_observe", "pairing_finish", "receiving_status"]);
  assert.deepEqual(steps, ["Connect Claude, Codex, Antigravity, Cursor, or another AI:", "health-bridge connect"]);
});

test("stopped receivers cannot celebrate historical transfers", async () => {
  const lines = [];
  const ui = { warn: text => lines.push(text), nextStep: (_, command) => lines.push(command), end: (_, code) => code };
  const result = await pair({ ...view, state: "received" }, ui, async op => {
    assert.equal(op, "receiving_status");
    return { state: "stopped", message: "Receiving is currently stopped.", command: "health-bridge start" };
  });
  assert.equal(result, 1);
  assert.deepEqual(lines, ["Receiving is currently stopped.", "health-bridge start"]);
});

for (const previous of ["empty", "inactive", "pending"]) {
  for (const proceed of [false, true]) {
    test("inactive primary with zero live phones, added scope " + previous + ", confirm " + proceed, async () => {
      const lines = [], calls = [];
      const ui = {
        info: line => lines.push(line), pause: () => 0, pairingHeader: () => lines.push("QR"),
        pick: (_, options) => {
          if (options[0][0] !== "new") return "pause";
          assert.equal(options[0][1], "Pair a new iPhone");
          return proceed ? "new" : "pause";
        },
      };
      const check = async (op, input) => {
        calls.push(op);
        if (op === "receiving_status") return { ...status, phones: 0 };
        assert.equal(input.added, true);
        if (op === "pairing_prepare") {
          assert.equal(input.snapshot, "b".repeat(64));
          assert.equal(input.confirmed, true);
          assert.equal(input.another, previous === "inactive");
        }
        return { state: op === "pairing_observe" ? previous : "pending", desktop: true,
          expires: "2026-12-27T01:45:00Z", snapshot: "b".repeat(64) };
      };
      assert.equal(await pair({ ...view, state: "inactive" }, ui, check), 0);
      assert.equal(lines[0], "No active phones are paired.");
      assert.equal(calls.includes("pairing_prepare"), proceed && previous !== "pending");
      assert.equal(lines.includes("QR"), proceed || previous === "pending");
    });
  }
}

for (const state of ["manual", "stopped", "unavailable", "failed"]) {
  test("a confirmed transfer survives a final receiver check of " + state, async () => {
    const lines = [], calls = [];
    const log = line => lines.push(line);
    const ui = {
      pairingHeader() {}, wait: () => () => {}, success: log, info: log, warn: log,
      nextStep: (hint, command) => lines.push(hint, command),
      end: (message, code) => { log(message); return code; },
    };
    const command = state === "manual"
      ? "'/opt/Health Bridge/bin/health-bridge' receiver start --db '/private/my db' --host 127.0.0.1 --port 8765"
      : state === "stopped" ? "health-bridge start" : view.command;
    const check = async (op, args) => {
      calls.push(op);
      if (op === "receiving_status") {
        assert.equal(args, undefined);
        if (state === "failed") throw new Error("Status unavailable");
        return { state, command };
      }
      return { ...view, connect: status.connect, state: op === "pairing_present" ? "shown" : "received" };
    };
    const result = await pair({ ...view, state: "pending" }, ui, check, { status });
    assert.deepEqual(calls, ["pairing_present", "pairing_observe", "pairing_finish", "receiving_status"]);
    assert.equal(result, 1);
    assert.equal(lines[0], "First health data received from your iPhone!");
    assert.match(lines[1], /future syncs/i);
    assert.equal(lines.at(-2), command);
    assert.doesNotMatch(lines.join(" "), /All set!|health-bridge connect|Last transfer confirmed/);
  });
}
