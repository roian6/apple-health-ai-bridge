import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import test from "node:test";
import { stripVTControlCharacters } from "node:util";
import { maintenanceScreen, maintenanceWarning, deviceScreen, cancellation, diagnosisLines, doctorOutros, installations, label, noteBody, wrap } from "./ui.mjs";

test("strip terminal escapes, line breaks and direction overrides", () => {
  assert.equal(label("\x1b[31mMac\x1b[0m\n\r\u202e\u0000\x7f"), "Mac");
  assert.equal(label("\x1b]0;title\x07Linux"), "Linux");
});

for (const columns of [52, 80]) {
  test("note paragraphs keep alignment at " + columns, () => {
    const notice = "Local stdio runs on the computer storing the database. A remote laptop or cloud agent cannot use these paths.";
    const rows = noteBody("Config:   /work/test.json\n\n" + notice, columns).split("\n");
    assert.deepEqual(rows.slice(0, 2), ["Config:   /work/test.json", ""]);
    assert.equal(rows.slice(2).join(" "), notice);
    assert.ok(rows.every(row => row === row.trim() && row.length <= columns - 8));
  });

  test(`computer-first copy fits ${columns} columns with Clack guide`, () => {
    const intro = "Connect your iPhone to this computer to store Apple Health data privately.";
    const rows = wrap(intro, columns).split("\n");
    assert.equal(rows.length, columns === 52 ? 2 : 1);
    assert.equal(rows.join(" "), intro);
    assert.ok(rows.every(row => row.length <= columns - 4));
  });
}

test("redirected input never starts an interactive check", () => {
  const result = spawnSync(process.execPath, ["health-bridge.mjs"], {
    cwd: import.meta.dirname, encoding: "utf8", env: { NO_COLOR: "1" },
  });
  assert.equal(result.status, 2);
  assert.equal(result.stdout, "");
  assert.equal(result.stderr, "Guided setup needs a terminal.\n");
  for (const action of ["connect", "disconnect", "doctor", "devices"]) {
    const cmd = spawnSync(process.execPath, ["health-bridge.mjs", "python", "version", "help", "resume", action, ""], {
      cwd: import.meta.dirname, encoding: "utf8",
    });
    assert.equal(cmd.status, 2);
    assert.ok(cmd.stderr.includes("health-bridge " + action + " "));
    assert.doesNotMatch(cmd.stderr, /setup/);
  }
});

test("setup distinguishes fresh, saved and separately managed receivers", () => {
  assert.equal(installations.fresh, "Not set up yet");
  assert.match(installations.saved, /Saved setup/);
  assert.match(installations.unowned_existing, /Managed separately/);
  for (const title of Object.values(installations)) assert.ok(title.length <= 48);
});

for (const width of [52, 80]) {
  test(`doctor facts stay human-readable at ${width} columns`, () => {
    const rows = diagnosisLines({
      headline: "Receiver may be stopped",
      details: ["Last active · 8m ago", "Last sync · 12m ago", "Paired phones · 1"],
    }, width).map(stripVTControlCharacters);
    assert.ok(rows.every(line => line.length <= width - 4));
    assert.match(rows[0], /may be stopped/);
    assert.equal(rows.length, 4);
  });
}

test("doctor closes each observation with a human status", () => {
  assert.deepEqual(doctorOutros, {
    success: "Everything looks healthy.",
    info: "Read-only check complete.",
    warning: "Action needed above.",
    error: "Action needed above.",
  });
});

test("cancellation distinguishes saved work from a clean exit", () => {
  assert.equal(cancellation(false), "No changes made.");
  assert.equal(cancellation(true, "health-bridge setup", false, 52), "Setup paused. Run health-bridge setup\n   to continue.");
  const long = "'/opt/" + "a b ".repeat(18) + "/health-bridge' setup";
  assert.equal(cancellation(true, long, false, 52).split("\n")[1], long);
  assert.equal(cancellation(true, "health-bridge setup"), "Setup paused. Run health-bridge setup to continue.");
  assert.equal(cancellation(true, "'/path with spaces/health-bridge' setup"),
    "Setup paused. Run '/path with spaces/health-bridge' setup to continue.");
});

test("long dynamic labels wrap without an empty leading line", () => {
  const host = "host".repeat(22) + ".ts.net:8443";
  const lines = wrap(host, 52).split("\n");
  assert.equal(lines.join(""), host);
  assert.ok(lines.every(row => row.length > 0 && row.length <= 48));
});

test("device removal defaults to keeping the selected phone", async () => {
  const id = "a123456789ab", snapshot = "a".repeat(64);
  const devices = [{ id, active: true, label: "iPhone" }];
  for (const confirm of [false, true]) {
    const calls = [], lines = [];
    const ui = {
      info: line => lines.push(line),
      pick: (question, options) => {
        assert.equal(question, "Remove access for iPhone (" + id + ")?");
        assert.equal(options[0][0], "cancel");
        return confirm ? "remove" : "cancel";
      },
      end: (message, code) => { lines.push(message); return code; },
    };
    const result = await deviceScreen("remove", id, ui, (op, params) => {
      calls.push([op, params]);
      return op === "devices" ? { state: "owned", devices, snapshot } : { state: "removed" };
    }, {});
    assert.equal(result, 0);
    assert.match(lines[0], /Local health records and Apple Health data are preserved/);
    if (confirm) assert.deepEqual(calls[1], ["remove_device", { device_id: id, snapshot, confirmed: true }]);
    else assert.equal(calls.length, 1);
  }
});

test("device add scopes all pairing operations to the added phone", async () => {
  const calls = [];
  const resume = "'/opt/Bridge CLI/health-bridge' devices add";
  const ui = { info() {}, pairingHeader() {}, pick: () => "pause", pause: (code = 0) => {
    assert.equal(cancellation(true, resume, true), "Paused. Run " + resume + " to continue adding your iPhone.");
    return code;
  } };
  const check = (op, params) => {
    calls.push([op, params]);
    if (op === "devices") return { state: "owned", devices: [{ active: true }] };
    if (op === "receiving_status") return { state: "running" };
    assert.equal(params.added, true);
    return { state: op === "pairing_observe" ? "empty" : "pending", desktop: true, snapshot: "a".repeat(64) };
  };
  assert.equal(await deviceScreen("add", "", ui, check, {}, resume), 0);
  assert.deepEqual(calls.map(([op]) => op), ["devices", "receiving_status", "pairing_observe", "pairing_prepare"]);
});

test("device list hides cancelled mappings retained for removal", async () => {
  const lines = [];
  const ui = { phones: rows => lines.push(...rows), end: (_, code) => code };
  const devices = [
    { id: "a".repeat(12), label: "iPhone", active: false },
    { id: "b".repeat(12), label: "iPhone", active: true },
  ];
  const check = () => ({ state: "owned", devices });
  assert.equal(await deviceScreen("devices", "", ui, check, {}), 0);
  assert.deepEqual(lines, [devices[1]]);
});

test("an explicit receiver path is sent only to the read-only device list", async () => {
  const db = "/private/other receiver.sqlite";
  const ui = { info() {}, end: (_, code) => code };
  const check = (operation, params) => {
    assert.equal(operation, "devices");
    assert.deepEqual(params, { db });
    return { state: "external", devices: [] };
  };
  assert.equal(await deviceScreen("devices", db, ui, check, {}), 0);
});

test("interrupted Direct setup offers verification before device access", async () => {
  const setup = "'/opt/Bridge CLI/health-bridge' setup";
  for (const mode of ["devices", "add", "remove"]) {
    const lines = [];
    const ui = { warn: line => lines.push(line), nextStep: (...rows) => lines.push(...rows), end: (_, code) => code };
    const check = op => {
      assert.equal(op, "devices");
      return { state: "verification_pending", devices: [], snapshot: "" };
    };
    const adding = mode === "add";
    assert.equal(await deviceScreen(mode, adding ? setup : "", ui, check, {}, adding ? "health-bridge devices add" : setup), 1);
    assert.deepEqual(lines, ["Setup was interrupted.", "Run setup to finish route verification.", setup]);
  }
});

test("empty device lists suggest the resolved setup command", async () => {
  const lines = [];
  const ui = { info: line => lines.push(line), nextStep: (...rows) => lines.push(...rows), end: (_, code) => code };
  const command = "'/opt/Bridge CLI/health-bridge' setup";
  const check = () => ({ state: "owned", devices: [] });
  assert.equal(await deviceScreen("devices", "", ui, check, {}, command), 0);
  assert.deepEqual(lines, ["No phones paired yet.", "Run setup to pair your iPhone.", command]);
});

for (const [action, safe, result] of [
  ["update", "Cancel", "updated"],
  ["uninstall", "Keep setup", "removed"],
  ["restore", "Keep uninstalled for now", "restored"],
]) {
  test(action + " defaults to keeping settings and binds consent to the preview", async () => {
    for (const consent of [false, true]) {
      const calls = [], lines = [], session = {};
      const plan = { action, state: "preview", message: "Review", changes: ["Exact item"], kept: ["Database"],
        outcomes: [], hint: "", snapshot: "a".repeat(64) };
      const ui = {
        wait: () => () => {}, success() {}, info: text => lines.push(text),
        note: (text, title) => {
          assert.notEqual(title, "Restore receiving");
          lines.push(text);
        },
        pick: (_, choices) => {
          assert.equal(choices[0][1], safe);
          assert.ok(lines.includes("Exact item"));
          return choices[Number(consent)][0];
        },
        end: (title, code) => { lines.push(title); return code; },
      };
      const check = (op, params) => {
        calls.push([op, params]);
        if (op === "maintenance_plan") return plan;
        assert.equal(session.maintenance, action);
        return { ...plan, state: result, snapshot: "" };
      };
      await maintenanceScreen(action, ui, check, session);
      assert.deepEqual(calls[0], ["maintenance_plan", { action }]);
      if (!consent) {
        assert.equal(calls.length, 1);
        assert.equal(lines.at(-1), "No changes made.");
      } else {
        assert.deepEqual(calls[1], ["maintenance_apply", { action, confirmed: true, snapshot: plan.snapshot }]);
        if (action === "restore") assert.equal(session.started, true);
        if (action === "uninstall") {
          assert.equal(lines.filter(line => line === "Database").length, 1);
          assert.ok(lines.includes("Your health database and paired phones were kept."));
        }
      }
    }
  });

  test(action + " cancellation after confirmation never promises unchanged settings", async () => {
    const session = {};
    const ui = { wait: () => () => {}, note() {}, info() {}, pick: () => "apply" };
    await assert.rejects(maintenanceScreen(action, ui, op => {
      if (op === "maintenance_plan") return { action, state: "preview", changes: [], kept: [] };
      throw Object.assign(new Error("Cancelled"), { code: 130 });
    }, session), { code: 130 });
    assert.equal(session.maintenance, action);
    assert.match(maintenanceWarning(action), /Changes may have started/);
  });
}

test("devices add with no active phones offers setup or a first pairing", async () => {
  const lines = [];
  const ui = { info: line => lines.push(line), warn: line => lines.push(line),
    nextStep: (_, command) => lines.push(command), pause: () => 0, end: (_, code) => code,
    pick: (_, options) => { assert.equal(options[0][1], "Pair a new iPhone"); return "pause"; } };
  const setup = "'/opt/My Bridge/bin/health-bridge' setup";
  assert.equal(await deviceScreen("add", setup, ui, () => ({ state: "fresh", devices: [] }), {}), 1);
  assert.equal(lines.at(-1), setup);
  const replies = [{ state: "owned", devices: [{ active: false }] }, { state: "running" }, { state: "inactive" }];
  assert.equal(await deviceScreen("add", setup, ui, () => replies.shift(), {}), 0);
  assert.equal(lines.at(-1), "Pair an iPhone to this receiver.");
  assert.doesNotMatch(lines.join(" "), /primary pairing stays/);
});
