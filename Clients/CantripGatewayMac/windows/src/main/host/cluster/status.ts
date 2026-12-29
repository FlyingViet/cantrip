// `cantrip cluster status`: the text and JSON views (design section 10.6). With no
// kernel file the view is computed without creating one: one device, every role.
import { CLUSTER_PROTOCOL_VERSION, TIER_ROLES, type Role } from "./protocol";
import type { ClusterKernel, DeviceRecord } from "./kernel";
import type { Membership } from "./member";
import { COORDINATOR_SILENT_AFTER_MS, lastReportText, NOT_REPORTING, reportFields } from "./reporting";
import { isWhole, votingLine, type VotingStatus } from "./votingStatus";

export interface StatusDevice {
  id: string;
  name: string;
  tier: string;
  roles: string[];
  /** The kernel's state, or "not-reporting" once a device in use is silent for a minute. */
  state: string;
  /** Absent for the device that answers and on a single device. */
  reporting?: boolean;
  lastReportAt?: number;
  lastReport?: string;
  protocol: number;
  load: string;
  capabilities: string[];
  backends: string[];
  probe: Record<string, unknown>;
  pending: string[];
}

export interface ClusterStatus {
  cluster: boolean;
  clusterId: string | null;
  name: string;
  epoch: number;
  coordinator: string | null;
  protocol: number;
  devices: StatusDevice[];
  holds: Array<{ scope: string; reason: string; source: string; until: number | null }>;
  leases: Array<{ resource: string; holder: string; device: string; generation: number; expiresAt: number }>;
  secrets: Array<{ name: string; version: number; scope: unknown; recipients: string[]; pending: string[] }>;
  joinRequests: Array<{ id: string; device: string; name: string; tier: string; roles: string[]; viaTailnet: boolean; expiresAt: number }>;
  recoveryKey: boolean;
  /** Which devices keep the records, and whether all of them do. Absent on a member. */
  kernel?: { voters: string[]; ready: string[]; state: "ok" | "degraded" | "no-majority" | "unknown"; line?: string };
}

export function roleLabel(d: { tier: string; roles: string[] }): string {
  if (d.tier !== "member") return `${d.roles.join(" ")} (${d.tier === "witness" ? "witness" : "linux member"})`.trim();
  return d.roles.join(" ");
}

function load(d: DeviceRecord): string {
  const p = d.probe as { freeRamGB?: number; totalRamGB?: number; slotsFree?: number; slotsTotal?: number };
  if (p.totalRamGB == null) return "—";
  const used = Math.max(0, Math.round((p.totalRamGB - (p.freeRamGB ?? 0)) * 10) / 10);
  return `${used} of ${p.totalRamGB} GB · ${p.slotsTotal ?? 1} slots`;
}

export function singleDeviceStatus(name: string): ClusterStatus {
  const roles = [...TIER_ROLES.member] as Role[];
  return {
    cluster: false,
    clusterId: null,
    name: "Cantrip",
    epoch: 0,
    coordinator: "this-device",
    protocol: CLUSTER_PROTOCOL_VERSION,
    devices: [{ id: "this-device", name, tier: "member", roles, state: "ready", protocol: CLUSTER_PROTOCOL_VERSION, load: "—", capabilities: [], backends: [], probe: {}, pending: [] }],
    holds: [],
    leases: [],
    secrets: [],
    joinRequests: [],
    recoveryKey: false,
  };
}

/** A member's own view: itself, who coordinates it and what still needs a person here. */
export function memberStatus(m: Membership, steps: Record<string, string[]>, name: string, now: number): ClusterStatus {
  const heard = m.lastHeartbeat, silent = heard > 0 && now - heard > COORDINATOR_SILENT_AFTER_MS;
  const device = (id: string, label: string, roles: string[], state: string, pending: string[]): StatusDevice => ({ id, name: label, tier: "member", roles, state, protocol: CLUSTER_PROTOCOL_VERSION, load: "—", capabilities: [], backends: [], probe: {}, pending });
  return {
    ...singleDeviceStatus(name),
    cluster: true,
    clusterId: m.clusterId,
    name: m.cluster?.name ?? "Cantrip",
    epoch: m.epoch,
    coordinator: m.cluster?.coordinatorId ?? null,
    devices: [
      {
        ...device(m.cluster?.coordinatorId ?? "coordinator", m.cluster?.coordinatorName ?? "Coordinator", ["coordinator"], silent ? NOT_REPORTING : "ready", []),
        ...(heard > 0 ? { reporting: !silent, lastReportAt: heard, lastReport: new Date(heard).toISOString() } : {}),
      },
      device(m.deviceId, name, m.roles, m.state, Object.keys(steps).sort().flatMap((k) => steps[k])),
    ],
    recoveryKey: true,
  };
}

export function clusterStatus(k: ClusterKernel, now: number, voting: VotingStatus | null = null): ClusterStatus {
  try {
    k.tick(now);
  } catch {
    /* no majority of the voters: what is known is still worth showing */
  }
  const plan = JSON.parse(k.meta("voters.plan") || "null") as { nodes: Array<{ id: string }> } | null;
  const voters = k.isReplicated ? (plan?.nodes ?? []).map((n) => n.id).sort() : [k.coordinatorId ?? ""];
  return {
    cluster: true,
    clusterId: k.clusterId,
    name: k.clusterName,
    epoch: k.epoch,
    coordinator: k.coordinatorId,
    protocol: CLUSTER_PROTOCOL_VERSION,
    devices: k.devices().map((d) => ({
      id: d.id,
      name: d.name,
      tier: d.tier,
      roles: d.id === k.coordinatorId ? d.roles : d.roles.filter((r) => r !== "coordinator"),
      ...reportFields(d, k.coordinatorId, now),
      protocol: d.protocol,
      load: load(d),
      capabilities: d.capabilities,
      backends: Object.entries(d.signins)
        .filter(([, v]) => v === "verified")
        .map(([b]) => b)
        .sort(),
      probe: d.probe,
      pending: Array.isArray((d.probe as { pendingManualSteps?: string[] }).pendingManualSteps) ? (d.probe as { pendingManualSteps: string[] }).pendingManualSteps : [],
    })),
    holds: k.holds(now).map((h) => ({ scope: h.scope, reason: h.reason, source: h.source, until: h.until })),
    leases: k.leases(now).map((l) => ({ resource: l.resource, holder: l.holder, device: l.deviceId, generation: l.generation, expiresAt: l.expiresAt })),
    secrets: k.secretList(),
    joinRequests: k.pendingRequests(now).map((r) => ({ id: r.id, device: r.deviceId, name: r.name, tier: r.tier, roles: r.requestedRoles, viaTailnet: !!r.tailnetNode, expiresAt: r.expiresAt })),
    recoveryKey: k.hasRecoveryKey(),
    kernel: !k.isReplicated && !plan
      ? { voters, ready: voters, state: "ok" }
      : {
          voters,
          ready: k.isReplicated ? (voting?.ready ?? []) : voters,
          state: !k.isReplicated ? "ok" : !voting ? "unknown" : isWhole(voting) ? "ok" : voting.leads ? "degraded" : "no-majority",
          line: voting ? votingLine(voting) : "state unknown: Cantrip isn't running here",
        },
  };
}

function pad(s: string, n: number): string {
  return s.length >= n ? `${s} ` : s + " ".repeat(n - s.length);
}

export function renderStatus(s: ClusterStatus, now = Date.now()): string {
  const lines: string[] = [];
  if (!s.cluster) {
    const d = s.devices[0];
    lines.push(`One device · ${d.name} holds every role · protocol ${s.protocol}`);
    lines.push("");
    lines.push(`${pad("DEVICE", 14)}${pad("ROLES", 44)}STATE`);
    lines.push(`${pad(d.name, 14)}${pad(d.roles.join(" "), 44)}${d.state}`);
    return lines.join("\n");
  }
  const coord = s.devices.find((d) => d.id === s.coordinator);
  lines.push(`Cluster ${s.name} · ${s.devices.length} device${s.devices.length === 1 ? "" : "s"} · coordinator ${coord?.name ?? s.coordinator ?? "none"} (epoch ${s.epoch}) · protocol ${s.protocol}`);
  if (s.kernel?.line) lines.push(`Kernel ${s.kernel.line}`);
  lines.push("");
  const many = s.devices.length > 1;
  // On the coordinator its own row has nobody to report to; on a member that row says when the coordinator last answered.
  const own = s.kernel ? s.coordinator : null;
  const last = (d: StatusDevice) => (d.id === own ? "coordinator" : d.lastReportAt ? lastReportText(d.lastReportAt, now) : "—");
  lines.push(`${pad("DEVICE", 16)}${pad("ROLES", 44)}${pad("STATE", many ? 15 : 10)}${pad("PROTO", 7)}${many ? pad("LAST REPORT", 32) : ""}LOAD`);
  for (const d of s.devices) lines.push(`${pad(d.name, 16)}${pad(roleLabel(d), 44)}${pad(d.state.replace("-", " "), many ? 15 : 10)}${pad(String(d.protocol), 7)}${many ? pad(last(d), 32) : ""}${d.load}`);
  lines.push("", "CAPABILITIES");
  for (const d of s.devices) lines.push(`${pad(d.name, 16)}${d.capabilities.join(" ") || "—"}`);
  const probed = s.devices.filter((d) => d.probe && (d.probe as { arch?: string }).arch);
  if (probed.length) {
    lines.push("", "PROBE");
    for (const d of probed) {
      const p = d.probe as { os?: string; osVersion?: string; arch?: string; cores?: number; totalRamGB?: number; hostTotalRamGB?: number; disk?: { freeGB: number; totalGB: number } | null; docker?: { engine: string | null; note: string } };
      const disk = p.disk ? `${p.disk.freeGB} of ${p.disk.totalGB} GB free` : "disk unknown";
      const docker = p.docker ? (p.docker.engine ? `Docker ${p.docker.engine}` : `Docker: ${p.docker.note}`) : "";
      lines.push(`${pad(d.name, 16)}${p.os} ${p.arch} · ${p.cores} cores · ${p.totalRamGB} GB${p.hostTotalRamGB ? ` (container limit; host ${p.hostTotalRamGB} GB)` : ""} · ${disk} · ${docker}`);
    }
  }
  lines.push("", "BACKENDS (signed in)");
  for (const d of s.devices) lines.push(`${pad(d.name, 16)}${d.tier === "witness" ? "none (a witness only votes)" : d.tier === "linux-member" ? "none (Linux members take no AI sessions)" : d.backends.join(" ") || "none · sign in on this device to take sessions"}`);
  const needs = s.devices.filter((d) => d.pending.length);
  if (needs.length) {
    lines.push("", "NEEDS YOU");
    for (const d of needs) for (const p of d.pending) lines.push(`${pad(d.name, 16)}${p}`);
  }
  if (s.joinRequests.length) {
    lines.push("", "JOIN REQUESTS");
    for (const r of s.joinRequests) lines.push(`${pad(r.id.slice(0, 8), 16)}${r.name} (${r.tier}) asks for ${r.roles.join(" ")}${r.viaTailnet ? "" : " · needs the code shown on the device"}`);
  }
  if (s.secrets.length) {
    lines.push("", "SECRETS (names and scopes only)");
    for (const x of s.secrets) lines.push(`${pad(x.name, 16)}v${x.version} · ${x.recipients.length} device(s)${x.pending.length ? ` · waiting: ${x.pending.join(" ")}` : ""}`);
  }
  if (s.leases.length) {
    lines.push("", "LEASES");
    for (const l of s.leases) lines.push(`${pad(l.resource, 16)}${l.holder} on ${l.device} · generation ${l.generation}`);
  }
  if (s.holds.length) {
    lines.push("", "HOLDS");
    for (const h of s.holds) lines.push(`deploy hold (${h.scope}) · ${h.reason} · from ${h.source}`);
  }
  if (!s.recoveryKey && s.devices.length > 1) lines.push("", "No offline recovery key yet: run `cantrip cluster recovery-key --out <file>` and keep it in your password manager.");
  return lines.join("\n");
}
