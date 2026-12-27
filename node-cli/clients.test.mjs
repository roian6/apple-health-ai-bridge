import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { resolve } from "node:path";
import test from "node:test";
import { catalog, clients, pathIssue } from "./clients.mjs";
import { decode, OperationError } from "./operations.mjs";
import { clientCancellation, noteBody, wrap } from "./ui.mjs";

const python = resolve(import.meta.dirname, "../.venv/bin/python");
const { entries, ...rules } = JSON.parse(execFileSync(python, ["-I", "-c", `
import json
from health_bridge.connect_adapters import ABSOLUTE, ADAPTERS, MAX_PATH, profile_example
from health_bridge.cli_installation import FileIdentity
from health_bridge.connect_probe import Origin
from health_bridge.connect_profiles import descriptor
origin = Origin(FileIdentity(path="/opt/Bridge Tools/health-bridge", device=1, inode=2),
                FileIdentity(path="/work/My Data/receiver.sqlite", device=1, inode=3))
entries = {key: descriptor(key, adapter, origin) for key, adapter in ADAPTERS.items()
           if adapter.format != "gui"}
print(json.dumps(dict(message=ABSOLUTE, limit=MAX_PATH, entries=entries,
    examples={key: profile_example(key) for key in ADAPTERS})))
`], { encoding: "utf8" }));
const preview = { state: "preview", message: "Save?", path: "/work/settings.json", host: "local",
  entry: JSON.stringify(entries["claude-code"]), notice: "Read-only. Provider may process answers.", backup: "",
  readable: false, empty: null, next_step: "", snapshot: "a".repeat(64) };

async function flow(answers, width = 80, mode = "connect") {
  const calls = [], lines = [], blocks = [], prompts = [], warnings = [];
  const log = line => lines.push(wrap(line, width));
  const ui = {
    columns: width,
    note: (body, title) => { blocks.push([title, body]); lines.push(noteBody(body, width)); },
    info: log, warn: line => { warnings.push(line); log(line); }, wait: () => () => {},
    success: (...rows) => { blocks.push(rows); rows.forEach(log); },
    end: (title, code) => { log(title); return code; },
    pick: (_, options) => {
      const answer = answers.shift();
      assert.ok(options.some(([id]) => id === answer));
      return answer;
    },
    profilePath: (label, previous, example) => {
      prompts.push({ label, previous, example });
      log(label);
      log(previous);
      return answers.shift();
    },
  };
  const check = (name, params) => {
    calls.push([name, params]);
    if (name === "client_plan") return preview;
    assert.ok(lines.some(line => line.includes("Provider")));
    assert.ok(lines.some(line => line.includes(preview.path)));
    return { ...preview, state: "saved", message: "Settings saved.", readable: true, empty: true,
      backup: "/private/backup", next_step: "Reload. AI response unverified." };
  };
  const code = await clients(mode, { host: "Linux" }, rules, ui, check);
  assert.deepEqual(answers, []);
  return { code, lines, calls, blocks, prompts, warnings };
}

for (const width of [52, 80]) {
  test("all file adapters disclose their generated command and database before consent at " + width, async () => {
    assert.equal(Object.keys(entries).length, 16);
    for (const [client, descriptor] of Object.entries(entries)) {
      const answers = catalog.slice(0, 8).some(([id]) => id === client) ? [client] : ["more", client];
      answers.push("custom");
      let planned;
      const ui = {
        columns: width, info() {}, profilePath: () => preview.path,
        note: (body, title) => {
          assert.equal(title, "Planned change");
          planned = noteBody(body, width);
        },
        pick: prompt => {
          if (answers.length) return answers.shift();
          assert.equal(prompt, preview.message);
          assert.ok(planned, client);
          assert.deepEqual(planned.split("\n").slice(2, 6), [
            "Server:   health-bridge (read-only MCP)",
            "Command:  /opt/Bridge Tools/health-bridge",
            "Args:     mcp start",
            "Database: --db /work/My Data/receiver.sqlite",
          ], client);
          assert.doesNotMatch(planned, /private-setting|[{}]/);
          return "cancel";
        },
        end: (_, code) => code,
      };
      const check = (operation, params) => {
        assert.equal(operation, "client_plan");
        assert.equal(params.client, client);
        return { ...preview, entry: JSON.stringify({ ...descriptor, env: { extra: "private-setting" } }) };
      };
      assert.equal(await clients("connect", {}, rules, ui, check), 0);
      assert.ok(planned);
    }
  });

  test("VS Code edits only a relative field before sending at " + width, async () => {
    const result = await flow(["vscode", "custom", "relative.json", preview.path, "apply"], width);
    assert.equal(result.code, 0);
    assert.ok(result.lines.includes(wrap("Use an absolute path, for example /work/.vscode/mcp.json.", width)));
    assert.ok(result.lines.includes("relative.json"));
    assert.deepEqual(result.calls.map(([op]) => op), ["client_plan", "client_apply"]);
    for (const [, args] of result.calls) assert.equal(args.config, preview.path);
    assert.equal(result.calls[1][1].snapshot, preview.snapshot);
    assert.equal(result.calls[1][1].confirmed, true);
    assert.deepEqual(result.blocks.slice(1), [
      ["Settings saved.", preview.path, "Private backup: /private/backup"],
      ["Verified — local health database is readable."],
      ["Next step", "Reload. AI response unverified."],
    ]);
    const output = result.lines.join(" ");
    assert.match(output, /Settings saved.*backup.*Verified.*readable.*No health records yet.*AI response unverified/s);
    assert.ok(result.lines.every(text => text.split("\n").every(line => line.length <= width - 4)));
  });

  test("workspace repairs use a directory example and retain only the invalid field at " + width, async () => {
    const result = await flow(["vscode", "project", "proj", "/work/my-project", "cancel"], width);
    assert.deepEqual(result.prompts, ["", "proj"].map(previous => ({
      label: "Workspace directory", previous, example: "/work/my-project",
    })));
    assert.deepEqual(result.warnings, ["Use an absolute directory path, for example /work/my-project."]);
    assert.deepEqual(result.calls, [["client_plan", {
      client: "vscode", scope: "project", workspace: "/work/my-project", disconnect: false, host: "local",
    }]]);
  });

  test("custom path repair names the selected client's file at " + width, async () => {
    for (const [client, file] of [["codex", "config.toml"], ["opencode", "opencode.json"], ["hermes", "config.yaml"]]) {
      const menu = client === "opencode" ? ["more", client] : [client];
      const chosen = "/work/" + file;
      const result = await flow([...menu, "custom", file, chosen, "cancel"], width);
      assert.equal(result.warnings.length, 1);
      assert.ok(result.warnings[0].includes(file));
      assert.ok(result.warnings[0].includes("/work/"));
      assert.doesNotMatch(result.warnings[0], /\.vscode/);
      assert.equal(result.prompts[1].previous, file);
      assert.ok(result.prompts[1].example.includes(file));
      assert.deepEqual(result.calls, [["client_plan", {
        client, scope: "user", config: chosen, disconnect: false, host: "local",
      }]]);
    }
  });

  test("More names sample clients when space permits and Cherry values stay copyable at " + width, async () => {
    const entry = {
      Name: "health-bridge",
      Command: "/work/" + "tools/".repeat(15) + "bin/health-bridge",
      Arguments: ["mcp", "start", "--db", "/work/" + "my files/".repeat(10) + "health.sqlite"],
    };
    const text = [], commands = [], answers = ["more", "cherry-studio"];
    const ui = {
      columns: width,
      pick: (_, choices) => {
        const answer = answers.shift();
        assert.ok(choices.some(([key]) => key === answer));
        if (answer === "more") {
          const more = choices.find(([key]) => key === "more");
          assert.equal(more[1], width === 52 ? "More supported clients (10 more)" :
            "More supported clients (10 more · ChatGPT, OpenCode, Warp…)");
        }
        return answer;
      },
      success() {}, info: value => text.push(wrap(value, width)),
      note: body => text.push(noteBody(body, width)), command: value => commands.push(value),
      end: (_, code) => code,
    };
    const check = (op, args) => {
      assert.equal(op, "client_plan");
      assert.equal(args.client, "cherry-studio");
      return { ...preview, state: "manual", entry: JSON.stringify(entry), readable: true, next_step: "Open Settings" };
    };
    assert.equal(await clients("connect", { installation: "saved" }, rules, ui, check), 0);
    assert.deepEqual(commands, [entry.Command, ...entry.Arguments]);
    assert.match(text.join(" "), /4 separate arguments/i);
    assert.doesNotMatch(text.join(" "), /tools\/|my files\//);
  });
}

test("unexpected arguments or escaped controls stop the preview before consent", async () => {
  const entry = entries["claude-code"];
  for (const invalid of [
    { ...entry, command: "/opt/\x1b[2Jcli" },
    { ...entry, args: [...entry.args, "extra"] },
    { ...entry, args: ["mcp", "start", "--db", "/home/\nother"] },
  ]) {
    const answers = ["claude-code", "user"];
    const ui = {
      pick: () => answers.shift() ?? assert.fail("unexpected confirmation"),
      note: () => assert.fail("unsafe preview"),
    };
    const check = op => {
      assert.equal(op, "client_plan");
      return { ...preview, entry: JSON.stringify(invalid) };
    };
    await assert.rejects(clients("connect", {}, rules, ui, check), /Invalid local MCP command/);
  }
});

test("fresh connect points to setup before any app, profile or host selection", async () => {
  const setup = "'/opt/Health Bridge/bin/health-bridge' setup";
  const lines = [];
  const ui = {
    pick: () => assert.fail("no picker before a database exists"),
    warn: text => lines.push(text),
    nextStep: (hint, command) => lines.push(hint, command),
    end: (message, code) => { lines.push(message); return code; },
  };
  const check = () => assert.fail("no profile operation before a database exists");
  const code = await clients("connect", { installation: "fresh", ssh: true }, { ...rules, setup }, ui, check);
  assert.equal(code, 1);
  assert.deepEqual(lines, ["No receiver database yet.", "Set up receiving first.", setup, "No changes made."]);
});

for (const scope of ["user", "project"]) {
  test("OpenCode " + scope + " ambiguity offers exact file selection before consent", async () => {
    const config = "/work/team/opencode.jsonc";
    const workspace = "/work/team";
    const choices = ["more", "opencode", scope, "local", "custom", "apply"];
    const calls = [], messages = [];
    const ui = {
      columns: 52,
      pick: (_, options) => {
        const picked = choices.shift();
        const option = options.find(([key]) => key === picked);
        assert.ok(option, "missing " + picked);
        if (picked === "custom") assert.equal(option[1], "Choose the exact file now");
        if (picked === "local") assert.equal(options[0][0], "other");
        return picked;
      },
      warn: line => messages.push(line), info: line => messages.push(line),
      profilePath: label => label === "Workspace directory" ? workspace : config,
      wait: () => () => {}, success() {}, note() {}, end: (_, code) => code,
    };
    const check = (op, args) => {
      calls.push([op, args]);
      if (calls.length === 1) {
        assert.equal(choices[0], "custom");
        return { ...preview, state: "invalid", message: "Multiple OpenCode files: opencode.json and opencode.jsonc." };
      }
      return { ...preview, path: config, state: op === "client_plan" ? "preview" : "saved" };
    };
    assert.equal(await clients("connect", { installation: "saved", ssh: true }, rules, ui, check), 0);
    assert.deepEqual(choices, []);
    assert.match(messages.join(" "), /opencode\.json\b.*opencode\.jsonc/);
    if (scope === "project") assert.match(messages.join(" "), /do not commit/i);
    const initial = { client: "opencode", scope, disconnect: false, host: "local" };
    const exact = { ...initial, scope: "user", config };
    assert.deepEqual(calls, [
      ["client_plan", scope === "project" ? { ...initial, workspace } : initial],
      ["client_plan", exact],
      ["client_apply", { ...exact, confirmed: true, snapshot: preview.snapshot }],
    ]);
  });
}

test("invalid or overlong absolute paths never pass the common rule", () => {
  for (const value of ["../path", "~/file", "/..", "/../x", "/a/..", "//mnt/profile", "/tmp/../x", "/foo\n", "/a\u00a0b", "/a\x1b", "/" + "é".repeat(2500)]) {
    assert.equal(pathIssue(value, rules), rules.message);
  }
  for (const value of ["/a b/path", "/a/..foo", "/dot/.../file", "/tmp/./safe"]) {
    assert.equal(pathIssue(value, rules), "");
  }
});

test("project choice sends the selected workspace and cancellation never writes", async () => {
  for (const client of ["cursor", "vscode", "claude-code"]) {
    const { calls } = await flow([client, "project", "/work space", "cancel"], 80, "disconnect");
    assert.deepEqual(calls, [["client_plan", { client, scope: "project", workspace: "/work space", host: "local", disconnect: true }]]);
  }
});

test("back does not send a partial client selection", async () => {
  const { calls } = await flow(["claude-desktop", "back", "claude-code", "user", "cancel"]);
  assert.equal(calls.length, 1);
  assert.equal(calls[0][1].client, "claude-code");
});

for (const mode of ["connect", "disconnect"]) {
  test(mode + " only reports unchanged settings when the outcome is certain", async () => {
    const unchanged = "No changes applied — review the details above.";
    const inspect = "Check the selected profile — changes may still be present.";
    for (const [phase, state, expected] of [
      ["client_plan", "conflict", unchanged],
      ["client_plan", "unavailable", unchanged],
      ["client_apply", "rolled_back", unchanged],
      ["client_apply", "declined", unchanged],
      ["client_apply", "conflict", inspect],
      ["client_apply", "unavailable", inspect],
      ["client_apply", "invalid", inspect],
    ]) {
      const answers = ["claude-code", "user", "apply"];
      const lines = [];
      const ui = {
        pick: () => answers.shift(), note() {}, wait: () => () => {},
        nextStep: () => assert.equal(phase, "client_plan"),
        warn: message => lines.push(message),
        end: (message, code) => { lines.push(message); return code; },
      };
      const check = op => op === phase ? { state, message: "Check the profile." } : preview;
      assert.equal(await clients(mode, {}, rules, ui, check), 1);
      assert.deepEqual(lines, ["Check the profile.", expected], phase + " " + state);
    }
  });
}

test("client response rejects extra fields and terminal controls", () => {
  const read = result => decode(Buffer.from(JSON.stringify({ schema_version: 1, operation: "client_plan", result })), 0, "client_plan", "");
  assert.deepEqual(read(preview), preview);
  for (const change of [{ raw: "other" }, { path: "/tmp/\x1b" }, { snapshot: "" }, { readable: 1 }]) {
    assert.throws(() => read({ ...preview, ...change }), OperationError);
  }
});

for (const mode of ["connect", "disconnect"]) {
  const client = "claude-code";
  const app = mode === "connect" ? "Connect a local AI app" : "Disconnect a local AI app";
  const profile = mode === "connect" ? "Where should Health Bridge be configured?" : "Which config file do you want to disconnect?";
  const where = "Where does Claude Code run?";
  const inputs = { client, scope: "user", disconnect: mode === "disconnect", host: "local" };

  async function ssh(answers) {
    const sequence = [], lines = [];
    const ui = {
      note: line => lines.push(line), info: line => lines.push(line), success() {}, wait: () => () => {},
      pick: (question, choices) => {
        sequence.push(question);
        if (question === where) {
          assert.deepEqual(choices.map(([value]) => value), ["other", "local", "back"]);
          assert.equal(choices[0][1], "On my laptop or another computer");
          const answer = answers.shift();
          if (answer === "cancel") throw Object.assign(new Error("Cancelled"), { code: 130 });
          return answer === "enter" ? choices[0][0] : answer;
        }
        if (question === app) return client;
        if (question === profile) return "user";
        return "apply";
      },
      end: (message, code) => { lines.push(message); return code; },
    };
    const check = (operation, params) => {
      sequence.push(operation);
      if (operation === "client_plan") {
        assert.deepEqual(params, inputs);
        return preview;
      }
      assert.equal(operation, "client_apply");
      assert.deepEqual(params, { ...inputs, snapshot: preview.snapshot, confirmed: true });
      return { ...preview, state: mode === "connect" ? "saved" : "removed" };
    };
    const code = await clients(mode, { host: "Linux", ssh: true }, rules, ui, check)
      .catch(error => { if (error.code === 130) return 130; throw error; });
    assert.deepEqual(answers, []);
    return { sequence, lines, code };
  }

  test(mode + " over SSH defaults to another computer and never plans", async () => {
    for (const answer of ["enter", "other", undefined]) {
      const result = await ssh([answer]);
      assert.equal(result.code, 0);
      assert.deepEqual(result.sequence, [app, profile, where]);
      assert.equal(result.lines.length, 2);
      assert.match(result.lines[0], /health database.*SSH stdio/);
      assert.equal(result.lines[1], "No changes made.");
    }
  });

  test(mode + " SSH Back repeats profile selection and cancellation never plans", async () => {
    const result = await ssh(["back", "cancel"]);
    assert.equal(result.code, 130);
    assert.deepEqual(result.sequence, [app, profile, where, profile, where]);
    assert.deepEqual((await ssh(["cancel"])).sequence, [app, profile, where]);
  });

  test(mode + " sends local only after the SSH host choice and seeks edit consent", async () => {
    const result = await ssh(["local"]);
    assert.equal(result.code, 0);
    assert.deepEqual(result.sequence, [app, profile, where, "client_plan", preview.message, "client_apply"]);
  });
}

for (const mode of ["connect", "disconnect"]) {
  test(mode + " offers another app or Done without writing", async () => {
    const answers = ["claude-code", "user", "another", "cursor", "user", "done"];
    const apps = [];
    const ui = { info() {}, pick: () => answers.shift(), end: message => message };
    const check = (name, params) => {
      assert.equal(name, "client_plan");
      apps.push(params.client);
      return { state: mode === "connect" ? "matching" : "absent" };
    };
    const title = await clients(mode, {}, rules, ui, check);
    assert.deepEqual(apps, ["claude-code", "cursor"]);
    assert.equal(title, mode === "connect" ? "Already connected." : "Nothing to remove.");
  });

  test(mode + " cancellation is specific to the actual write window", async () => {
    for (const saving of [false, true]) {
      const session = { writing: false };
      const answers = ["claude-code", "user", "apply"];
      const cancel = () => { throw Object.assign(new Error("cancel"), { code: 130 }); };
      const ui = {
        wait: () => () => {},
        note: (text, title) => {
          assert.equal(title, mode === "connect" ? "Planned change" : "Removal preview");
          assert.ok(text.includes(preview.notice) && !text.includes(preview.entry));
        },
        pick: () => {
          assert.equal(session.writing, false);
          if (!saving && answers.length === 1) cancel();
          return answers.shift();
        },
      };
      const check = name => {
        assert.equal(session.writing, name === "client_apply");
        if (name === "client_plan") return preview;
        cancel();
      };
      await assert.rejects(clients(mode, {}, rules, ui, check, session), { code: 130 });
      assert.equal(session.writing, false);
      assert.equal(clientCancellation(session, mode), saving ?
        "Cancelled while saving. Run health-bridge " + mode + " to verify the config." : "No changes made.");
    }
  });
}

for (const mode of ["connect", "disconnect"]) {
  test(mode + " asks for the SSH host before planning any catalog entry", async () => {
    assert.equal(catalog.length, 18);
    for (const [index, [client, name]] of catalog.entries()) {
      for (const local of [false, true]) {
        let confirmed = false, planned = false;
        const ui = {
          info() {}, warn() {}, nextStep() {}, end: (_, code) => code,
          pick: (prompt, choices) => {
            if (prompt.startsWith("Where does")) {
              assert.equal(prompt, "Where does " + name + " run?");
              assert.deepEqual(choices.map(([id]) => id), ["other", "local", "back"]);
              confirmed = local;
              return local ? "local" : choices[0][0];
            }
            if (prompt.endsWith("a local AI app")) {
              assert.equal(choices.length, 9);
              return index >= 8 ? "more" : client;
            }
            if (prompt === "More supported clients") {
              assert.equal(choices.length, 11);
              return client;
            }
            return client === "vscode" ? "custom" : "user";
          },
          profilePath: () => "/work/mcp.json",
        };
        const check = (operation, params) => {
          assert.equal(operation, "client_plan");
          assert.ok(confirmed);
          assert.equal(params.client, client);
          assert.equal(params.host, "local");
          planned = true;
          return { state: "conflict", message: "Fixture" };
        };
        await clients(mode, { host: "macOS", ssh: true }, rules, ui, check);
        assert.equal(planned, local);
      }
    }
  });
}

test("manual setup and removal never send apply, and Back returns to popular clients", async () => {
  for (const mode of ["connect", "disconnect"]) {
    const answers = ["more", "back", "more", "warp"];
    const lines = [];
    const ui = {
      pick: () => answers.shift(), success: line => lines.push(line), info() {},
      command: value => lines.push(value), note: (body, title) => lines.push(title, body), end: line => lines.push(line),
    };
    const entry = JSON.stringify({ mcpServers: { "health-bridge": { command: "/work/cli", args: [] } } });
    await clients(mode, {}, rules, ui, op => {
      assert.equal(op, "client_plan");
      return { state: "manual", readable: true, entry, next_step: "Open Settings" };
    });
    assert.ok(lines.includes("Next step"));
    assert.equal(lines.includes("Local MCP settings"), mode === "connect");
    assert.equal(lines.includes(entry), mode === "connect");
    assert.equal(lines.at(-1), mode === "connect" ? "Manual setup steps shown." : "Manual removal steps shown.");
  }
});

for (const consent of ["cancel", "apply"]) {
  test(`missing entry offers tracking-only cleanup with a safe default: ${consent}`, async () => {
    const lines = [], calls = [], answers = ["claude-code", "user", consent];
    const ui = {
      note: text => lines.push(text), success: text => lines.push(text), wait: () => () => {},
      pick: (_, choices) => {
        if (answers.length === 1) assert.deepEqual(choices.slice(0, 2), [
          ["cancel", "Keep tracking"], ["apply", "Clear tracking only"],
        ]);
        return answers.shift();
      },
      end: (message, code) => { lines.push(message); return code; },
    };
    const check = op => {
      calls.push(op);
      return {
        ...preview, state: op === "client_plan" ? "preview" : "removed", entry: "",
        notice: "The entry is missing. The app may still have access.", message: "Tracking only",
      };
    };
    assert.equal(await clients("disconnect", { host: "Linux" }, rules, ui, check), 0);
    assert.deepEqual(calls, consent === "apply" ? ["client_plan", "client_apply"] : ["client_plan"]);
    assert.match(lines.join(" "), /Leave the profile untouched/);
    assert.match(lines.join(" "), /may still have access/);
    assert.ok(!lines.includes("Disconnected."));
    assert.equal(lines.at(-1), consent === "apply" ? "Tracking cleared." : "No changes made.");
  });
}
