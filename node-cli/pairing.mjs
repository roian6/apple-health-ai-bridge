import { setTimeout as delay } from "node:timers/promises";

export function expiry(iso, now = Date.now()) {
  const date = new Date(iso);
  const minutes = Math.max(1, Math.ceil((date.getTime() - now) / 60000));
  let clock;
  try {
    clock = date.toLocaleTimeString("en-US", { hour: "numeric", minute: "2-digit", hour12: true });
  } catch {
    clock = date.toISOString().slice(11, 16) + " UTC";
  }
  return minutes + " min · " + clock;
}

const pause = ["pause", "Pause"];
const manual = ["manual", "Enter a pairing code on iPhone", "Fastest in small terminals", "Fastest"];
const scope = view => ({ snapshot: view.snapshot, confirmed: true });

export function presentationChoices(view, troubleshooting = false) {
  const small = view.state === "small";
  return [
    ...(view.desktop ? [["open", small ? "Open QR page in browser" : "Open QR code (Recommended)"]] : []),
    ...(small && !view.native ? [manual] : []),
    ["qr", small ? "I enlarged my terminal — show QR now" : "Show QR in this terminal"],
    ...(!small && !view.native ? [["manual", "Enter a pairing code on iPhone"]] : []),
    ...(troubleshooting && !view.native ? [["safari", "Test connection in iPhone Safari"]] : []),
    pause,
  ];
}

export async function checkReceiver(ui, check) {
  for (;;) {
    const status = await check("receiving_status");
    if (status.state === "running") return status;
    if (status.state === "manual") {
      ui.info(status.message);
      ui.command(status.command);
      if (await ui.pick("Check the receiver", [["retry", "Check again"], ["exit", "Finish later"]]) === "retry") continue;
      return { code: ui.pause() };
    }
    ui.warn(status.message);
    ui.nextStep(status.state === "stopped" ? "Start receiving." : "Check this receiver.", status.command);
    return { code: ui.end("Receiving needs attention.", 1) };
  }
}

function summary(status, ui, state) {
  ui.success(status.message, ...status.details);
  if (state === "paired" || status.waiting) {
    ui.info("Open Health Bridge for AI on your iPhone, tap Allow Health Access, then Sync Now.");
  }
  for (const [description, command] of [
    ["Check status", status.doctor], ["Add another iPhone", status.add], ["Connect an AI client", status.connect],
  ]) {
    ui.info(description);
    ui.command(command);
  }
  return ui.end("Receiver check complete.", 0);
}

export function addedPhone(check) {
  return (op, params) => op.startsWith("pairing_")
    ? check(op, { ...params, added: true })
    : check(op, params);
}

async function replaceInactive(ui, check, status) {
  if (status.phones > 0) return summary(status, ui, "existing_devices");
  ui.info("No active phones are paired.");
  // Keep the original redemption history. Reuse any outstanding added-phone
  // invitation instead of overwriting it or minting another on each run.
  const selected = addedPhone(check);
  let next = await selected("pairing_observe");
  if (["empty", "inactive"].includes(next.state)) {
    if (await ui.pick("What would you like to do?", [["new", "Pair a new iPhone"], pause]) !== "new") return ui.pause();
    next = await selected("pairing_prepare", { ...scope(next), another: next.state === "inactive" });
  }
  return pair(next, ui, selected, { adding: true });
}

async function finishTransfer(verified, ui, check, liveReceipt, status) {
  // The receipt proves a past commit. Only a fresh listener check can tell
  // us whether this computer is still receiving future Direct transfers.
  if (!verified.native) {
    let current;
    try {
      current = await check("receiving_status");
    } catch (error) {
      if (ui.signal?.aborted || [130, 143].includes(error.code)) throw error;
      current = { state: "unavailable" };
    }
    if (current.state !== "running") {
      if (liveReceipt) ui.success("First health data received from your iPhone!");
      if (current.state === "manual" || current.state === "stopped") {
        ui.warn("Receiving has stopped — future syncs won't arrive until receiving is running again.");
        ui.nextStep(current.state === "manual" ? "Run this in a terminal and keep it open." : "Start receiving again.", current.command);
        return ui.end(liveReceipt ? "First sync saved. Restart receiving to continue." : "Restart receiving to continue.", 1);
      }
      ui.warn("Cannot confirm receiving is running. Future syncs may not arrive.");
      ui.nextStep("Check receiver status.", current.command || verified.command);
      return ui.end("Check receiving before your next sync.", 1);
    }
    status = current;
  }
  if (!liveReceipt && status) return summary(status, ui, verified.state);
  return finish(verified, ui, liveReceipt);
}

async function finish(view, ui, liveReceipt = false, health) {
  if (["received", "existing_devices"].includes(view.state) && !liveReceipt) {
    ui.info("Pairing is already complete.");
    ui.nextStep("Check receiver status.", view.command);
    return ui.end("Receiver check complete.", 0);
  }
  if (view.state === "received") {
    ui.success("First health data received from your iPhone!");
    if (view.native) ui.info("The Mac saved the records. Only your iPhone can confirm it received the acknowledgment.");
    ui.info('Your iPhone should now show "Last transfer confirmed".');
  } else if (view.state === "paired") {
    ui.warn("Paired — no health records received yet");
    if (!view.native) await ui.safari(health);
    ui.info("Check Health app → profile → Privacy → Apps → Health Bridge. Choose what to share and check for recent records.");
    ui.info("Return to Health Bridge, tap Sync Now and check Last transfer confirmed on iPhone.");
  } else {
    const messages = {
      inactive: "This pairing is no longer active. Review your devices before making changes.",
      conflict: "The saved setup changed or could not be verified. Check the receiver and private page.",
      unavailable: "Cannot verify the transfer right now. Check the receiver and try again.",
    };
    ui.warn(messages[view.state] ?? messages.unavailable);
    if (view.native) ui.info("If you cancelled, retry the same signed cancellation on iPhone. If keys are missing, restore the receiver backup before pairing again.");
    return ui.pause(1);
  }
  if (liveReceipt && view.connect) ui.nextStep("Connect Claude, Codex, Antigravity, Cursor, or another AI:", view.connect);
  else ui.nextStep("Check receiver status.", view.command);
  return ui.end(view.state === "received" ? "All set!" : "Paired.", 0);
}

export async function observeTransfer(view, ui, check, {
  now = Date.now, sleep = delay, budget = 90000, manualEntry = false,
} = {}) {
  let deadline = now() + budget;
  let paired = false, action = "";
  const key = (_, input) => {
    if (input.name === "p") action = "pause";
    if (input.name === "r" && !paired) action = "show";
  };
  let clear = ui.wait(manualEntry ? "Waiting for your iPhone to connect…  (P pause · R options)" : "Waiting for your iPhone to scan…  (P pause · R options)");
  process.stdin.on("keypress", key);
  try {
    for (;;) {
      await sleep(700, undefined, { signal: ui.signal });
      ui.signal?.throwIfAborted();
      const next = await check("pairing_observe");
      if (next.state === "unavailable" && now() < deadline && !action) continue;
      if (next.snapshot !== view.snapshot) return { state: "conflict" };
      if (!paired && ["paired", "received"].includes(next.state)) {
        clear();
        paired = true;
        if (next.state === "received") return next;
        ui.info("Tap Allow Health Access, choose metrics, then tap Sync Now. Automatic Sync is optional.");
        deadline = now() + budget;
        clear = ui.wait("iPhone paired! Waiting for first health data…  (P pause)");
      }
      if (!["pending", "paired"].includes(next.state)) return next;
      if (action === "pause") return { ...next, state: "pause" };
      if (action === "show" && !paired) return next;
      if (now() >= deadline) return paired ? next : { ...next, state: "timeout" };
    }
  } finally {
    clear();
    process.stdin.off("keypress", key);
  }
}

export async function pair(view, ui, check, { adding = false, health, status } = {}) {
  let liveReceipt = false;
  if (!adding && ["paired", "received", "existing_devices", "inactive"].includes(view.state)) {
    status ??= await checkReceiver(ui, check);
    if (status.state !== "running") return status.code;
    if (view.state === "inactive") return replaceInactive(ui, check, status);
    if (view.state !== "received") return summary(status, ui, view.state);
  }
  let troubleshooting = false;
  let auto = !view.desktop;
  if (["empty", "issuing"].includes(view.state)) {
    view = await check("pairing_prepare", scope(view));
  }
  if (view.state === "pending") {
    if (view.native) ui.info("Use the same Apple Account on both devices. Keep this Mac awake until the iPhone confirms.");
    ui.pairingHeader(expiry(view.expires));
  }
  for (;;) {
    if (view.state === "renewable") {
      ui.warn("This unused invitation is no longer active.");
      const choice = await ui.pick("Replace it with a new invitation?", [["renew", "Create a new 20-minute invitation"], pause]);
      if (choice !== "renew") return ui.pause();
      view = await check("pairing_renew", scope(view));
      if (view.state === "pending") ui.pairingHeader(expiry(view.expires));
      continue;
    }
    if (view.state === "pause") return ui.pause();
    if (view.state === "timeout") {
      ui.info("Still waiting for your iPhone. Your invitation was not reset.");
      if (view.native) ui.info("Leave the Mac awake for a late response. If you cancelled, retry the same signed cancellation on iPhone.");
      else await ui.safari(health);
      return ui.pause();
    }
    if (view.state === "received") {
      // Live observation and a later rerun share one final evidence check.
      const verified = await check("pairing_finish", scope(view));
      if (verified.state === "unavailable") return finish(verified, ui, liveReceipt);
      if (verified.snapshot !== view.snapshot) return finish({ state: "conflict" }, ui);
      if (!["received", "inactive", "conflict"].includes(verified.state)) {
        return finish({ state: "unavailable" }, ui);
      }
      if (verified.state === "received") return finishTransfer(verified, ui, check, liveReceipt, status);
      return finish(verified, ui, liveReceipt);
    }
    if (!["pending", "small", "open_failed"].includes(view.state)) return finish(view, ui, liveReceipt, health);
    if (view.state === "small") {
      ui.warn("The QR code needs " + view.columns + " columns and " + view.rows + " rows.");
      ui.info("Your invitation is still active. Nothing was reset.");
    }
    if (view.state === "open_failed") ui.warn("The private page could not open. Try the terminal QR code.");
    const method = auto ? "qr" : await ui.pick("How would you like to pair?", presentationChoices(view, troubleshooting));
    auto = false;
    if (method === "safari") {
      await ui.safari(health);
      continue;
    }
    if (method === "pause") return ui.pause();
    if (method === "manual") ui.info("On iPhone, choose Use a code instead. Keep the code private.");
    view = await check("pairing_present", { ...scope(view), method });
    if (view.state === "shown") {
      if (method === "open") ui.success("Private QR page opened on this computer.");
      troubleshooting = true;
      view = await observeTransfer(view, ui, check, { manualEntry: method === "manual" });
      liveReceipt = view.state === "received";
    }
  }
}
