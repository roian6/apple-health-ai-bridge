// Mirror the Python path checks before creating a wire request.
export function pathIssue(value, rules) {
  return Buffer.byteLength(value) <= rules.limit && !/[\p{C}\p{Z}]/u.test(value.replaceAll(" ", "")) &&
    value.startsWith("/") && !value.startsWith("//") && !value.split("/").includes("..") ? "" : rules.message;
}

export const catalog = [
  ["claude-desktop", "Claude Desktop", "Desktop app · custom path", "Desktop app"],
  ["claude-code", "Claude Code", "Terminal CLI"],
  ["codex", "Codex CLI", "Terminal CLI · ~/.codex/config.toml", "Terminal CLI"],
  ["antigravity", "Antigravity CLI", "Coding CLI · .agents/mcp_config.json", "Coding CLI"],
  ["cursor", "Grok Build (Cursor)", "AI editor"],
  ["vscode", "VS Code", "Code editor"],
  ["hermes", "Hermes Agent", "Agent harness · ~/.hermes/config.yaml", "Agent harness"],
  ["openclaw", "OpenClaw", "Agent harness · openclaw.json"],
  ["chatgpt-desktop", "ChatGPT Desktop", "Shares ~/.codex/config.toml with Codex CLI", "Shares Codex config"],
  ["opencode", "OpenCode", "Coding CLI · opencode.json[c]"],
  ["copilot-cli", "GitHub Copilot CLI", "Terminal CLI · ~/.copilot/mcp-config.json", "Terminal CLI"],
  ["goose", "Goose", "Agent harness · ~/.config/goose/config.yaml", "Agent harness"],
  ["pi", "Pi", "Agent harness · ~/.pi/agent/mcp.json"],
  ["amp", "Amp", "Coding CLI · ~/.config/amp/settings.json"],
  ["factory-droid", "Factory Droid", "Coding CLI · ~/.factory/mcp.json", "Coding CLI"],
  ["lm-studio", "LM Studio", "Desktop app · ~/.lmstudio/mcp.json", "Desktop app"],
  ["cherry-studio", "Cherry Studio", "Desktop GUI · guided copy-paste", "Guided copy-paste"],
  ["warp", "Warp", "Terminal GUI · guided copy-paste"],
];
const back = ["back", "Back"];
const manualApps = new Set(["cherry-studio", "warp"]);
const projects = {
  "claude-code": ".mcp.json", cursor: ".cursor/mcp.json", vscode: ".vscode/mcp.json",
  codex: ".codex/config.toml", antigravity: ".agents/mcp_config.json",
  opencode: "opencode.json[c]", pi: ".pi/mcp.json", amp: ".amp/settings.json",
};
const profiles = {
  "claude-code": "~/.claude.json", cursor: "~/.cursor/mcp.json",
  codex: "Codex home · config.toml", "chatgpt-desktop": "Shared Codex config.toml",
  antigravity: "Across all projects", hermes: "Hermes home · config.yaml",
  openclaw: "Active openclaw.json", opencode: "opencode.json[c]",
  "copilot-cli": "~/.copilot/mcp-config.json", goose: "~/.config/goose/config.yaml",
  pi: "~/.pi/agent/mcp.json", amp: "~/.config/amp/settings.json",
  "factory-droid": "~/.factory/mcp.json", "lm-studio": "~/.lmstudio/mcp.json",
};

async function chooseApp(ui, facts, disconnect) {
  const primary = catalog.slice(0, 8);
  if (facts.host === "macOS") {
    primary[0] = ["claude-desktop", "Claude Desktop", "Desktop app · default Mac config", "Desktop app"];
  }
  const others = catalog.slice(8);
  const more = ["more", ui.columns >= 70
    ? "More supported clients (10 more · ChatGPT, OpenCode, Warp…)"
    : "More supported clients (10 more)", "ChatGPT Desktop, OpenCode, Copilot CLI, Goose, Pi, Amp, Droid, LM Studio, Cherry Studio, Warp"];
  const choice = await ui.pick(disconnect ? "Disconnect a local AI app" : "Connect a local AI app", [...primary, more]);
  return choice === "more" ? ui.pick("More supported clients", [...others, back]) : choice;
}

async function explicit(ui, rules, workspace, client) {
  const example = rules.examples?.[client] ?? {
    codex: "/work/config.toml", "chatgpt-desktop": "/work/config.toml",
    hermes: "/work/profile/config.yaml", goose: "/work/profile/config.yaml",
    opencode: "/work/opencode.json", openclaw: "/work/profile/openclaw.json",
    vscode: "/work/.vscode/mcp.json",
  }[client] ?? "/work/profile/mcp.json";
  let initial = "";
  for (;;) {
    const value = await ui.profilePath(workspace ? "Workspace directory" : "Exact profile path", initial,
      workspace ? "/work/my-project" : example);
    if (!value) return;
    const problem = pathIssue(value, rules);
    if (!problem) return value;
    ui.warn(workspace ? "Use an absolute directory path, for example /work/my-project."
      : "Use an absolute path, for example " + example + ".");
    initial = value;
  }
}

async function selection(client, facts, ui, rules, disconnect) {
  const choices = [];
  if (manualApps.has(client)) return { client };
  if (client === "antigravity") {
    ui.info("Global access covers all projects. Antigravity uses ~/.gemini/config/mcp_config.json, separate from legacy .gemini/settings.json.");
    choices.push(["project", "This project only", projects[client]]);
  }
  if (profiles[client]) choices.push(["user", projects[client] ? "All projects (user-wide)" : "User configuration", profiles[client]]);
  if (client === "claude-desktop" && facts.host === "macOS") choices.push(["user", "Default Mac app config", "Claude Desktop"]);
  if (projects[client] && client !== "antigravity") choices.push(["project", "This project only", projects[client]]);
  choices.push(["custom", "Custom config file path", client === "vscode" ? "Find via MCP: Open User Configuration" : undefined], back);
  const scope = await ui.pick(disconnect ? "Which config file do you want to disconnect?" :
    "Where should Health Bridge be configured?", choices);
  if (scope === "back") return;
  if (scope === "user") return { client, scope };
  if (scope === "project") {
    const workspace = await explicit(ui, rules, true, client);
    return workspace && { client, scope, workspace };
  }
  if (client === "vscode") ui.info("Use MCP: Open User Configuration in VS Code to find the local file.");
  const config = await explicit(ui, rules, false, client);
  return config && { client, scope: "user", config };
}

const outros = {
  saved: "Connected!",
  removed: "Disconnected.",
  matching: "Already connected.",
  equivalent: "Existing connection left unchanged.",
  absent: "Nothing to remove.",
};

// Only show the generated stdio invocation. Environment and other
// adapter-specific settings never belong in the consent screen.
function commandRows(encoded, rules) {
  const { command, cmd, args } = JSON.parse(encoded);
  const [executable, ...argv] = Array.isArray(command) ? command : [command ?? cmd, ...args];
  const [tool, action, flag, database] = argv;
  if (argv.length !== 4 || tool !== "mcp" || action !== "start" || flag !== "--db" ||
      [executable, database].some(path => typeof path !== "string" || pathIssue(path, rules))) {
    throw new Error("Invalid local MCP command");
  }
  return [
    "Command:  " + executable,
    "Args:     " + tool + " " + action,
    "Database: " + flag + " " + database,
  ];
}

function verified(view, ui) {
  if (!view.readable) return;
  ui.success("Verified — local health database is readable.");
  if (view.empty) ui.info("No health records yet — open the iPhone app to send your first sync.");
}

function manual(view, ui, client, disconnect) {
  ui.info(view.message);
  if (view.path) ui.info(view.path);
  if (!disconnect) ui.info(view.notice);
  verified(view, ui);
  if (!disconnect) {
    const entry = JSON.parse(view.entry);
    if (client === "cherry-studio") {
      ui.info("Name: " + entry.Name);
      ui.info("Command");
      ui.command(entry.Command);
      ui.info("Arguments · 4 separate arguments");
      for (const argument of entry.Arguments) ui.command(argument);
    } else {
      const servers = client === "warp" ? entry.mcpServers : entry.mcp.servers;
      const { command, args } = servers["health-bridge"];
      ui.note(["Server: health-bridge", "Command: " + command, "Arguments: " + args.join(", ")].join("\n"), "Local MCP settings");
      // A wrapped note can split a JSON string. Keep the copyable snippet intact.
      ui.command(view.entry);
    }
  }
  ui.note(view.next_step, "Next step");
  return ui.end(disconnect ? "Manual removal steps shown." : "Manual setup steps shown.", 0);
}

function complete(view, ui, rules, phase) {
  const title = view.state === "removed" && view.entry === "" ? "Tracking cleared." : outros[view.state];
  const details = [];
  if (view.path) details.push(view.path);
  if (view.backup) details.push("Private backup: " + view.backup);
  if (title) ui.success(view.message, ...details);
  else ui.warn(view.message, ...details);
  verified(view, ui);
  if (view.next_step) ui.note(view.next_step, "Next step");
  if (title) return ui.end(title, 0);
  if (phase === "plan" && view.state === "unavailable") {
    ui.nextStep("Run setup to check this receiver.", rules.setup);
  }
  // A concurrent edit can prevent rollback after the entry was published.
  const unchanged = phase === "plan" || ["rolled_back", "declined"].includes(view.state);
  return ui.end(unchanged ? "No changes applied — review the details above."
    : "Check the selected profile — changes may still be present.", 1);
}

async function localProfile(client, facts, ui, rules, disconnect) {
  for (;;) {
    const chosen = await selection(client, facts, ui, rules, disconnect);
    if (!chosen || !facts.ssh) return chosen;
    const appLabel = catalog.find(([id]) => id === client)[1];
    const host = await ui.pick("Where does " + appLabel + " run?", [
      ["other", "On my laptop or another computer", "Local stdio cannot connect across SSH"],
      ["local", "On this SSH computer", "Configure the remote computer you are logged into"],
      back,
    ]);
    if (host === "back") {
      if (manualApps.has(client)) return;
      continue;
    }
    if (host === "local") return chosen;
    return null;
  }
}

export async function clients(mode, facts, rules, ui, check, session = {}) {
  const disconnect = mode === "disconnect";
  if (!disconnect && facts.installation === "fresh") {
    ui.warn("No receiver database yet.");
    ui.nextStep("Set up receiving first.", rules.setup);
    return ui.end("No changes made.", 1);
  }
  for (;;) {
    const client = await chooseApp(ui, facts, disconnect);
    if (client === "back") continue;
    const chosen = await localProfile(client, facts, ui, rules, disconnect);
    if (chosen === null) {
      ui.info("Local MCP runs on the computer storing your health database. Run the AI app there or use a separately configured SSH stdio connection.");
      return ui.end("No changes made.", 0);
    }
    if (!chosen) continue;
    let inputs = { ...chosen, disconnect, host: "local" };
    let preview = await check("client_plan", inputs);
    if (client === "opencode" && preview.state === "invalid" && preview.message.startsWith("Multiple OpenCode")) {
      ui.warn(preview.message);
      if (await ui.pick("Which file should Health Bridge use?", [
        ["custom", "Choose the exact file now"], back,
      ]) !== "custom") continue;
      const config = await explicit(ui, rules, false, client);
      if (!config) continue;
      if (chosen.workspace) ui.warn("Do not commit private local paths to a shared project.");
      inputs = { client, scope: "user", config, disconnect, host: "local" };
      preview = await check("client_plan", inputs);
    }
    if (["matching", "absent"].includes(preview.state)) {
      ui.info(preview.message);
      if (await ui.pick("What next?", [["another", "Pick another app"], ["done", "Done"]]) === "another") continue;
      return ui.end(outros[preview.state], 0);
    }
    if (preview.state === "manual") return manual(preview, ui, client, disconnect);
    if (preview.state !== "preview") return complete(preview, ui, rules, "plan");
    const tracking = disconnect && preview.entry === "";
    ui.note([
      "Computer: " + preview.host + (facts.ssh ? " (SSH)" : ""),
      "Config:   " + preview.path,
      tracking ? "Leave the profile untouched." : "Server:   health-bridge (read-only MCP)",
      ...(disconnect ? [] : commandRows(preview.entry, rules)),
      "", preview.notice,
    ].join("\n"), disconnect ? "Removal preview" : "Planned change");
    const consent = await ui.pick(preview.message, tracking ? [
      ["cancel", "Keep tracking"], ["apply", "Clear tracking only"], back,
    ] : [
      ["apply", disconnect ? "Remove this entry" : "Save on this computer"],
      back, ["cancel", "Cancel"],
    ]);
    if (consent === "back") continue;
    if (consent !== "apply") return ui.end("No changes made.", 0);
    const clear = ui.wait(tracking ? "Clearing tracking" : disconnect ? "Removing the entry" : "Saving and testing local MCP");
    let result;
    session.verifyCommand = rules.command;
    session.writing = true;
    try {
      result = await check("client_apply", { ...inputs, snapshot: preview.snapshot, confirmed: true });
      ui.signal?.throwIfAborted();
    } catch (error) {
      if (ui.signal?.aborted || [130, 143].includes(error.code)) session.cancelledWhileWriting = session.writing;
      throw error;
    } finally {
      session.writing = false;
      clear();
    }
    return complete(result, ui, rules, "apply");
  }
}
