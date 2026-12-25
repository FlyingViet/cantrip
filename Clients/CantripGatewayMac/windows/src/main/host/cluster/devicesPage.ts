// The Devices page (design section 19.4) as settings-manifest sections, so every client draws it
// with the fields it already has. `devicesSections` is pure; the macOS host's ClusterDevicesPage
// builds the same sections and both are checked against Tests/Fixtures/cluster/devices-page.json.
import { fingerprint } from "./crypto";
import { type ClusterClient, clientsOf } from "./clients";
import type { ClusterKernel } from "./kernel";
import type { ServiceData } from "./services";
import { standbyHeard, standbyId } from "./standby";
import { COPY_CAPABILITY } from "./standbyFeed";
import { upgradeIsOpen, type ClusterUpgrade, type UpgradeDevice } from "./upgrade";

export type Json = Record<string, unknown>;

/** A bundle an owner's tap signs along with the approval: agent policy, tool servers, skills. */
export interface ShareItem {
  key: string;
  label: string;
  value: string;
  revision: number;
}

export interface DevicesView {
  name: string;
  epoch: number;
  coordinator: string;
  recoveryKey: boolean;
  /** The host's own window: approvals are signed by this device after Touch ID or Windows Hello. */
  local: boolean;
  now: number;
  devices: Array<{ id: string; name: string; publicKey: string; tier: string; roles: string[]; state: string; protocol: number; capabilities: string[]; signins: Record<string, string>; probe: Json; lastSeen: number; settings: boolean }>;
  requests: Array<{ id: string; name: string; publicKey: string; tailnetNode: string; tier: string; roles: string[]; nonce: string; expiresAt: number }>;
  approvers: Array<{ id: string; name: string; publicKey: string }>;
  approverRequests: Array<{ id: string; name: string; publicKey: string; attested?: boolean }>;
  clients?: ClusterClient[];
  secrets: Array<{ name: string; version: number; scope: { devices?: string[]; roles?: string[]; allMembers?: boolean }; recipients: string[]; pending: string[] }>;
  audit: Array<{ seq: number; secret: string; version: number; device: string; job: string; at: number }>;
  auditProblem: string;
  leases: Array<{ resource: string; holder: string; deviceId: string; generation: number; expiresAt: number }>;
  holds: Array<{ id: string; scope: string; source: string; reason: string; until: number | null }>;
  share: ShareItem[];
  /** Whether new tabs start on the best device; missing on a host that can't move tabs (Windows). */
  autoPlace?: boolean;
  workers: Array<{ id: string; name: string; state: string; gateOffload: boolean }>;
  /** Missing on a host that has none. */
  services?: ServiceView[];
  /** Missing on a host with nothing to upgrade to and no rollout yet. */
  upgrade?: UpgradeView;
  /** What happens when the coordinator is lost. */
  succession?: Succession;
}

export interface Succession {
  /** The device that keeps a copy, and whether it asked for one yet. */
  standby?: string;
  copying?: boolean;
  /** Voters choose the next coordinator by themselves. */
  voters?: { ready: number; total: number; leads: boolean };
}

export interface UpgradeView {
  /** What an owner's tap signs to start one, and the build it names. */
  offer?: ShareItem;
  build?: string;
  /** The last rollout, open or not. */
  rollout?: ClusterUpgrade;
}

export interface ServiceView {
  name: string;
  title: string;
  state: string;
  detail: string;
  device: string;
  port: number;
  /** Why its address doesn't answer here, or empty. */
  portProblem: string;
  requires: string[];
  data: ServiceData;
  copiedAt: number;
  /** Devices it can move to now, and why the others can't take it. */
  targets: string[];
  refusals: Array<{ name: string; reason: string }>;
}

export const SIGNED_REASON = "Approve on a paired device.";
export const BACKEND_NAMES: Array<[string, string]> = [["claude", "Claude Code"], ["copilot", "Copilot"], ["codex", "Codex"], ["antigravity", "Antigravity"]];
const ROLE_NAMES: Record<string, string> = { coordinator: "Coordinator", runner: "AI sessions", executor: "Jobs", service: "Services", storage: "Storage" };
const OFFLINE_AFTER_MS = 60_000;

export function ago(ms: number): string {
  const s = Math.max(0, Math.floor(ms / 1000));
  if (s < 60) return "just now";
  if (s < 3600) return `${Math.floor(s / 60)} min ago`;
  if (s < 86_400) return `${Math.floor(s / 3600)} h ago`;
  return `${Math.floor(s / 86_400)} d ago`;
}

export function until(ms: number): string {
  const m = Math.max(1, Math.ceil(ms / 60_000));
  return m < 60 ? `${m} min` : `${Math.floor(m / 60)} h ${m % 60} min`;
}

function num(v: unknown): string {
  return typeof v === "number" ? String(Math.round(v * 10) / 10) : "";
}

function plural(n: number, one: string): string {
  return `${n} ${one}${n === 1 ? "" : "s"}`;
}

/** "v1.1.46-16-gff6d04bf" reads as 1.1.46 (16). */
export function versionTitle(build: string): string {
  const m = /^v?([0-9][0-9.]*)(?:-([0-9]+)-g[0-9a-f]+)?$/.exec(build);
  return !m ? build : m[2] ? `${m[1]} (${m[2]})` : m[1];
}

function upgradeStep(d: UpgradeDevice): string {
  const said = (text: string) => [text, d.detail].filter(Boolean).join(" · ");
  switch (d.step) {
    case "waiting": return said("Waiting");
    case "held": return said("Skipped while it is held");
    case "offline": return "Offline · upgraded when it is back";
    case "separate": return said("Not upgraded this way");
    case "fetching": return "Getting the build";
    case "draining": return said("Finishing its work");
    case "installing": return said("Installing");
    case "checking": return "Checking the new build";
    case "soaking": return "Trial period";
    case "reverting": return said(`Going back to ${versionTitle(d.from)}`);
    case "done": return "Upgraded";
    case "failed": return said("Not upgraded");
  }
}

export function devicesSections(v: DevicesView): Json[] {
  const nameOf = (id: string) => v.devices.find((d) => d.id === id)?.name ?? id;
  const coordinator = nameOf(v.coordinator);
  const info = (key: string, label: string, value: string, extra: Json = {}): Json => ({ key, type: "info", label, value, ...extra });
  const signed = (key: string, label: string, payload: Json, extra: Json = {}): Json => ({
    key,
    type: "action",
    label,
    ...extra,
    ...(v.local ? {} : { readOnly: true, readOnlyReason: SIGNED_REASON }),
    signed: { ...payload, ...(v.local ? { byHost: true } : {}) },
  });
  const sections: Json[] = [];
  const also = v.share.map((s) => ({ key: s.key, label: s.label, value: s.value, revision: s.revision }));

  // Cluster
  const cluster: Json[] = [
    info("cluster.topology", "Devices", `${plural(v.devices.length, "device")} · coordinated by ${coordinator}`),
    v.recoveryKey
      ? info("cluster.recovery", "Recovery key", "Created")
      : info("cluster.recovery", "Recovery key", `Not created. In a terminal on ${coordinator}, run: cantrip cluster recovery-key --out FILE`, { tone: "warning" }),
  ];
  const others = v.devices.some((d) => d.id !== v.coordinator && d.tier === "member"), next = others ? v.succession : undefined;
  if (next) {
    const { voters, standby } = next, name = nameOf(standby ?? ""), whole = !!voters?.leads && voters.ready === voters.total;
    const [text, calm] = voters
      ? [!voters.leads ? "Nothing can change until most of the voters answer again" : whole ? `Another device takes over by itself · ${voters.total} voters` : `Another device takes over by itself · only ${voters.ready} of ${voters.total} voters answer`, whole]
      : standby ? [next.copying ? `${name} has a copy, and you let it take over` : `${name} is going to keep a copy. It hasn't asked for one yet`, !!next.copying]
      : ["The cluster waits for it. Make another device the standby, on its page here", true];
    cluster.push(info("cluster.succession", `If ${coordinator} is lost`, text, calm ? {} : { tone: "warning" }));
  }
  if (v.share.length && v.devices.some((d) => d.id !== v.coordinator && d.tier === "member")) {
    cluster.push(
      signed("cluster.share", "Share Changes With All Devices", { kind: "share", also }, {
        help: `Changed on ${coordinator} and not shared yet: ${v.share.map((s) => s.label).join(", ")}. Other devices keep the last approved version.`,
      }),
    );
  }
  if (v.autoPlace !== undefined && v.devices.some((d) => d.id !== v.coordinator && d.tier === "member")) {
    cluster.push(info("cluster.autoPlace", "New tabs", v.autoPlace ? "Start on the device with the most room" : `Start on ${coordinator}`));
    cluster.push(
      v.autoPlace
        ? { key: "cluster.autoPlace.off", type: "action", label: `Start New Tabs on ${coordinator}` }
        : { key: "cluster.autoPlace.on", type: "action", label: "Choose a Device for New Tabs", help: "A new tab in a Git project starts on the device with the most free memory and room. Private tabs, Home and its tabs stay, and a device running a benchmark gets none." },
    );
  }
  sections.push({ id: "cluster", title: v.name, fields: cluster, scopeLabel: "All devices" });

  // Upgrade
  if (v.upgrade) {
    const { rollout: r, offer, build } = v.upgrade;
    const fields: Json[] = [];
    const open = !!r && upgradeIsOpen(r);
    if (r) {
      const to = versionTitle(r.build.id);
      const state = { running: `Upgrading to ${to}`, paused: ["Paused", r.reason].filter(Boolean).join(" · "), done: `Finished · ${to}`, aborted: `Stopped · ${to}` }[r.state];
      fields.push(info("cluster.upgrade.status", "Status", state, r.state === "paused" ? { tone: "warning" } : {}));
      if (open) {
        for (const d of v.devices) {
          const step = r.devices[d.id];
          if (step) fields.push(info(`cluster.upgrade.device.${d.id}`, d.name, upgradeStep(step), ["held", "failed", "reverting"].includes(step.step) ? { tone: "warning" } : {}));
        }
        fields.push(
          r.state === "running"
            ? { key: "cluster.upgradePause", type: "action", label: "Pause Upgrade", help: "No other device starts. One that is restarting finishes." }
            : { key: "cluster.upgradeResume", type: "action", label: "Resume Upgrade", help: "A device that failed is tried again." },
        );
        fields.push({ key: "cluster.upgradeAbort", type: "action", label: "Stop Upgrade", confirmation: `Devices that already have ${to} keep it. The others stay as they are.`, destructive: true });
      }
    }
    if (offer && !open) {
      const to = versionTitle(build ?? "");
      fields.push(
        signed("cluster.upgrade", `Upgrade All Devices to ${to}…`, { kind: "share", also: [{ key: offer.key, label: offer.label, value: offer.value, revision: offer.revision }] }, {
          help: `One device at a time, ${coordinator} last. Each finishes its work first and goes back by itself if ${to} doesn't work there. Devices under a hold wait.`,
        }),
      );
    }
    sections.push({ id: "upgrade", title: "Upgrade", fields, scopeLabel: "All devices" });
  }

  // Join requests
  if (v.requests.length) {
    const fields: Json[] = [];
    for (const r of v.requests) {
      const kind = r.tier === "linux-member" ? "Linux member" : "Full member";
      const roles = r.roles.map((x) => ROLE_NAMES[x] ?? x).join(", ");
      fields.push(info(`cluster.request.${r.id}`, r.name, `${kind} · ${roles} · ${r.tailnetNode ? "verified by Tailscale" : "shows a code to type in"} · expires in ${until(r.expiresAt - v.now)}`));
      fields.push(
        signed(`cluster.approve.${r.id}`, `Approve ${r.name}…`, {
          kind: "join",
          requestId: r.id,
          name: r.name,
          publicKey: r.publicKey,
          tailnetNode: r.tailnetNode,
          tier: r.tier,
          roles: [...r.roles].sort(),
          nonce: r.nonce,
          expiresAt: r.expiresAt,
          needsCode: !r.tailnetNode,
          also: r.tier === "member" ? also : [],
        }),
      );
      fields.push({ key: `cluster.refuse.${r.id}`, type: "action", label: `Refuse ${r.name}`, destructive: true, confirmation: `${r.name} has to ask again to join.` });
    }
    sections.push({ id: "joinRequests", title: "Join requests", footer: "Nothing joins without an approval.", fields, scopeLabel: "All devices" });
  }

  // Members
  for (const d of v.devices) {
    const p = d.probe as { os?: string; osVersion?: string; arch?: string; cores?: number; totalRamGB?: number; freeRamGB?: number; disk?: { totalGB?: number; freeGB?: number } | null; gpu?: string; xcode?: string[]; simulatorRuntimes?: string[]; toolchain?: string[]; docker?: { engine?: string | null }; pendingManualSteps?: string[]; build?: string };
    const isCoordinator = d.id === v.coordinator;
    const linux = d.tier === "linux-member";
    const offline = !isCoordinator && v.now - d.lastSeen > OFFLINE_AFTER_MS;
    const state = offline ? "Offline" : ({ ready: "Ready", canary: "Trial period", cordoned: "Cordoned", draining: "Draining", drained: "Drained" } as Record<string, string>)[d.state] ?? d.state;
    const roles = d.roles.filter((r) => r !== "coordinator" || isCoordinator).map((r) => ROLE_NAMES[r] ?? r).join(", ");
    const ready = d.state === "ready" && !offline;
    const fields: Json[] = [
      info(`cluster.${d.id}.state`, "Status", offline ? `Offline · last seen ${ago(v.now - d.lastSeen)}` : d.state === "cordoned" || d.state === "drained" ? `${state} · takes no new work` : state, offline ? { tone: "warning" } : {}),
      info(`cluster.${d.id}.roles`, "Does", roles || "Nothing yet"),
    ];
    if (p.build) fields.push(info(`cluster.${d.id}.version`, "Version", versionTitle(p.build)));
    if (p.arch) fields.push(info(`cluster.${d.id}.system`, "System", [`${p.os ?? ""} ${p.osVersion ?? ""}`.trim(), p.arch, p.cores ? `${p.cores} cores` : ""].filter(Boolean).join(" · ")));
    if (p.totalRamGB) fields.push(info(`cluster.${d.id}.memory`, "Memory", `${num(p.freeRamGB ?? 0)} of ${num(p.totalRamGB)} GB free`));
    if (p.disk?.totalGB) fields.push(info(`cluster.${d.id}.disk`, "Disk", `${num(p.disk.freeGB ?? 0)} of ${num(p.disk.totalGB)} GB free`));
    if (p.gpu) fields.push(info(`cluster.${d.id}.gpu`, "GPU", p.gpu));
    if (p.xcode?.length) fields.push(info(`cluster.${d.id}.xcode`, "Xcode", p.xcode.join(", ")));
    if (p.simulatorRuntimes?.length) fields.push(info(`cluster.${d.id}.simulators`, "Simulator runtimes", p.simulatorRuntimes.join(", ")));
    if (p.toolchain?.length) fields.push(info(`cluster.${d.id}.toolchain`, "Build tools", p.toolchain.join(", ")));
    if (p.docker?.engine) fields.push(info(`cluster.${d.id}.docker`, "Docker", p.docker.engine));
    fields.push(info(`cluster.${d.id}.capabilities`, "Capabilities", d.capabilities.join(", ") || "Not checked yet"));
    if (linux) {
      fields.push(info(`cluster.${d.id}.signins`, "AI sign-ins", "None. Linux members take no AI sessions."));
    } else {
      for (const [id, label] of BACKEND_NAMES) {
        const s = d.signins[id] ?? "unknown";
        const text =
          s === "verified" ? (ready ? "Signed in · takes sessions" : "Signed in · not taking sessions now")
          : s === "expired" ? `Expired · sign in again on ${d.name}`
          : s === "signed-out" ? `Not signed in · sign in on ${d.name} to take sessions`
          : "Not checked · takes no sessions";
        fields.push(info(`cluster.${d.id}.signin.${id}`, label, text, s === "expired" ? { tone: "warning" } : {}));
        fields.push({ key: `cluster.verify.${d.id}.${id}`, type: "action", label: `Check ${label} Sign-In` });
      }
    }
    (p.pendingManualSteps ?? []).forEach((step, i) => fields.push(info(`cluster.${d.id}.step.${i}`, "Needs you", step, { tone: "warning" })));
    if (d.settings) fields.push({ key: `cluster.settings.${d.id}`, type: "action", label: `Settings on ${d.name}`, device: d.id });
    fields.push({ key: `cluster.check.${d.id}`, type: "action", label: "Check Again", help: "Reads the system, tools and sign-ins on the device again." });
    if (d.state === "ready" || d.state === "canary") fields.push({ key: `cluster.cordon.${d.id}`, type: "action", label: "Cordon", help: "No new work goes to it. Running work continues." });
    if (d.state === "cordoned" || d.state === "drained") fields.push({ key: `cluster.uncordon.${d.id}`, type: "action", label: "Uncordon", help: "Takes new work again." });
    if (d.state !== "draining" && d.state !== "drained") {
      fields.push({ key: `cluster.drain.${d.id}`, type: "action", label: "Drain", help: "Stops new work, lets running work finish and brings its tabs home.", confirmation: `Work still running on ${d.name} after 10 minutes is cancelled.` });
    }
    if (!isCoordinator && next && !next.voters && d.tier === "member" && (d.id === next.standby || d.capabilities.includes(COPY_CAPABILITY))) {
      // Without `signed` no phone offers to approve it: only this device's own window can.
      const once = v.local ? {} : { signed: undefined, readOnlyReason: `Do this once on ${coordinator}.` };
      fields.push(
        d.id === next.standby
          ? { ...signed("cluster.standbyOff", "Stop Keeping a Copy…", { kind: "standbyOff", name: d.name, host: coordinator }), ...once }
          : { ...signed(`cluster.standby.${d.id}`, `Make ${d.name} the Standby…`, { kind: "standby", name: d.name, host: coordinator }, { help: `It keeps a copy of the cluster's records and can take over from ${coordinator} when you say so.` }), ...once },
      );
    }
    if (!isCoordinator) {
      const base = { kind: "remove", deviceId: d.id, name: d.name, publicKey: d.publicKey, epoch: v.epoch };
      fields.push(signed(`cluster.remove.${d.id}`, `Remove ${d.name}…`, { ...base, lost: false }, { destructive: true }));
      fields.push(signed(`cluster.removeLost.${d.id}`, "Remove as Lost or Stolen…", { ...base, lost: true }, { destructive: true }));
    }
    sections.push({ id: `member.${d.id}`, title: d.name, link: true, summary: [state, versionTitle(p.build ?? ""), linux ? "Linux member" : "", roles].filter(Boolean).join(" · "), fields, scopeLabel: d.name });
  }

  // Services
  for (const s of v.services ?? []) {
    const id = `cluster.service.${s.name}`;
    const on = s.device ? nameOf(s.device) : "";
    const state = ({ running: `Running on ${on}`, starting: `Starting on ${on}`, moving: "Moving", off: "Stopped", "no-host": "No eligible host" } as Record<string, string>)[s.state] ?? "Waiting for a device";
    const warns = s.state === "no-host" || (s.state !== "moving" && s.detail !== "");
    const keeper = nameOf(s.data.device ?? "");
    const fields: Json[] = [
      info(`${id}.status`, "Status", s.state === "no-host" ? s.detail : [state, s.detail].filter(Boolean).join(" · "), warns ? { tone: "warning" } : {}),
      info(`${id}.runsOn`, "Runs on", s.data.kind === "device" ? `Only ${keeper}, which keeps its data` : s.requires.length ? `Any device with ${s.requires.join(", ")}` : "Any device"),
      info(`${id}.address`, "Address", s.portProblem || `Port ${s.port} on ${coordinator}, wherever it runs`, s.portProblem ? { tone: "error" } : {}),
    ];
    if (s.data.kind === "shared") fields.push(info(`${id}.data`, "Data", `In ${(s.data.paths ?? []).join(", ")}, which each device needs`));
    if (s.data.kind === "folder") {
      const copied = s.copiedAt > 0 && s.device !== v.coordinator ? `Copied to ${coordinator} ${ago(v.now - s.copiedAt)}. If ${on || "its device"} fails, later changes are lost.` : "";
      fields.push(info(`${id}.data`, "Data", [`${s.data.path ?? ""} moves with it`, copied].filter(Boolean).join(" · ")));
    }
    if (s.data.kind === "device") fields.push(info(`${id}.data`, "Data", `Never leaves ${keeper}`));
    for (const r of s.refusals) fields.push(info(`${id}.not.${r.name}`, `Not on ${r.name}`, `It ${r.reason}`));
    if (s.state !== "off" && s.state !== "moving") {
      for (const t of s.targets) fields.push({ key: `cluster.serviceMove.${s.name}.${t}`, type: "action", label: `Move to ${nameOf(t)}`, confirmation: `${s.title} pauses for a moment while it moves.` });
      if (s.device) fields.push({ key: `cluster.serviceRestart.${s.name}`, type: "action", label: "Restart" });
      fields.push({ key: `cluster.serviceStop.${s.name}`, type: "action", label: "Stop", confirmation: `${s.title} stays stopped until you start it.`, destructive: true });
    }
    if (s.state === "off") fields.push({ key: `cluster.serviceStart.${s.name}`, type: "action", label: "Start" });
    sections.push({ id: `service.${s.name}`, title: s.title, link: true, summary: state, fields, scopeLabel: "All devices" });
  }

  // Approvers
  const approvers: Json[] = [];
  for (const a of v.approvers) {
    approvers.push(info(`cluster.approver.${a.id}`, a.name, `Can approve · key ${fingerprint(a.publicKey)}`));
    approvers.push(signed(`cluster.revoke.${a.id}`, `Stop ${a.name} From Approving…`, { kind: "revoke", id: a.id, name: a.name, publicKey: a.publicKey, epoch: v.epoch }, { destructive: true }));
  }
  for (const a of v.approverRequests) {
    approvers.push(info(`cluster.waiting.${a.id}`, a.name, `${a.attested ? "" : "Unverified · "}Asks to approve · key ${fingerprint(a.publicKey)}. Check that it shows the same key.`, { tone: "warning" }));
    approvers.push({
      key: `cluster.trust.${a.id}`,
      type: "action",
      label: `Let ${a.name} Approve…`,
      ...(v.local ? {} : { readOnly: true, readOnlyReason: `Confirm this once on ${coordinator}.` }),
    });
  }
  if (!v.local) approvers.push(signed("cluster.enroll", "Use This Device to Approve…", { kind: "enroll", host: coordinator }));
  if (approvers.length) sections.push({ id: "approvers", title: "Who can approve", footer: `${coordinator} can always approve. Another device signs with its own Face ID, Touch ID or Windows Hello key.`, fields: approvers, scopeLabel: "All devices" });

  // Paired clients
  if (v.clients?.length) {
    const fields: Json[] = [];
    for (const c of v.clients) {
      const where = c.main ? "Reaches every device" : `Reaches ${c.via.map((x) => nameOf(x.member)).join(", ")}`;
      fields.push(info(`cluster.client.${c.id}`, c.name, `${where} · paired ${ago(v.now - c.createdAt)} · key ${fingerprint(c.publicKey)}`));
      fields.push(signed(`cluster.unpair.${c.id}`, `Remove ${c.name}…`, { kind: "revoke", id: c.id, name: c.name, publicKey: c.publicKey, epoch: v.epoch }, { destructive: true, help: "It can't connect any more. A device that hasn't been opened since the last update has to pair again; the others stay connected." }));
    }
    sections.push({ id: "clients", title: "Paired devices", footer: `These stay connected when another device takes over from ${coordinator}.`, fields, scopeLabel: "All devices" });
  }

  // Secrets
  if (v.secrets.length || v.audit.length) {
    const scopeText = (s: DevicesView["secrets"][number]["scope"]) =>
      [s.allMembers ? "All full members" : "", s.roles?.length ? `Devices with ${s.roles.join(", ")}` : "", s.devices?.length ? `Only ${s.devices.map(nameOf).join(", ")}` : ""].filter(Boolean).join(" · ") || "No device";
    sections.push({
      id: "secrets",
      title: "Secrets",
      footer: "Names and scopes only. Values never leave the sealed store except to a job on a device in scope.",
      fields: v.secrets.map((s) => info(`cluster.secret.${s.name}`, s.name, `${scopeText(s.scope)} · version ${s.version}${s.pending.length ? ` · waiting for ${s.pending.map(nameOf).join(", ")}` : ""}`)),
      scopeLabel: "All devices",
    });
    sections.push({
      id: "secretAudit",
      title: "Secret use",
      link: true,
      summary: v.auditProblem ? "Problem found" : plural(v.audit.length, "recent use"),
      fields: [
        v.auditProblem ? info("cluster.audit.state", "Record", v.auditProblem, { tone: "error" }) : info("cluster.audit.state", "Record", "Complete and unedited"),
        ...v.audit.map((a) => info(`cluster.audit.${a.seq}`, a.secret, `version ${a.version} · ${nameOf(a.device)} · ${a.job} · ${ago(v.now - a.at)}`)),
      ],
      scopeLabel: "All devices",
    });
  }

  // Leases and holds
  const work: Json[] = [];
  for (const l of v.leases) {
    work.push(info(`cluster.lease.${l.resource}`, l.resource, `Held by ${l.holder} on ${nameOf(l.deviceId)} · generation ${l.generation} · ${until(l.expiresAt - v.now)} left`));
    work.push({ key: `cluster.breakLease.${l.resource}`, type: "action", label: `Break Lease on ${l.resource}`, destructive: true, confirmation: `${l.holder} loses it now, and anything it does with it afterwards is refused.` });
  }
  for (const h of v.holds) {
    const scope = h.scope === "cluster" ? "All devices" : h.scope === "role:coordinator" ? "The coordinator" : nameOf(h.scope.replace(/^device:/, ""));
    work.push(info(`cluster.hold.${h.id}`, "Deploy hold", `${scope} · ${h.reason} · set by ${h.source}${h.until ? ` · ${until(h.until - v.now)} left` : ""}`));
    work.push({ key: `cluster.liftHold.${h.id}`, type: "action", label: "Lift Hold", confirmation: "Updates and restarts it was stopping can go ahead." });
  }
  if (work.length) sections.push({ id: "leases", title: "Leases and holds", fields: work, scopeLabel: "All devices" });

  // Workers without Cantrip
  if (v.workers.length) {
    sections.push({
      id: "workers",
      title: "Workers without Cantrip",
      footer: "From workers.json. Gate offload stays as you set it.",
      fields: v.workers.map((w) => info(`cluster.worker.${w.id}`, w.name, `${w.state === "cordoned" ? "Cordoned" : "Ready"} · gate offload ${w.gateOffload ? "on" : "off"}`)),
      scopeLabel: "All devices",
    });
  }
  return sections;
}

/** Reads the kernel into the view. */
export function devicesView(k: ClusterKernel, opts: { local: boolean; now: number; share: ShareItem[]; selfSettings: boolean; upgrade?: UpgradeView; voters?: Succession["voters"] }): DevicesView {
  k.tick(opts.now);
  const problem = k.verifyAudit();
  return {
    name: k.clusterName,
    epoch: k.epoch,
    coordinator: k.coordinatorId ?? "",
    recoveryKey: k.hasRecoveryKey(),
    local: opts.local,
    now: opts.now,
    devices: k.devices().map((d) => ({ id: d.id, name: d.name, publicKey: d.publicKey, tier: d.tier, roles: d.roles, state: d.state, protocol: d.protocol, capabilities: d.capabilities, signins: d.signins, probe: d.probe, lastSeen: d.lastSeen, settings: d.tier === "member" && d.id !== k.coordinatorId && !!k.deviceSettings(d.id) })),
    requests: k.pendingRequests(opts.now).map((r) => ({ id: r.id, name: r.name, publicKey: r.publicKey, tailnetNode: r.tailnetNode, tier: r.tier, roles: r.requestedRoles, nonce: r.nonce, expiresAt: r.expiresAt })),
    approvers: k.approvers(),
    approverRequests: k.approverRequests(opts.now),
    clients: clientsOf(k).filter((c) => !c.revokedAt),
    secrets: k.secretList(),
    audit: k.auditEntries().slice(-20).reverse(),
    auditProblem: problem ? `Entry ${problem.seq}: ${problem.reason}` : "",
    leases: k.leases(opts.now),
    holds: k.holds(opts.now),
    share: opts.share,
    succession: opts.voters ? { voters: opts.voters } : standbyId(k) ? { standby: standbyId(k)!, copying: !!standbyHeard(k) } : {},
    ...(opts.upgrade?.offer || opts.upgrade?.rollout ? { upgrade: opts.upgrade } : {}),
    workers: k.attachedWorkers().map((w) => ({ id: String(w.id), name: String(w.name), state: String(w.state), gateOffload: ((w.gateOffload ?? (w.deviceSettings as Json | undefined)?.gateOffload) as { enabled?: boolean } | undefined)?.enabled === true })),
  };
}
