import assert from "node:assert/strict";
import test from "node:test";
import { addedPhone, expiry, pair, presentationChoices } from "./pairing.mjs";
import { decode, OperationError } from "./operations.mjs";

const pending = { state: "pending", snapshot: "a".repeat(64),
  expires: "2026-12-26T10:00:00Z", desktop: false, columns: 0, rows: 0, command: "health-bridge doctor", native: false, connect: "health-bridge connect" };

function fixture(choices) {
  const lines = [];
  const show = value => lines.push(value);
  const ui = {
    pairingHeader: show, pause: (code = 0) => code, info: show, warn: show, command: show, success: show,
    pick: (_, options) => {
      const value = choices.shift();
      assert.ok(options.some(([choice]) => choice === value));
      return value;
    },
    end: (message, code) => { show(message); return code; },
  };
  return { ui, lines };
}

test("desktop defaults to private HTML, remote choices never include a browser", () => {
  assert.deepEqual(presentationChoices({ ...pending, desktop: true })[0], ["open", "Open QR code (Recommended)"]);
  assert.deepEqual(presentationChoices(pending).map(([id]) => id), ["qr", "manual", "pause"]);
});

test("narrow SSH rechecks the same invitation and never reveals manual data by default", async () => {
  const { ui, lines } = fixture(["qr", "pause"]);
  const methods = [];
  const code = await pair(pending, ui, async (op, args) => {
    assert.equal(op, "pairing_present");
    assert.equal(args.snapshot, pending.snapshot);
    methods.push(args.method);
    return { ...pending, state: "small", columns: 79, rows: 44 };
  });
  assert.equal(code, 0);
  assert.deepEqual(methods, ["qr", "qr"]);
  assert.ok(lines.some(line => line.includes("79 columns and 44 rows")));
  assert.ok(lines.some(line => line.includes("Nothing was reset")));
  assert.ok(!lines.some(line => line.includes("Server")));
});

test("expiry during a resize requires a separate confirmation", async () => {
  const { ui } = fixture(["qr", "pause"]);
  const calls = [];
  await pair(pending, ui, async operation => {
    calls.push(operation);
    return { ...pending, state: calls.length === 1 ? "small" : "renewable" };
  });
  assert.deepEqual(calls, ["pairing_present", "pairing_present"]);
});

test("no unrequested renewal or re-pair on revoked state", async () => {
  for (const state of ["renewable", "conflict", "unavailable"]) {
    const { ui } = fixture(["pause"]);
    await pair({ ...pending, state }, ui, () => assert.fail("unexpected effect"));
  }
});

test("pairing protocol rejects payloads, unknown fields, redraw controls and malformed sizes", () => {
  const operation = "pairing_observe";
  const read = result => decode(Buffer.from(JSON.stringify({ schema_version: 1, operation, result })), 0, operation, "test");
  assert.deepEqual(read(pending), pending);
  for (const changes of [{ invitation_code: "private" }, { qr: "private" }, { rows: -1 }, { command: "\x1b[0m" }, { expires: "bad" }, { state: "shown" }]) {
    assert.throws(() => read({ ...pending, ...changes }), OperationError);
  }
});

test("native QR never falls back to a Direct code", () => {
  for (const state of ["pending", "small", "open_failed"]) {
    for (const desktop of [true, false]) {
      const choices = presentationChoices({ ...pending, native: true, desktop, state });
      assert.ok(!choices.some(([value]) => value === "manual"));
    }
  }
});

test("expiry uses remaining minutes and a clock without seconds", t => {
  const now = Date.parse(pending.expires) - 19.5 * 60000;
  assert.match(expiry(pending.expires, now), /^20 min · \d{1,2}:\d\d\s[AP]M$/);
  t.mock.method(Date.prototype, "toLocaleTimeString", () => { throw new RangeError(); });
  assert.equal(expiry(pending.expires, now + 60000), "19 min · 10:00 UTC");
});

test("small terminals prioritize a code, Safari is only for troubleshooting Direct", () => {
  const small = { ...pending, state: "small" };
  assert.deepEqual(presentationChoices(small).map(([value]) => value), ["manual", "qr", "pause"]);
  assert.equal(presentationChoices({ ...small, desktop: true })[0][1], "Open QR page in browser");
  assert.ok(presentationChoices(pending, true).some(([value]) => value === "safari"));
  assert.ok(!presentationChoices({ ...pending, native: true }, true).some(([value]) => value === "safari"));
});

test("Enter explicitly renews an eligible invitation and leaves Pause available", async () => {
  const { ui } = fixture([]);
  const calls = [];
  ui.pick = (question, options) => {
    if (question === "How would you like to pair?") return "pause";
    assert.equal(question, "Replace it with a new invitation?");
    assert.deepEqual(options.map(([id]) => id), ["renew", "pause"]);
    return options[0][0];
  };
  const result = await pair({ ...pending, desktop: true, state: "renewable" }, ui, (name, inputs) => {
    calls.push([name, inputs]);
    return { ...pending, desktop: true };
  });
  assert.deepEqual(calls, [["pairing_renew", { snapshot: pending.snapshot, confirmed: true }]]);
  assert.equal(result, 0);
});

for (const native of [false, true]) {
  test("added-phone completion keeps the receiver check unscoped and Direct-only, native=" + native, async () => {
    const { ui, lines } = fixture([]);
    ui.wait = () => () => {};
    ui.nextStep = (_, command) => lines.push(command);
    const calls = [];
    const check = addedPhone((op, params) => {
      calls.push([op, params]);
      if (op === "receiving_status") return { state: "running" };
      return { ...pending, native, state: op === "pairing_present" ? "shown" : "received" };
    });
    assert.equal(await pair({ ...pending, native }, ui, check, { adding: true }), 0);
    const operations = ["pairing_present", "pairing_observe", "pairing_finish"];
    if (!native) operations.push("receiving_status");
    assert.deepEqual(calls.map(([op]) => op), operations);
    for (const [op, params] of calls) {
      if (op === "receiving_status") assert.equal(params, undefined);
      else assert.equal(params.added, true);
    }
    assert.equal(lines.some(line => line.includes("The Mac saved")), native);
    assert.ok(lines.includes(pending.connect));
    assert.equal(lines.at(-1), "All set!");
  });
}
