import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { resolve } from "node:path";
import test, { after } from "node:test";
import { decode, OperationError, request } from "./operations.mjs";

const home = mkdtempSync(resolve(tmpdir(), "bridge-node-"));
process.env.HOME = home;
delete process.env.XDG_CONFIG_HOME;
after(() => rmSync(home, { recursive: true, force: true }));

const python = resolve(import.meta.dirname, "../.venv/bin/python");
const version = execFileSync(python, ["-I", "-c", "import health_bridge; print(health_bridge.__version__)"], { encoding: "utf8" }).trim();
const operation = "computer_readiness";
const header = { schema_version: 1, operation };
const result = { host: "Linux", tty: true, ssh: false, python: "3.11", installation: "fresh" };
const frame = JSON.stringify({ ...header, result });
const parse = (body, code = 0) => decode(Buffer.from(body), code, operation, version);

test("isolated child negotiates the installed revision and reads only host facts", async () => {
  const { signal } = new AbortController();
  const capabilities = await request(python, version, "capabilities", signal);
  assert.deepEqual(capabilities, { version, revision: 1, operations: ["capabilities", operation, "doctor", "lan_interfaces", "route_validate", "route_probe", "tailscale_preflight", "tailscale_activate", "tailscale_rollback", "service_control", "service_logs", "receiving_status", "receiving_plan", "receiving_prepare", "pairing_observe", "pairing_prepare", "pairing_renew", "pairing_present", "pairing_finish", "helper_check", "helper_install", "cloud_plan", "cloud_prepare", "devices", "remove_device", "client_plan", "client_apply", "maintenance_plan", "maintenance_apply"] });
  const facts = await request(python, version, operation, signal);
  assert.equal(facts.tty, false);
  assert.equal(facts.installation, "fresh");
  const doctor = await request(python, version, "doctor", signal);
  assert.equal(doctor.headline, "Not set up yet");
  assert.equal(facts.host, process.platform === "darwin" ? "macOS" : "Linux");
  await assert.rejects(request(python, "mismatch", "capabilities", signal), OperationError);
});

test("kill the active child on cancellation and reject unapproved operations", async () => {
  const controller = new AbortController();
  assert.throws(() => request(python, version, "setup", controller.signal), OperationError);
  assert.throws(() => request("python", version, operation, controller.signal), OperationError);
  const pending = request(python, version, operation, controller.signal);
  controller.abort(130);
  await assert.rejects(pending, OperationError);
});

test("only a single exact, ordered, finite, bounded response is rendered", () => {
  assert.deepEqual(parse(frame), result);
  for (const invalid of [
    "", "null", "{", frame + "\n", frame + frame, "x".repeat(2097153),
    frame.replace('"tty":true', '"tty":false,"tty":true'),
    frame.replace("true", "1e999"), frame.replace("false", "NaN"),
    frame.replace("true", "1"), frame.replace("Linux", "Linux\\u001b"),
    frame.replace("computer_readiness", "capabilities"), frame.replace(":1,", ":2,"),
    JSON.stringify({ result, ...header }), JSON.stringify({ ...header, result, error: "failed" }),
    JSON.stringify({ ...header, result: { ...result, url: "private" } }),
  ]) assert.throws(() => parse(invalid), OperationError);
  assert.throws(() => parse(frame, 1), OperationError);
});

test("error payload and process status must agree", () => {
  for (const [code, error] of [[1, "unavailable"], [2, "invalid_request"], [130, "cancelled"], [143, "terminated"]]) {
    const body = JSON.stringify({ ...header, error });
    assert.throws(() => parse(body, code), { code });
    assert.throws(() => parse(body, 0), { code: 1 });
    assert.throws(() => parse(body, 45), { code: 1 });
  }
});

test("doctor rejects a different result shape and injected terminal escapes", () => {
  const result = { tone: "info", headline: "Not set up yet", details: [], hint: "Review options", command: "health-bridge setup --help" };
  const read = data => decode(Buffer.from(JSON.stringify({ schema_version: 1, operation: "doctor", result: data })), 0, "doctor", version);
  assert.deepEqual(read(result), result);
  for (const changes of [{ db: "private" }, { tone: "unknown" }, { command: "\x1b[31m" }, { details: [4] }]) {
    assert.throws(() => read({ ...result, ...changes }), OperationError);
  }
});

test("pending verification cannot include device or removal data", () => {
  const result = { state: "verification_pending", devices: [], snapshot: "" };
  const read = (result, operation = "devices") =>
    decode(Buffer.from(JSON.stringify({ schema_version: 1, operation, result })), 0, operation, version);
  assert.deepEqual(read(result), result);
  assert.throws(() => read({ ...result, snapshot: "a".repeat(64) }), OperationError);
  assert.throws(() => read({ ...result, devices: [{}] }), OperationError);
  assert.throws(() => read(result, "remove_device"), OperationError);
});

test("maintenance plans reject extra fields, controls and mismatched states", () => {
  const op = "maintenance_plan";
  const read = result => decode(Buffer.from(JSON.stringify({ schema_version: 1, operation: op, result })), 0, op, version);
  const plan = { action: "update", state: "preview", message: "Check", changes: ["Installed version"],
    kept: [], outcomes: [], hint: "", snapshot: "b".repeat(64) };
  assert.deepEqual(read(plan), plan);
  for (const changes of [{ action: "unknown" }, { snapshot: "" }, { changes: ["\x1b[2J"] }, { state: "removed", snapshot: "" }, { extra: true }]) {
    assert.throws(() => read({ ...plan, ...changes }), OperationError);
  }
});

test("receiving status is strictly typed and cannot include a private device label", () => {
  const operation = "receiving_status";
  const status = { state: "running", message: "Ready", command: "",
    details: ["Paired phones · 1"], doctor: "health-bridge doctor", add: "health-bridge devices add",
    connect: "health-bridge connect", phones: 1, waiting: true };
  const read = result => decode(Buffer.from(JSON.stringify({ schema_version: 1, operation, result })), 0, operation, version);
  assert.deepEqual(read(status), status);
  for (const change of [{ state: "unknown" }, { label: "private" }, { phones: -1 },
    { waiting: "yes" }, { details: ["\x1b[2J"] }, { command: "start\nstop" }]) {
    assert.throws(() => read({ ...status, ...change }), OperationError);
  }
});
