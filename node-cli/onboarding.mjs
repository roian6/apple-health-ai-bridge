import { pair, checkReceiver } from "./pairing.mjs";

// Presentation only. Python builds addresses, validates scope and owns effects.
const back = ["back", "Back"];
const directChoice = ["direct", "Direct connection", "Recommended · private HTTPS, works home & away", "Recommended"];
const cloudChoice = ["cloud", "Cloud sync (Beta)", "iCloud relay via signed Mac helper", "iCloud Beta"];
const lanChoice = ["lan", "Home Wi-Fi only", "Local network only · no HTTPS setup", "Local Wi-Fi"];

export function tailscaleChoice({ state }) {
  if (["borrowed", "owned"].includes(state)) {
    return ["tailscale", "Tailscale Serve", "Already active on this computer", "Already active"];
  }
  if (state === "route_required") {
    return ["tailscale", "Tailscale Serve", "Detected on this computer · automatic private HTTPS", "Detected"];
  }
  if (["missing", "signed_out"].includes(state)) {
    return ["check", "Tailscale Serve", "Free private VPN · easiest setup", "Private VPN"];
  }
  const hint = {
    stopped: "Stopped", https_disabled: "Enable HTTPS",
    magicdns_disabled: "Enable MagicDNS", port_occupied: "Port 8443 busy",
    funnel_conflict: "Public access on", activation_pending: "Review setup",
    cli_timeout: "No response", unsupported_cli: "Check version",
    acl_warning: "Review access", snapshot_raced: "Settings changed",
  }[state] ?? "Review settings";
  return ["check", "Tailscale Serve", hint];
}

async function direct(ui, check) {
  let retry = false;
  for (;;) {
    const ts = await check("tailscale_preflight", { receiver_port: 8765 });
    if (retry) {
      if (["missing", "signed_out"].includes(ts.state)) {
        ui.warn("Still waiting for Tailscale on this computer. " +
          (ts.state === "missing" ? "Install Tailscale to continue." : "Sign in to continue."));
      } else ui.info("Tailscale rechecked. Review the updated connection options.");
      retry = false;
    }
    const choice = await ui.pick("Set up private HTTPS", [
      tailscaleChoice(ts), ["https", "My own HTTPS proxy", "Caddy, nginx, or custom private domain", "Own HTTPS"],
      ["learn", "I don't have a private connection yet"], back,
    ]);
    if (choice === "back") return;
    if (choice === "https") {
      ui.info("Use a private proxy to 127.0.0.1:8765. Enter its full /v1/batches URL without secrets. Leave blank to go back.");
      let previous = "";
      for (;;) {
        const value = await ui.address(previous);
        if (!value) break;
        if (Array.from(value).length > 2048) {
          ui.warn("Use a URL of 2,048 characters or fewer.");
          previous = value;
          continue;
        }
        const selection = { route: "https", value };
        const plan = await check("receiving_plan", selection);
        if (plan.state !== "invalid") return { selection, plan };
        ui.warn(plan.message);
        previous = value;
      }
    } else if (choice === "tailscale") {
      const selection = { route: "tailscale", value: ts.snapshot };
      const plan = await check("receiving_plan", selection);
      if (ts.state === "borrowed" && plan.state === "plan") {
        ui.success("Using existing private Tailscale Serve (" + ts.target +
          ") — stays under its current owner. Ensure TCP 8443 is restricted to your devices.");
      }
      return { selection, plan };
    } else {
      if (choice === "learn" || ["missing", "signed_out"].includes(ts.state)) {
        if (ts.state === "signed_out") ui.warn("Tailscale is signed out on this computer.");
        else ui.info("Tailscale connects your devices privately. Install it from tailscale.com/download and the iPhone App Store.");
        ui.info("Sign in to the same Tailscale account (or shared tailnet) on both devices. Allow the VPN on iPhone.");
        ui.info("Enable MagicDNS and HTTPS Certificates in Tailscale Admin → DNS. Public certificate logs will include this computer's hostname.");
        ui.command("https://login.tailscale.com/admin/dns");
      } else ui.warn(ts.guidance);
      const next = await ui.pick("Check this computer again?", [
        ["retry", "Retry Tailscale"], ["later", "Finish later"], back,
      ]);
      if (next === "later") return null;
      retry = next === "retry";
    }
  }
}

async function lan(ui, check) {
  ui.warn("Use only trusted home Wi-Fi. Unencrypted HTTP exposes synced health records and the device credential to anyone who can intercept traffic on this network. Allow Local Network on iPhone.");
  const { interfaces } = await check("lan_interfaces");
  if (!interfaces.length) {
    ui.warn("No supported IPv4 address found. Connect to Wi-Fi and retry, or choose Direct connection for private HTTPS.");
    return;
  }
  ui.info("Choose the IPv4 address of the Wi-Fi adapter connected to the same network as your iPhone.");
  const options = interfaces.map(({ name, address }) => [address, address, name + " · port 8765", "Port 8765"]);
  const value = await ui.pick("Which local Wi-Fi address should your iPhone reach?", [...options, back]);
  if (value === "back") return;
  const selection = { route: "lan", value };
  return { selection, plan: await check("receiving_plan", selection) };
}

async function confirm(ui, plan) {
  if (plan.message) ui.info(plan.message);
  const background = await serviceMode(ui, plan);
  if (background === undefined) return;
  if (background && plan.linger) {
    ui.warn("Receiving may stop after SSH logout. Optional, after administrator review:");
    ui.command(plan.linger);
  }
  if (plan.serve && !background && plan.state === "plan") {
    ui.info("Start the receiver first. We'll ask before enabling Tailscale Serve.");
    return false;
  }
  if (plan.serve) {
    ui.note("Expose local receiver at https://" + plan.serve +
      ":8443 over your private Tailscale network only — never public.\n" +
      "Allow only your devices on TCP 8443. Certificate logs publish the hostname.", "Private HTTPS");
    const answer = await ui.pick("Enable private Tailscale Serve on this computer?",
      [back, ["grant", "Yes, enable Tailscale Serve"]]);
    if (answer !== "grant") return;
  }
  return background;
}

async function serviceMode(ui, plan) {
  if (plan.state === "resume") return plan.background;
  if (plan.background) {
    ui.info("Stays running after you close this terminal and catches up after sleep.");
    ui.info("Stop anytime with health-bridge stop.");
  }
  const choices = [["manual", "Run manually in a terminal"], back];
  if (plan.background) choices.unshift(["auto", "Start automatically in the background"]);
  const choice = await ui.pick("How should receiving run?", choices);
  if (choice !== "back") return choice === "auto";
}

export function connections(host) {
  return host === "macOS" ? [directChoice, cloudChoice, lanChoice] : [directChoice, lanChoice];
}

async function cloud(ui, check, session) {
  ui.info("Use iCloud Drive and the same Apple Account on your Mac and iPhone. No receiver URL is needed.");
  let status = await check("helper_check");
  for (;;) {
    if (status.state === "ready") break;
    if (status.state === "missing") {
      ui.info("Download the signed macOS helper from GitHub Releases and enter the folder containing its zip and manifest.");
      const folder = await ui.folder("/Volumes/Shared/Downloads/health-bridge-helper");
      if (!folder) return undefined;
      status = await check("helper_check", { folder });
      if (status.state === "consent") {
        ui.info("Use the release packet you verified on this Mac. The helper publishes encrypted responses.");
        if (await ui.pick(status.message, [back, ["install", "Install this helper"]]) !== "install") return undefined;
        session.started = true;
        status = await check("helper_install", { folder, snapshot: status.snapshot, confirmed: true });
      }
    } else {
      ui.warn(status.message);
      if (await ui.pick("Check the helper again?", [["retry", "Retry"], back]) !== "retry") return undefined;
      status = await check("helper_check");
    }
  }
  ui.success(status.message);
  const plan = await check("cloud_plan");
  if (plan.state !== "consent") {
    ui.warn(plan.message);
    return ui.end("Check the Mac before pairing.", 1);
  }
  ui.info("Stays running after you close this terminal and catches up after sleep.");
  if (await ui.pick(plan.message, [["start", "Start automatically in the background"], back]) !== "start") return undefined;
  session.started = true;
  const result = await check("cloud_prepare", { snapshot: plan.snapshot, confirmed: true });
  if (result.state !== "ready") {
    ui.warn(result.message);
    return ui.end("Check the Mac before pairing.", 1);
  }
  ui.success(result.message);
  return pair(await check("pairing_observe"), ui, check);
}

export async function onboard(facts, ui, check, session) {
  if (!["fresh", "saved", "interrupted"].includes(facts.installation)) {
    ui.warn("This receiver is managed separately or cannot be verified. Check your existing setup.");
    return ui.end("No changes made.", 1);
  }
  if (facts.installation === "saved") {
    const status = await checkReceiver(ui, check);
    if (status.state !== "running") return status.code;
    session.started = true;
    const view = await check("pairing_observe");
    return pair(view, ui, check, { status });
  }
  let returning = facts.installation !== "fresh";
  for (;;) {
    let selection, plan;
    if (returning) {
      selection = { route: "resume" };
      plan = await check("receiving_plan", selection);
      if (plan.state === "cloud") {
        if (facts.host !== "macOS") return ui.end("Resume setup on the original computer.", 1);
        return (await cloud(ui, check, session)) ?? ui.pause();
      }
    } else {
      const method = await ui.pick("How should your iPhone send health data?", connections(facts.host));
      if (method === "cloud") {
        const outcome = await cloud(ui, check, session);
        if (outcome === undefined) continue;
        return outcome;
      }
      const selected = await (method === "direct" ? direct(ui, check) : lan(ui, check));
      if (selected === null) return ui.end("No changes made.", 0);
      if (!selected) continue;
      ({ selection, plan } = selected);
    }
    if (!["resume", "plan"].includes(plan.state)) {
      ui.warn(plan.message);
      if (plan.command) ui.command(plan.command);
      if (returning || plan.state === "conflict") return ui.end("Review the details above.", 1);
      continue;
    }
    const background = await confirm(ui, plan);
    if (background === undefined) {
      if (returning) return ui.pause();
      continue;
    }
    session.started = true;
    const deferred = plan.serve && !background && plan.state === "plan";
    const result = await check("receiving_prepare", {
      ...selection, snapshot: plan.snapshot, background, confirmed: true,
      serve_confirmed: Boolean(plan.serve && !deferred), grant_confirmed: !deferred,
    });
    if (result.state === "ready") {
      ui.success(result.message);
      return pair(await check("pairing_observe"), ui, check, { health: result.health });
    }
    if (result.state === "manual") {
      ui.info(result.message);
      ui.command(result.command);
      if (await ui.pick("Check the receiver", [["retry", "Check again"], ["exit", "Finish later"]]) === "retry") {
        returning = true;
        continue;
      }
      return ui.pause();
    }
    ui.warn(result.message);
    if (result.command) ui.command(result.command);
    return ui.pause(1);
  }
}
