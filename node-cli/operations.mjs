import { spawn } from "node:child_process";
import { isAbsolute } from "node:path";

const pairing = ["pairing_observe", "pairing_prepare", "pairing_renew", "pairing_present", "pairing_finish"];
const guided = ["helper_check", "helper_install", "cloud_plan", "cloud_prepare", "devices", "remove_device"];
const clients = ["client_plan", "client_apply"];
const maintenance = ["maintenance_plan", "maintenance_apply"];
const operations = ["capabilities", "computer_readiness", "doctor", "lan_interfaces", "tailscale_preflight", "receiving_status", "receiving_plan", "receiving_prepare", ...pairing, ...guided, ...clients, ...maintenance];
const capabilities = ["capabilities", "computer_readiness", "doctor", "lan_interfaces", "route_validate", "route_probe", "tailscale_preflight", "tailscale_activate", "tailscale_rollback", "service_control", "service_logs", "receiving_status", "receiving_plan", "receiving_prepare", ...pairing, ...guided, ...clients, ...maintenance];
const errors = new Map([[1, "unavailable"], [2, "invalid_request"], [130, "cancelled"], [143, "terminated"]]);
const limit = 2_097_152;

export class OperationError extends Error {
  constructor(code = 1) {
    super("Readiness check failed");
    this.code = code;
  }
}

export function decode(bytes, code, operation, version) {
  if (!operations.includes(operation) || bytes.length > limit) throw new OperationError();
  let frame;
  try {
    frame = JSON.parse(bytes.toString("utf8"));
  } catch {
    throw new OperationError();
  }
  const header = { schema_version: 1, operation };
  const matches = payload => bytes.equals(Buffer.from(JSON.stringify({ ...header, ...payload })));
  if (code !== 0) {
    if (errors.has(code) && matches({ error: errors.get(code) })) throw new OperationError(code);
    throw new OperationError();
  }
  const safe = text => typeof text === "string" && !/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u.test(text);
  const hash = text => safe(text) && /^(?:[a-f0-9]{64})?$/.test(text);
  if (operation === "capabilities") {
    const result = { version, revision: 1, operations: capabilities };
    if (matches({ result })) return result;
  } else if (operation === "doctor") {
    const { tone, headline, details, hint, command } = frame?.result ?? {};
    const result = { tone, headline, details, hint, command };
    if (["success", "warning", "error", "info"].includes(tone) &&
        safe(headline) && safe(hint) && safe(command) &&
        Array.isArray(details) && details.length <= 4 && details.every(safe) &&
        matches({ result })) return result;
  } else if (operation === "lan_interfaces") {
    const rows = frame?.result?.interfaces;
    if (Array.isArray(rows) && rows.every(row => safe(row?.name) && safe(row?.address))) {
      const result = { interfaces: rows.map(({ name, address }) => ({ name, address })) };
      if (matches({ result })) return result;
    }
  } else if (operation === "tailscale_preflight") {
    const { state, guidance, hostname, https_port, target, snapshot, receipt_id, phone_verified } = frame?.result ?? {};
    const result = { state, guidance, hostname, https_port, target, snapshot, receipt_id, phone_verified };
    if ([state, guidance, hostname, target, receipt_id].every(safe) && hash(snapshot) &&
        https_port === 8443 && phone_verified === false && matches({ result })) return result;
  } else if (["devices", "remove_device"].includes(operation)) {
    const { state, devices, snapshot } = frame?.result ?? {};
    if (operation === "devices" && state === "verification_pending" &&
        matches({ result: { state, devices: [], snapshot: "" } })) return frame.result;
    if (["owned", "external", "fresh", "removed", "unavailable", "declined", "changed", "missing"].includes(state) &&
        hash(snapshot) && Array.isArray(devices) && devices.every(d => safe(d?.id) && /^[0-9a-f]{12}$/.test(d.id) &&
        safe(d.label) && typeof d.active === "boolean")) {
      const result = { state, devices: devices.map(({id, label, active}) => ({id, label, active})), snapshot };
      if (matches({ result })) return result;
    }
  } else if (maintenance.includes(operation)) {
    const { action, state, message, changes, kept, outcomes, hint, snapshot } = frame?.result ?? {};
    const result = { action, state, message, changes, kept, outcomes, hint, snapshot };
    const states = {
      uninstall: ["preview", "removed", "nothing_to_remove", "partial", "conflict", "unavailable", "invalid"],
      update: ["preview", "up_to_date", "updated", "partial", "incompatible", "unavailable", "invalid"],
      restore: ["preview", "restored", "conflict", "unavailable", "invalid"],
    };
    if (safe(action) && Object.hasOwn(states, action) && states[action].includes(state) &&
        [message, hint].every(safe) && [changes, kept, outcomes].every(rows => Array.isArray(rows) && rows.every(safe)) &&
        hash(snapshot) && (state === "preview" ? snapshot.length === 64 : !snapshot) && matches({ result })) return result;
  } else if (clients.includes(operation)) {
    const { state, message, path, host, entry, notice, backup, readable, empty, next_step, snapshot } = frame?.result ?? {};
    const result = { state, message, path, host, entry, notice, backup, readable, empty, next_step, snapshot };
    if (["invalid", "manual", "preview", "unavailable", "conflict", "declined", "saved", "removed", "matching",
         "equivalent", "absent", "rolled_back"].includes(state) &&
        [message, path, host, entry, notice, backup, next_step].every(safe) &&
        typeof readable === "boolean" && (empty === null || typeof empty === "boolean") &&
        hash(snapshot) && (state !== "preview" || snapshot.length === 64) && matches({ result })) return result;
  } else if (guided.includes(operation)) {
    const { state, message, snapshot } = frame?.result ?? {};
    const result = { state, message, snapshot };
    if (["missing", "consent", "declined", "ready", "unsupported", "obsolete", "denied",
         "incompatible", "unavailable", "busy", "paused"].includes(state) &&
        safe(message) && hash(snapshot) && (state !== "consent" || snapshot.length === 64) &&
        matches({ result })) return result;
  } else if (pairing.includes(operation)) {
    const { state, snapshot, expires, desktop, columns, rows, command, native, connect } = frame?.result ?? {};
    const result = { state, snapshot, expires, desktop, columns, rows, command, native, connect };
    const states = ["empty", "existing_devices", "issuing", "pending", "renewable", "paired", "received", "inactive", "conflict", "unavailable"];
    if (operation === "pairing_present") states.push("small", "shown", "open_failed");
    if (states.includes(state) && typeof native === "boolean" && safe(connect) && hash(snapshot) && safe(command) && typeof desktop === "boolean" &&
        safe(expires) && /^(?:\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ)?$/.test(expires) &&
        [columns, rows].every(n => Number.isInteger(n) && n >= 0 && n <= 256) &&
        matches({ result })) return result;
  } else if (operation === "receiving_status") {
    const { state, message, command, details, doctor, add, connect, phones, waiting } = frame?.result ?? {};
    const result = { state, message, command, details, doctor, add, connect, phones, waiting };
    if (["manual", "running", "stopped", "unavailable"].includes(state) &&
        typeof waiting === "boolean" && Number.isSafeInteger(phones) && phones >= 0 && [message, command, doctor, add, connect].every(safe) &&
        Array.isArray(details) && details.length <= 3 && details.every(safe) &&
        matches({ result })) return result;
  } else if (operation.startsWith("receiving_")) {
    const { state, message, command, snapshot, background, linger, serve, health } = frame?.result ?? {};
    const result = { state, message, command, snapshot, background, linger, serve, health };
    const allowed = operation === "receiving_plan" ? ["cloud", "invalid", "conflict", "stopped", "plan", "resume", "paused"] : ["conflict", "stopped", "manual", "paused", "ready", "declined"];
    if (allowed.includes(state) && (!["resume", "plan"].includes(state) || snapshot?.length === 64)
        && [message, command, linger, serve, health].every(safe) && hash(snapshot) &&
        typeof background === "boolean" && matches({ result })) return result;
  } else {
    const { host, tty, ssh, python, installation } = frame?.result ?? {};
    const result = { host, tty, ssh, python, installation };
    if (["Linux", "macOS", "Other"].includes(host) &&
        ["fresh", "saved", "interrupted", "retained", "unowned_existing",
          "historical_preview", "incompatible", "ambiguous"].includes(installation) &&
        typeof tty === "boolean" && typeof ssh === "boolean" &&
        typeof python === "string" && /^\d+\.\d+$/.test(python) &&
        matches({ result })) return result;
  }
  throw new OperationError();
}

export function request(python, version, operation, signal, params) {
  if (!isAbsolute(python) || !operations.includes(operation)) throw new OperationError();
  signal.throwIfAborted();
  const fields = operation === "doctor" ? { db: params } : params;
  if (fields != null && typeof fields !== "object") throw new OperationError();
  if (fields && ("operation" in fields || "schema_version" in fields)) throw new OperationError();
  const input = JSON.stringify({ schema_version: 1, operation, ...fields });
  if (Buffer.byteLength(input) > 65536) throw new OperationError();
  return new Promise((resolve, reject) => {
    const child = spawn(python, ["-I", "-B", "-m", "health_bridge.cli_ui"], {
      stdio: ["pipe", "pipe", "ignore", 2, 0, 1],
      shell: false,
    });
    const chunks = [];
    let size = 0;
    const stop = () => {
      child.kill("SIGKILL");
      reject(new OperationError());
    };
    const writing = ["maintenance_apply", "client_apply", "helper_install", "remove_device", "cloud_prepare", "pairing_finish", "receiving_prepare", "pairing_prepare", "pairing_present", "pairing_renew"].includes(operation);
    const timer = setTimeout(stop, writing || /^(helper|cloud)_/.test(operation) ? 300_000 : 25_000);
    // Let the backend reach a durable checkpoint before delegating cancellation.
    const abort = writing ? () => child.kill("SIGTERM") : stop;
    signal.addEventListener("abort", abort, { once: true });
    child.on("error", stop);
    child.stdin.on("error", stop);
    child.stdout.on("error", stop);
    child.stdout.on("data", chunk => {
      size += chunk.length;
      if (size > limit) stop();
      else chunks.push(chunk);
    });
    child.on("close", code => {
      clearTimeout(timer);
      signal.removeEventListener("abort", abort);
      try {
        resolve(decode(Buffer.concat(chunks), code, operation, version));
      } catch (error) {
        reject(error);
      }
    });
    child.stdin.end(input);
  });
}
