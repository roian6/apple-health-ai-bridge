import { settings } from "@clack/prompts";
import { request } from "./operations.mjs";
import { readiness } from "./ui.mjs";

const [, , python, version, command, resume, mode, db] = process.argv;
if (!(process.stdin.isTTY && process.stdout.isTTY && process.stderr.isTTY)) {
  const hint = {
    doctor: "Use health-bridge doctor --json.",
    devices: "Use health-bridge devices --json.",
    add: "Use health-bridge devices add --help.",
    remove: "Use health-bridge devices remove --help.",
    connect: "Use health-bridge connect --help for flags.",
    update: "Use health-bridge update --json.",
    uninstall: "Use health-bridge uninstall --json.",
    disconnect: "Use health-bridge disconnect --help for flags.",
  }[mode];
  process.stderr.write(hint ? "Interactive mode needs a terminal. " + hint + "\n" : "Guided setup needs a terminal.\n");
  process.exitCode = 2;
} else if (!python || !version || !command || !resume || (mode ? !["doctor", "devices", "add", "remove", "connect", "disconnect", "uninstall", "update"].includes(mode) || process.argv.length !== 8 : process.argv.length !== 6)) {
  process.stderr.write("Run health-bridge setup --guided.\n");
  process.exitCode = 2;
} else {
  const controller = new AbortController();
  const { signal } = controller;
  const raw = process.stdin.isRaw;
  if (!process.stdout.columns) process.stdout.columns = 80;
  // Clack 1.0.1's spinner exits 0 on raw cancel keys. Route them through
  // the same abort and cleanup path as a signal instead.
  settings.aliases.delete("\x03");
  settings.aliases.delete("escape");
  process.stdin.on("keypress", (_, key) => {
    // An active Clack prompt must render its cancelled frame before close.
    // Abort outside prompts, where the spinner's own handler would exit 0.
    if (!settings.aliases.has("escape") && (key.sequence === "\x03" || key.name === "escape")) controller.abort(130);
  });
  process.on("SIGINT", () => controller.abort(130));
  process.on("SIGTERM", () => controller.abort(143));
  try {
    // Python has verified the argv encoding. Preserve the argument verbatim.
    const target = db === "" ? undefined : db;
    const check = (operation, params) => request(python, version, operation, signal,
      operation === "doctor" ? target : params);
    process.exitCode = await readiness(version, command, resume, check, signal, mode === "doctor", mode, db);
  } finally {
    if (process.stdin.isRaw !== raw) process.stdin.setRawMode(raw);
    process.stdout.write("\x1b[?25h");
  }
}
