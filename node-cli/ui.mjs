import { cancel, intro, isCancel, log, note, outro, select, settings, spinner, text } from "@clack/prompts";
import { clients } from "./clients.mjs";
import { addedPhone, pair, checkReceiver } from "./pairing.mjs";
import { onboard } from "./onboarding.mjs";
import pc from "picocolors";
import { stripVTControlCharacters } from "node:util";

export function label(value) {
  return stripVTControlCharacters(value).replace(/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/gu, "");
}

export function wrap(text, columns = process.stdout.columns) {
  const lines = [""];
  for (const word of text.split(" ")) {
    const next = (lines.at(-1) + " " + word).trimStart();
    if (word.length > columns - 4) {
      if (lines.at(-1)) lines.push("");
      for (const char of word) {
        if (lines.at(-1).length + char.length > columns - 4) lines.push("");
        lines[lines.length - 1] += char;
      }
    } else if (next.length > columns - 4) lines.push(word);
    else lines[lines.length - 1] = next;
  }
  return lines.join("\n");
}

// Leave room for both rails and padding. Clack can otherwise carry a
// separator space to the next line when it wraps a paragraph itself.
export function noteBody(body, columns = process.stdout.columns) {
  return body.split("\n").flatMap(row => wrap(label(row), columns - 4).split("\n"))
    .map(row => row.trim()).join("\n");
}

function status(symbol, message, details) {
  const rows = wrap(label(message)).split("\n");
  for (const detail of details) rows.push(...wrap(label(detail)).split("\n").map(pc.dim));
  log.message(rows, { symbol });
}

export const installations = {
  fresh: "Not set up yet",
  saved: "Saved setup on this computer",
  interrupted: "Setup was interrupted",
  retained: "Receiver data retained",
  unowned_existing: "Existing database · Managed separately",
  historical_preview: "Earlier setup found · Kept unchanged",
  incompatible: "Incompatible installation",
  ambiguous: "Cannot verify this installation",
};

function commandLine(value) {
  const command = label(value);
  const text = pc.reset(pc.cyan(command));
  if (command.length <= process.stdout.columns - 7) {
    log.message(text, { symbol: pc.dim("│"), spacing: 0 });
  } else {
    // Keep one logical line when the command is wider than a note.
    process.stdout.write(text + "\n");
  }
}

function nextStep(hint, command) {
  const help = label(command);
  const fits = help.length <= process.stdout.columns - 7;
  note([noteBody(hint), ...(fits ? ["", pc.reset(pc.cyan(help))] : [])].join("\n"), "Next step");
  if (help && !fits) commandLine(help);
}

function computer(facts) {
  if (facts.installation === "fresh") {
    log.info(wrap("Connect your iPhone to this computer to store Apple Health data privately."));
  } else {
    log.message(wrap(installations[facts.installation]), { symbol: pc.green("✓") });
  }
}

function pairingHeader(expiry) {
  const meta = pc.dim("(Private · expires in " + expiry + ")");
  const title = "Pair your iPhone";
  const rows = stripVTControlCharacters(meta).length + title.length + 5 <= process.stdout.columns
    ? [title + "  " + meta] : [title, meta];
  log.message([...rows,
    "1. Scan this QR code with your iPhone Camera",
    ...wrap("2. Tap the banner to open Health Bridge for AI, then tap Connect").split("\n"),
  ], { symbol: pc.cyan("◇") });
}

export function diagnosisLines(view, columns) {
  return [
    ...wrap(label(view.headline), columns).split("\n"),
    ...view.details.flatMap(detail => wrap(label(detail), columns).split("\n").map(pc.dim)),
  ];
}

function doctor(view) {
  const symbols = { success: pc.green("✓"), info: pc.blue("●"), warning: pc.yellow("▲"), error: pc.red("✗") };
  log.message(diagnosisLines(view, process.stdout.columns), { symbol: symbols[view.tone], spacing: 0 });
  if (view.command) nextStep(label(view.hint), view.command);
  else if (view.hint) log.message(wrap(label(view.hint)), { spacing: 0 });
}

export const doctorOutros = {
  success: "Everything looks healthy.",
  info: "Read-only check complete.",
  warning: "Action needed above.",
  error: "Action needed above.",
};

export function cancellation(started, resume, adding = false, columns = process.stdout.columns ?? Infinity) {
  if (!started) return "No changes made.";
  const lead = adding ? "Paused. Run" : "Setup paused. Run";
  const purpose = adding ? "to continue adding your iPhone." : "to continue.";
  // Wrap at the command boundaries only. Keep quoted paths copyable.
  const command = label(resume);
  const line = lead + " " + command;
  if (line.length + 1 + purpose.length <= columns - 4) return line + " " + purpose;
  if (line.length <= columns - 4) return line + "\n   " + purpose;
  return lead + "\n" + (command.length <= columns - 7 ? "   " : "") + command + "\n   " + purpose;
}

// Clack 1.0.1 counts the guide's ANSI bytes as visible columns in select.
// Give only that prompt the corresponding width, including after a resize.
function selectOutput() {
  const output = process.stdout;
  return Object.create(output, {
    columns: { get: () => output.columns + pc.cyan("│").length - 1 },
    write: { value: output.write.bind(output) },
  });
}

function prompts(signal, resume, mode, check) {
  const answer = async pending => {
    // Clack's abort listener closes immediately, adding a newline before
    // the keypress renderer can replace ◆. Give the prompt sole ownership.
    settings.aliases.set("\x03", "cancel");
    settings.aliases.set("escape", "cancel");
    try {
      const value = await pending;
      signal.throwIfAborted();
      if (isCancel(value)) throw Object.assign(new Error("Cancelled"), { code: 130 });
      return value;
    } finally {
      settings.aliases.delete("\x03");
      settings.aliases.delete("escape");
    }
  };
  return {
    signal,
    get columns() { return process.stdout.columns; },
    nextStep,
    pairingHeader,
    pause: (code = 0) => { outro(cancellation(true, resume, mode === "add")); return code; },
    note: (body, title) => note(noteBody(body), title),
    phones: rows => note(rows.map(({ id, label: name }) =>
      (label(name).trim() || "iPhone") + "  " + pc.dim("(" + id + ")")
    ).join("\n"), "Paired phones (" + rows.length + ")", { format: value => value }),
    safari: async address => {
      const url = address || (await check("receiving_plan", { route: "resume" })).health;
      if (url) {
        log.info(wrap("Open this address in iPhone Safari and check for status ok."));
        commandLine(url);
      } else log.info(wrap("Check the private connection on this computer first."));
    },
    wait: message => {
      const indicator = spinner({ delay: 90, withGuide: false });
      indicator.start(wrap(message));
      return () => indicator.clear();
    },
    pick: (message, choices) => answer(select({
      message: wrap(message), signal, output: selectOutput(),
      options: choices.map(([value, title, hint, compact]) => ({
        value, label: label(title), hint: hint && title.length + hint.length <= process.stdout.columns - 9 ? label(hint) : compact,
      })),
    })),
    profilePath: (message, initialValue, placeholder) => answer(text({ message: wrap(message), initialValue: label(initialValue), placeholder, signal })),
    folder: placeholder => answer(text({ message: "Release folder (blank to go back)", placeholder, signal })),
    address: initialValue => answer(text({ message: "Private HTTPS upload URL", initialValue: label(initialValue), signal,
      validate: value => Array.from(value ?? "").length > 2048 ? "Use a URL of 2,048 characters or fewer." : undefined })),
    info: message => log.info(wrap(label(message))),
    warn: (message, ...details) => status(pc.yellow("▲"), message, details),
    success: (message, ...details) => status(pc.green("✓"), message, details),
    command: commandLine,
    end: (message, code) => { outro(message); return code; },
  };
}

export async function deviceScreen(mode, id, ui, check, session, resume) {
  const db = mode === "devices" && id ? id : undefined;
  const view = await check("devices", db ? { db } : undefined);
  if (view.state === "verification_pending") {
    ui.warn("Setup was interrupted.");
    ui.nextStep("Run setup to finish route verification.", mode === "add" ? id : resume);
    return ui.end("No changes made.", 1);
  }
  if (view.state === "unavailable") {
    ui.warn("Cannot read the receiver. Run health-bridge doctor.");
    return ui.end("Check the receiver.", 1);
  }
  if (mode === "devices") {
    const rows = view.devices.filter(d => d.active);
    if (rows.length) ui.phones(rows);
    else {
      ui.info("No phones paired yet.");
      if (!db || view.state !== "external") ui.nextStep("Run setup to pair your iPhone.", resume);
    }
    return ui.end("Read-only check complete.", 0);
  }
  if (view.state !== "owned") {
    ui.warn("A saved receiver on this computer is required.");
    if (view.state === "fresh" && mode === "add") ui.nextStep("Set up receiving first.", id);
    return ui.end("No changes made.", 1);
  }
  if (mode === "remove") {
    const phone = view.devices.find(d => d.id === id);
    if (!phone) return ui.end("Check the ID with health-bridge devices.", 1);
    ui.info("Local health records and Apple Health data are preserved.");
    if (!phone.active) return ui.end("Access already removed.", 0);
    const selectedPhone = (label(phone.label).trim() || "iPhone") + " (" + phone.id + ")";
    if (await ui.pick("Remove access for " + selectedPhone + "?", [["cancel", "Keep this phone"], ["remove", "Remove access"]]) !== "remove") {
      return ui.end("No changes made.", 0);
    }
    const result = await check("remove_device", { device_id: id, confirmed: true, snapshot: view.snapshot });
    if (result.state !== "removed") return ui.end("Check the device list and retry.", 1);
    return ui.end("Access removed for " + selectedPhone + ".", 0);
  }
  const status = await checkReceiver(ui, check);
  if (status.state !== "running") return status.code;
  const selected = addedPhone(check);
  const active = view.devices.some(phone => phone.active);
  ui.info(active ? "Add another iPhone. Your paired phones keep their access." : "Pair an iPhone to this receiver.");
  let pairing = await selected("pairing_observe");
  if (["received", "paired", "inactive"].includes(pairing.state)) {
    const action = await ui.pick(active ? "Review the previous phone or add another?" : "Pair an iPhone?",
      active ? [["status", "Review pairing"], ["new", "Pair another iPhone"]] : [["new", "Pair a new iPhone"], ["pause", "Pause"]]);
    if (action === "pause") return ui.pause();
    if (action === "new") {
      session.started = true;
      pairing = await selected("pairing_prepare", { snapshot: pairing.snapshot, another: true, confirmed: true });
    }
  }
  session.started = true;
  return pair(pairing, ui, selected, { adding: true });
}

const maintenanceOptions = {
  uninstall: [["keep", "Keep setup"], ["apply", "Remove owned setup"]],
  update: [["keep", "Cancel"], ["apply", "Apply update"]],
  restore: [["keep", "Keep uninstalled for now"], ["apply", "Restore receiving setup"]],
};

function maintenanceResult(ui, view) {
  const ok = ["removed", "updated", "nothing_to_remove", "up_to_date"].includes(view.state);
  if (ok) ui.success(view.message);
  else ui.warn(view.message);
  if (view.outcomes.length) ui.note(view.outcomes.join("\n"), "Results");
  if (view.action === "uninstall" && view.state === "removed") {
    ui.info("Your health database and paired phones were kept.");
  } else if (view.kept.length) ui.note(view.kept.join("\n"), "What stays untouched");
  if (view.hint) ui.note(view.hint, "Next step");
  return ui.end(ok ? "Done." : "Review the details above.", ok ? 0 : view.state === "invalid" ? 2 : 1);
}

export async function maintenanceScreen(action, ui, check, session) {
  const clear = ui.wait("Checking local setup");
  let view;
  try {
    view = await check("maintenance_plan", { action });
    if (view.action !== action) throw new Error("Unexpected plan");
  } finally {
    clear();
  }
  if (view.state !== "preview") return maintenanceResult(ui, view);
  if (action === "restore") {
    ui.info(view.message);
    for (const change of view.changes) ui.info(change);
  } else {
    ui.note(view.changes.join("\n"), action === "uninstall" ? "What will be removed" : "Update plan");
  }
  if (view.kept.length) ui.note(view.kept.join("\n"), action === "update" ? "What stays the same" : "What stays untouched");
  const question = action === "restore" ? "Restore receiving on this computer?" : view.message;
  if (await ui.pick(question, maintenanceOptions[action]) !== "apply") return ui.end("No changes made.", 0);
  const stop = ui.wait(action === "uninstall" ? "Removing owned setup" : "Updating local settings");
  session.maintenance = action;
  let result;
  try {
    result = await check("maintenance_apply", { action, snapshot: view.snapshot, confirmed: true });
    ui.signal?.throwIfAborted();
  } finally {
    stop();
  }
  if (result.action !== action || result.state === "preview") throw new Error("Unexpected result");
  if (action === "restore" && result.state === "restored") {
    session.started = true;
    session.maintenance = undefined;
    return;
  }
  return maintenanceResult(ui, result);
}

export function maintenanceWarning(action) {
  const command = action === "restore" ? "doctor" : action;
  return wrap("Changes may have started. Check health-bridge " + command + " before retrying.");
}

export async function readiness(version, command, resume, check, signal, diagnose = false, mode, id) {
  const session = { started: false, writing: false };
  const client = ["connect", "disconnect"].includes(mode);
  const maintenance = ["uninstall", "update"].includes(mode);
  const ui = prompts(signal, resume, mode, check);
  intro(pc.inverse(" Apple Health AI Bridge ") + "  " + pc.dim("v" + label(version)));
  const progress = spinner({ delay: 20, withGuide: false });
  progress.start(diagnose ? "Checking local receiver" : mode && !client && !maintenance ? "Checking paired phones" : "Checking this computer");
  try {
    await check("capabilities");
    if (maintenance) {
      progress.clear();
      return await maintenanceScreen(mode, ui, check, session);
    }
    if (client) {
      const facts = await check("computer_readiness");
      progress.clear();
      return await clients(mode, facts, JSON.parse(id), ui, check, session);
    }
    if (mode && !diagnose) {
      progress.clear();
      return await deviceScreen(mode, id, ui, check, session, resume);
    }
    const facts = await check(diagnose ? "doctor" : "computer_readiness");
    signal.throwIfAborted();
    if (diagnose) {
      progress.clear();
      doctor(facts);
    } else {
      progress.clear();
      if (facts.installation === "retained") {
        const stopped = await maintenanceScreen("restore", ui, check, session);
        if (stopped !== undefined) return stopped;
        facts.installation = "interrupted";
      } else computer(facts);
      const inspect = async (operation, params) => {
        if (operation.startsWith("pairing_")) {
          const view = await check(operation, params);
          signal.throwIfAborted();
          return view;
        }
        const work = spinner({ delay: 80, withGuide: false });
        work.start(operation.startsWith("helper_") ? "Checking the Mailbox helper" :
          operation.startsWith("cloud_") ? "Checking Cloud sync" : operation === "receiving_prepare" ? "Checking the receiver" : "Checking private connection");
        try {
          const result = await check(operation, params);
          signal.throwIfAborted();
          return result;
        } finally {
          work.clear();
        }
      };
      return await onboard(facts, ui, inspect, session);
    }
    outro(doctorOutros[facts.tone]);
    return facts.tone === "error" ? 1 : 0;
  } catch (error) {
    if (signal.aborted || [130, 143].includes(error.code)) {
      progress.clear();
      cancel(session.maintenance ? maintenanceWarning(session.maintenance) : client ? clientCancellation(session, mode) : cancellation(session.started, resume, mode === "add"));
      return signal.reason ?? error.code;
    }
    progress.clear();
    if (diagnose) {
      cancel("Check failed unexpectedly. Try running health-bridge doctor --json for details.");
      return error.code === 2 ? 2 : 1;
    }
    if (session.maintenance) {
      cancel(maintenanceWarning(session.maintenance));
      return 1;
    }
    const action = client || maintenance ? mode : mode ? "devices" : "setup";
    log.error(wrap("Could not complete " + action + ". Check this computer before retrying."));
    if (!session.started) nextStep("Review " + action + " options.", command);
    return 1;
  } finally {
    progress.clear();
  }
}

export function clientCancellation(session, mode) {
  if (!session.cancelledWhileWriting) return "No changes made.";
  const command = session.verifyCommand || "health-bridge " + mode;
  return "Cancelled while saving. Run " + label(command) + " to verify the config.";
}
