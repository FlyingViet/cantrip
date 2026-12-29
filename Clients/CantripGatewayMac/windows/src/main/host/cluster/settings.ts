// Settings on the Windows host once there is more than one device (design section 19): scopes on every
// field, the Devices page, `?device=`, signed changes and the coordinator's sync into the kernel. The
// macOS host's ClusterSettings.swift does the same. Loaded only with a cluster; on a single device the
// manifest, its revision and what runs are what they were.
import { existsSync, readFileSync } from "node:fs";
import { ClusterAdoption, type AdoptionDeps, type MainAdoptionDeps } from "./adoptionHost";
import type { HostBackendMonitor } from "../cliDiscovery";
import { HOST_BACKENDS, type ClusterSettingsView, type HostBackendKind, type HostConfig, type HostConfigStore, type HostListenerStatus } from "../hostConfig";
import { BUNDLE_LABELS, HostBundles, MCP_KEY, POLICY_KEY, SKILLS_KEY } from "./bundles";
import { type ClusterClients, clientsOf, revokeClient } from "./clients";
import { fingerprint, hashHex, sign, type DeviceKeyPair } from "./crypto";
import { BACKEND_NAMES, devicesSections, devicesView, SIGNED_REASON, type Json, type ShareItem, type Succession } from "./devicesPage";
import { ClusterError } from "./errors";
import { type HostMember, SEED_PREFIX } from "./hostMember";
import type { ClusterKernel } from "./kernel";
import { migrateWorkers } from "./migration";
import type { ConfirmOwner } from "./ownerPresence";
import { probeLocal, type ProbeReport } from "./probe";
import { approvalText, approverRevokeText, approverText, CLUSTER_PROTOCOL_VERSION, type JoinApproval, removalText, settingText } from "./protocol";
import { isClusterScope, scopeOf, SCOPES, UNLISTED } from "./scopes";
import { reports } from "./reporting";
import type { ClusterService } from "./service";
import { chooseStandby, setStandby, standbyHeard, standbyId } from "./standby";
import { COPY_CAPABILITY } from "./standbyFeed";
import type { ClusterTakeover } from "./takeover";
import { parseValue, sortedJSON, valueText } from "./valueText";
import { secretLabel } from "./push";

export const SIGNED_LABELS: Record<string, string> = { allowActions: "Act on my behalf" };
const RELOADED = "Settings changed on another device. They've been reloaded; try again.";
/** What another device may never change here: this PC's connection, paths and keys. */
const LOCAL_ONLY = new Set(["remoteAccessEnabled", "lanPort", "tailscaleURL", "configureTailscale", "showPairingLink", "rotatePairingToken", "keepRunningInBackground", "launchAtLogin", "globalHotkey"]);

export class SettingsRefusal extends Error {
  constructor(readonly status: number, message: string, readonly fields: Record<string, string> = {}) {
    super(message);
  }
}

export interface ClusterSettingsDeps {
  config: HostConfigStore;
  bundles: HostBundles;
  monitor: Pick<HostBackendMonitor, "snapshot" | "checkOne">;
  service: ClusterService;
  member: HostMember;
  kernel(): ClusterKernel | null;
  /** Makes this PC the first device of a new cluster, once. */
  found(): ClusterKernel;
  deviceKey(): DeviceKeyPair;
  /** Windows Hello, before this PC's key signs anything. */
  confirmOwner: ConfirmOwner;
  listener(): HostListenerStatus;
  /** Saves validated changes with every side effect the Settings route has. */
  applyChanges(changes: Record<string, unknown>): Promise<void>;
  workersFile: string;
  diskPath: string;
  /** This Cantrip's, for the version column. */
  version?: string;
  clusterDir: string;
  hostName(): string;
  /** The window with the code, and what the tests replace. */
  adoption?: Pick<AdoptionDeps, "showScreen" | "interfaces" | "announce" | "attest" | "notify"> & Pick<MainAdoptionDeps, "browse" | "browseMs"> & { address?(): string };
  probe?: () => Promise<ProbeReport>;
  clients: Pick<ClusterClients, "changed">;
  /** Taking over from a coordinator that is gone. */
  takeover: Pick<ClusterTakeover, "offer" | "atConsole">;
  /** How the voters are, on their coordinator. */
  voters?: () => Succession["voters"];
  /** This build comes with the cluster's store. */
  canVote?: () => boolean;
  now?: () => number;
  commandMs?: number;
  log?: (line: string) => void;
}

export interface Approval {
  signerId: string;
  code: string;
  signature: string;
  also: Record<string, string>;
}

function readApproval(value: unknown): Approval {
  const v = (value && typeof value === "object" ? value : {}) as Record<string, unknown>;
  const text = (x: unknown) => (typeof x === "string" ? x : "");
  const also = (v.also && typeof v.also === "object" ? v.also : {}) as Record<string, unknown>;
  return { signerId: text(v.signerId), code: text(v.code).replace(/\D/g, ""), signature: text(v.signature), also: Object.fromEntries(Object.entries(also).filter((e): e is [string, string] => typeof e[1] === "string")) };
}

export class ClusterSettings implements ClusterSettingsView {
  private bodies: { at: number; all: Record<string, string> } | null = null;
  private applying = false;
  private probedAt = 0;
  private probing = false;
  private statusTimer: ReturnType<typeof setInterval> | null = null;
  private closed = false;
  readonly adoption: ClusterAdoption;

  constructor(private readonly d: ClusterSettingsDeps) {
    d.member.local = {
      apply: (key, text) => this.applyValue(key, text),
      settings: () => this.ownSettings(),
      run: (command) => this.runCommand(command),
      probe: () => this.probe(),
      applyBundle: (key, body, managed) => d.bundles.apply(key, body, managed),
    };
    d.member.onChange = () => this.refresh();
    this.adoption = new ClusterAdoption({
      address: () => d.listener().tailscaleURL,
      ...d.adoption,
      dir: d.clusterDir, hostName: () => d.hostName(), member: d.member, kernel: () => d.kernel(), found: () => d.found(), deviceKey: () => d.deviceKey(),
      now: () => this.now(), refresh: () => this.refresh(), log: d.log,
      clustered: () => this.coordinates, share: () => this.share(), confirm: (reason) => this.confirm(reason),
      signatures: (...args) => this.signatures(...args), admit: (...args) => this.admit(...args),
    });
  }

  private now(): number {
    return this.d.now ? this.d.now() : Date.now();
  }

  // ---- which kind of device this is ----

  private get membership() {
    return this.d.member.membership();
  }

  /** Another device is in the cluster, or something is waiting for the owner. */
  get coordinates(): boolean {
    const k = this.d.kernel();
    return !!k?.clusterId && (k.devices().length > 1 || k.pendingRequests(this.now()).length > 0 || k.approverRequests(this.now()).length > 0 || k.approvers().length > 0);
  }

  /** The kernel when settings are shared with another full member (a Linux member takes none). */
  private sharing(): ClusterKernel | null {
    const k = this.d.kernel();
    return k?.clusterId && k.devices().some((d) => d.tier === "member" && d.id !== k.coordinatorId) ? k : null;
  }

  /** Starts or stops what only a cluster needs, then syncs. */
  refresh(): void {
    if (this.closed) return; // An answer to a heartbeat from before.
    this.d.config.setClusterView(this);
    if (this.membership) this.d.member.start();
    else this.d.member.stop();
    this.settle();
  }

  close(): void {
    this.closed = true;
    this.adoption.screen.close();
    this.d.member.stop();
    if (this.statusTimer) clearInterval(this.statusTimer);
    this.d.config.setClusterView(null);
  }

  // ---- values ----

  current(key: string): string | null {
    const c = this.d.config.current;
    if (key === "limitFallbackEntries") return valueText(c.usageFallback.map((e) => ({ backend: e.backend, model: e.model, effort: e.effort })));
    if (!isClusterScope(scopeOf(key))) return null;
    return valueText((c as unknown as Record<string, unknown>)[key]);
  }

  /** Sets a verified cluster value the way this PC's Settings would. */
  applyValue(key: string, text: string): { stored: string } | { step: string } | null {
    if (!isClusterScope(scopeOf(key)) && !(UNLISTED as readonly string[]).includes(key)) return null;
    if (this.current(key) === text) return { stored: text };
    const value = parseValue(text);
    let updates: Partial<HostConfig>;
    let step: string | null = null;
    if (key === "limitFallbackEntries") {
      if (!Array.isArray(value)) return { step: "The shared fallback order couldn't be read" };
      const entries = (value as Array<Record<string, unknown>>).filter((e) => HOST_BACKENDS.includes(e?.backend as HostBackendKind));
      updates = { usageFallback: entries.slice(0, 8).map((e) => ({ backend: e.backend as HostBackendKind, model: String(e.model ?? ""), effort: String(e.effort ?? "") })) };
    } else {
      const checked = this.d.config.validateChanges({ [key]: value }, true);
      if (checked.errors[key]) step = key === "backend" ? `This PC can't use ${String(value)}, so it keeps ${this.d.config.current.backend}` : `The shared ${key} doesn't work on this PC, so it keeps its own`;
      updates = checked.updates;
    }
    if (step) return { step };
    this.applying = true;
    try {
      this.d.config.update(updates);
    } finally {
      this.applying = false;
    }
    return { stored: this.current(key)! };
  }

  /** After settings change: the coordinator copies unsigned values into the kernel; values changed around Settings go back. */
  settle(): void {
    if (this.applying) return;
    if (this.membership) {
      for (const [key, text] of Object.entries(this.d.member.state.values)) {
        if (this.current(key) !== text) this.applyValue(key, text);
      }
      return;
    }
    const k = this.sharing();
    if (!k) return;
    const rows = k.clusterSettings();
    const sync = (key: string, row: string) => {
      const text = this.current(key);
      if (text !== null && rows[row] !== text) k.setClusterSetting(row, text, k.settingsRevision);
    };
    for (const key of [...SCOPES.cluster, ...UNLISTED]) sync(key, key);
    for (const key of SCOPES.deviceSeeded) sync(key, SEED_PREFIX + key);
    for (const key of SCOPES.clusterSigned) {
      if (rows[key] !== undefined && rows[key] !== this.current(key)) {
        this.d.log?.(`cluster: ${key} needs an approval to change; put it back`);
        this.applyValue(key, rows[key]);
      }
    }
  }

  // ---- manifest ----

  stamp(): string | null {
    const m = this.membership;
    if (m?.cluster) return hashHex(sortedJSON([m.clusterId, m.state, m.roles, m.cluster.coordinatorName, this.d.member.state.settingsRevision, this.d.member.state.steps, this.d.member.online, ...(this.d.takeover.offer() ? ["takeover"] : [])])).slice(0, 12);
    const k = this.d.kernel();
    const found = this.adoption.stamp();
    if (!k || !this.coordinates) return found?.slice(0, 12) ?? null;
    const at = this.now();
    return hashHex(
      sortedJSON([
        k.epoch, k.settingsRevision, k.hasRecoveryKey(), standbyId(k), !!standbyHeard(k), this.d.voters?.() ?? null,
        k.devices().map((d) => [d.id, d.state, d.roles, d.probe, d.signins, reports(d, k.coordinatorId, at)]),
        k.pendingRequests(at).map((r) => r.id), k.approvers().map((a) => a.id), k.approverRequests(at).map((a) => a.id), clientsOf(k).map((c) => [c.id, c.name, c.revokedAt]),
        k.secretList(), k.auditEntries().length, k.leases(at).map((l) => [l.resource, l.generation]), k.holds(at).map((h) => h.id), this.share(), ...(found ? [found] : []),
      ]),
    ).slice(0, 12);
  }

  decorate(manifest: Json, local: boolean): Json {
    const own = this.membership?.cluster ? this.membership : null;
    if (!own && !this.coordinates) return this.adoption.decorate(manifest, local);
    const device = String(manifest.mac ?? "");
    const shared = this.sharing();
    const pages = (manifest.pages as Json[]).map((page) => {
      let sections = (page.sections as Json[]).map((section) => {
        const labels: string[] = [];
        const fields = (section.fields as Json[]).map((f) => {
          const field = { ...f };
          const key = String(f.key);
          const scope = scopeOf(key);
          if (!scope) return field;
          field.scope = scope;
          field.scopeLabel = isClusterScope(scope) ? "All devices" : device;
          labels.push(field.scopeLabel as string);
          if (own && isClusterScope(scope)) {
            field.readOnly = true;
            field.readOnlyReason = this.d.member.online ? `Change this on ${own.cluster!.coordinatorName}. It applies to all devices.` : `Can't reach ${own.cluster!.coordinatorName}. This is the last value it sent.`;
          } else if (scope === "clusterSigned" && shared) {
            field.signed = { kind: "setting", key, revision: shared.settingsRevision + 1, ...(local ? { byHost: true } : {}) };
            if (!local) {
              field.readOnly = true;
              field.readOnlyReason = SIGNED_REASON;
            }
          }
          return field;
        });
        // One label for the section when its fields agree; otherwise one per field.
        if (labels.length !== fields.length || new Set(labels).size !== 1) return { ...section, fields };
        for (const f of fields) delete f.scopeLabel;
        return { ...section, fields, scopeLabel: labels[0] };
      });
      if (page.id !== "macs") return { ...page, sections };
      sections = [...(own ? this.memberSections(local) : this.coordinatorSections(local)), ...sections] as typeof sections;
      return { ...page, title: "Devices", sections };
    });
    const k = this.d.kernel();
    const cluster = own
      ? { name: own.cluster!.name, device: own.deviceId, coordinator: own.cluster!.coordinatorId, coordinatorName: own.cluster!.coordinatorName }
      : { name: k!.clusterName, device: k!.coordinatorId ?? "", coordinator: k!.coordinatorId ?? "", coordinatorName: device };
    return { ...manifest, pages, cluster };
  }

  private coordinatorSections(local: boolean): Json[] {
    if (this.now() - this.probedAt > 300_000) void this.probeSelf();
    const sections = devicesSections(devicesView(this.d.kernel()!, { local, now: this.now(), share: this.share(), selfSettings: false, voters: this.d.voters?.() }));
    // With the requests, above the members: it's what someone adding a device came for.
    const at = sections.map((s) => s.id === "cluster" || s.id === "joinRequests").lastIndexOf(true) + 1;
    return [...sections.slice(0, at), { ...this.adoption.section(local), scopeLabel: "All devices" }, ...sections.slice(at)];
  }

  private memberSections(local: boolean): Json[] {
    const m = this.membership!;
    const name = m.cluster!.coordinatorName;
    const info = (key: string, label: string, value: string, tone?: string): Json => ({ key, type: "info", label, value, ...(tone ? { tone } : {}) });
    const fields = [info("cluster.coordinator", "Coordinated by", name)];
    if (this.d.member.online) fields.push(info("cluster.link", "Connection", "Connected"));
    else fields.push(info("cluster.link", "Connection", m.lastHeartbeat ? `Settings from ${new Date(m.lastHeartbeat).toLocaleString()} · can't reach ${name}` : "Not connected yet", "warning"));
    const here = this.d.config.current.hostName;
    if (this.d.takeover.offer()) {
      if (local) fields.push({ key: "cluster.takeOver", type: "action", label: `Take Over From ${name}…`, signed: { kind: "takeOver", name, host: here, byHost: true } });
      else fields.push(info("cluster.takeOver", "Taking over", `${here} can. Let it in Cantrip on your phone, or on ${here}`));
    }
    const steps = this.d.member.state.steps;
    Object.keys(steps).sort().flatMap((k) => steps[k]).forEach((step, i) => fields.push(info(`cluster.step.${i}`, "Needs you", step, "warning")));
    return [{ id: "cluster", title: m.cluster!.name, fields, scopeLabel: "All devices", footer: `See every device, approve joins and change shared settings on ${name}.` }];
  }

  // ---- what an approval also signs ----

  /** Reads the bundles again on the next request (a change shows within 20 seconds anyway). */
  forgetBundles(): void {
    this.bodies = null;
  }

  share(): ShareItem[] {
    const k = this.d.kernel();
    if (!k?.clusterId) return [];
    if (!this.bodies || Date.now() - this.bodies.at > 20_000) this.bodies = { at: Date.now(), all: this.d.bundles.bodies() };
    const rows = new Map(k.settingRows().map((r) => [r.key, r]));
    const items: ShareItem[] = [];
    const offer = (key: string, label: string, value: string) => {
      const row = rows.get(key);
      if (row?.value === value && k.verifySignedSettings([row]).length === 0) return;
      items.push({ key, label, value, revision: k.settingsRevision + 1 + items.length });
    };
    for (const key of [POLICY_KEY, MCP_KEY, SKILLS_KEY]) {
      const body = this.bodies.all[key] ?? (rows.has(key) ? "{}" : null);
      if (body !== null) offer(key, BUNDLE_LABELS[key], k.putBlob(body));
    }
    // Afterwards a different value here is put back, not offered (`settle`).
    for (const key of SCOPES.clusterSigned) offer(key, SIGNED_LABELS[key] ?? key, rows.get(key)?.value ?? this.current(key)!);
    return items;
  }

  private applyShare(items: ShareItem[], approval: Approval): void {
    const k = this.d.kernel()!;
    for (const item of items) {
      const signature = approval.also[item.key];
      if (!signature) break;
      try {
        k.setClusterSetting(item.key, item.value, k.settingsRevision, { signerId: approval.signerId, signature });
      } catch {
        break; // Anything that changed meanwhile stays offered.
      }
    }
    k.pruneBlobs(items.map((i) => i.value));
  }

  // ---- this PC's own probe ----

  private signins(): ProbeReport["signins"] {
    const out: ProbeReport["signins"] = {};
    const snapshot = this.d.monitor.snapshot() as { backends?: Array<{ id: string; signedIn?: boolean; state?: string }>; github?: { state?: string } };
    for (const b of snapshot.backends ?? []) {
      if (!BACKEND_NAMES.some(([id]) => id === b.id)) continue;
      if (b.state === "notInstalled" || b.signedIn === false) out[b.id] = "signed-out";
      // The Copilot check only proves the CLI runs, so its sign-in counts once GitHub's does.
      else out[b.id] = b.signedIn === true && (b.id !== "copilot" || snapshot.github?.state === "signedIn") ? "verified" : "unknown";
    }
    return out;
  }

  private async probe(): Promise<ProbeReport> {
    const report = await (this.d.probe ?? (() => probeLocal({ tier: "member", diskPath: this.d.diskPath, extraCapabilities: ["service-host"] })))();
    const signins = { ...report.signins, ...this.signins() };
    const caps = [...report.capabilities, ...Object.entries(signins).filter(([, s]) => s === "verified").map(([id]) => `backend:${id}`)];
    // Where the other devices find this one, should it coordinate one day.
    const address = this.d.adoption?.address?.() ?? this.d.listener().tailscaleURL;
    if (address) report.details.address = address;
    const { lanPort, lanAddresses } = this.d.listener();
    if (lanPort) report.details.direct = lanAddresses.map((a) => `${a}:${lanPort}`);
    if (this.d.version) report.details.build = `v${this.d.version}`;
    return { ...report, signins, capabilities: [...new Set([...caps, COPY_CAPABILITY, ...(this.d.canVote?.() ? ["voter"] : [])])].sort() };
  }

  async probeSelf(): Promise<void> {
    if (this.probing) return;
    this.probing = true;
    try {
      const report = await this.probe();
      const k = this.d.kernel();
      this.probedAt = this.now();
      if (k?.coordinatorId) k.recordProbe(k.coordinatorId, { capabilities: report.capabilities, signins: report.signins, details: report.details, protocol: CLUSTER_PROTOCOL_VERSION }, this.now());
    } finally {
      this.probing = false;
    }
  }

  // ---- requests ----

  private async confirm(reason: string): Promise<void> {
    const answer = await this.d.confirmOwner(reason);
    if (answer === "unavailable") throw new SettingsRefusal(403, "Set up Windows Hello (a face, fingerprint or PIN) in Windows Settings, or approve on a paired device. Nothing changed.");
    if (answer !== "verified") throw new SettingsRefusal(403, "Not confirmed, so nothing changed.");
  }

  /** The one way in, for a join and an adoption alike. */
  private admit(k: ClusterKernel, join: JoinApproval, items: ShareItem[], approval: Approval): Json {
    const device = k.admit(join, this.now());
    if (join.tier === "member") this.applyShare(items, approval);
    this.d.log?.(`cluster: ${approval.signerId} approved ${device.id} as ${device.tier}`);
    this.admitted(device.id);
    void this.probeSelf();
    return { message: `${device.name} joined.` };
  }

  /** Signs as this PC after Windows Hello, or takes the paired client's signatures. */
  private async signatures(approval: Approval, local: boolean, reason: string, main: (signer: string) => string, also: ShareItem[] = []): Promise<void> {
    if (!local) {
      if (!approval.signerId || !approval.signature) throw new SettingsRefusal(403, SIGNED_REASON);
      return;
    }
    await this.confirm(reason);
    const me = this.d.kernel()!.coordinatorId!;
    const key = this.d.deviceKey();
    approval.signerId = me;
    approval.signature = sign(main(me), key.secretKey);
    for (const item of also) approval.also[item.key] = sign(settingText(item.key, item.value, item.revision, me), key.secretKey);
  }

  /** `{"action": "cluster.…"}`: the result, or null when it isn't one of ours. */
  async perform(json: Json, local: boolean): Promise<Json | null> {
    const action = typeof json.action === "string" ? json.action : "";
    if (!action.startsWith("cluster.")) return null;
    try {
      const adoption = await this.adoption.perform(action, json, readApproval(json.approval), local);
      if (adoption) return adoption;
    } catch (e) {
      throw refusal(e);
    } finally {
      this.refresh();
    }
    if (action === "cluster.takeOver") {
      if (!local) throw new SettingsRefusal(403, `Do this on ${this.d.config.current.hostName}, or in Cantrip on your phone.`);
      try {
        return await this.d.takeover.atConsole((from) => this.confirm(`Take over from ${from}`));
      } catch (e) {
        throw refusal(e);
      }
    }
    const k = this.d.kernel();
    // The first approver asks while this PC is still alone in its cluster.
    if (!k || (!this.coordinates && action !== "cluster.enroll")) throw new SettingsRefusal(422, `There's no action ${action}.`);
    const [, verb, ...rest] = action.split(".");
    const target = rest.join(".");
    const approval = readApproval(json.approval);
    const now = this.now();
    const here = this.d.config.current.hostName;
    try {
      switch (verb) {
        case "approve": {
          const r = k.pendingRequests(now).find((x) => x.id === target);
          if (!r) throw new SettingsRefusal(410, "That join request expired. Start the join again on the device.");
          const items = r.tier === "member" ? this.share() : [];
          const unsigned = (signerId: string) => ({ requestId: r.id, publicKey: r.publicKey, tailnetNode: r.tailnetNode, tier: r.tier, roles: [...r.requestedRoles].sort(), nonce: r.nonce, expiresAt: r.expiresAt, code: approval.code, signerId });
          await this.signatures(approval, local, `Let ${r.name} join your cluster`, (me) => approvalText(unsigned(me)), items);
          return this.admit(k, { ...unsigned(approval.signerId), signature: approval.signature }, items, approval);
        }
        case "share": {
          const items = this.share();
          if (!items.length) return { message: "Every device already has the latest version." };
          const first = items[0];
          await this.signatures(approval, local, "Share changed settings with all your devices", (me) => settingText(first.key, first.value, first.revision, me), items);
          if (!approval.also[first.key]) throw new SettingsRefusal(403, SIGNED_REASON);
          const before = k.settingsRevision;
          this.applyShare(items, approval);
          if (k.settingsRevision === before) throw new SettingsRefusal(409, "These changed since the page loaded, or this device may not approve. Reload and try again.");
          return { message: "Shared with all devices." };
        }
        case "remove":
        case "removeLost": {
          const lost = verb === "removeLost";
          const d = k.device(target);
          if (!d || d.state === "removed") throw new SettingsRefusal(404, "That device is no longer in the cluster.");
          const epoch = k.epoch;
          await this.signatures(approval, local, `Remove ${d.name} from your cluster`, (me) => removalText(d.id, d.publicKey, epoch, me, lost));
          const { rotate } = k.remove(d.id, { signerId: approval.signerId, signature: approval.signature, lost }, now);
          return { message: `Removed ${d.name}. Its key no longer works.${rotate.length ? ` Change these where they were issued: ${rotate.map(secretLabel).join(", ")}.` : ""}` };
        }
        case "revoke": {
          const a = k.approver(target);
          if (!a) throw new SettingsRefusal(404, "That device can no longer approve.");
          const epoch = k.epoch;
          await this.signatures(approval, local, `Stop ${a.name} from approving`, (me) => approverRevokeText(a.id, a.publicKey, epoch, me));
          k.revokeApprover(a.id, approval, now);
          return { message: `${a.name} can no longer approve.` };
        }
        case "unpair": {
          const c = clientsOf(k).find((x) => x.id === target && !x.revokedAt);
          if (!c) throw new SettingsRefusal(404, "That device is no longer paired.");
          const epoch = k.epoch;
          await this.signatures(approval, local, `Remove ${c.name} from your paired devices`, (me) => approverRevokeText(c.id, c.publicKey, epoch, me));
          const others = revokeClient(k, c.id, approval, now);
          this.d.clients.changed();
          const also = others.map((x) => x.name).join(", ");
          return { message: `Removed ${c.name}. It can't connect any more, and the pairing code it used was replaced.${also ? ` These were paired with the same code: ${also}. Remove any you don't know.` : ""}` };
        }
        case "enroll": {
          const who = json.approver as { id?: unknown; name?: unknown; publicKey?: unknown } | undefined;
          if (typeof who?.id !== "string" || typeof who.publicKey !== "string") throw new SettingsRefusal(422, "Update Cantrip on this device to approve with it.");
          const r = k.requestApprover({ id: who.id, name: String(who.name ?? ""), publicKey: who.publicKey }, now);
          return { message: waitingMessage(here, r) };
        }
        case "trust": {
          if (!local) throw new SettingsRefusal(403, `Confirm this once on ${here}.`);
          const r = k.approverRequests(now).find((x) => x.id === target);
          if (!r) throw new SettingsRefusal(404, "That device is no longer waiting. Ask again on it.");
          await this.signatures(approval, true, `Let ${r.attested ? "" : "the unverified device "}${r.name} (key ${fingerprint(r.publicKey)}) approve for your cluster`, (me) => approverText({ ...r, signerId: me }));
          k.addApprover(r.id, approval, this.now());
          return { message: `${r.name} can approve now.` };
        }
        case "standby":
        case "standbyOff": {
          if (!local) throw new SettingsRefusal(403, `Do this once on ${here}.`);
          const d = verb === "standby" ? k.requireLiveDevice(target) : null;
          if (d && !d.capabilities.includes(COPY_CAPABILITY)) throw new SettingsRefusal(409, `Update Cantrip on ${d.name} first: its version can't keep a copy.`);
          await this.confirm(d ? `Let ${d.name} keep a copy of your cluster and take over one day` : "Stop keeping a copy of your cluster on another device");
          if (d) chooseStandby(k, d.id, k.coordinatorId!, (text) => sign(text, this.d.deviceKey().secretKey));
          else setStandby(k, null);
          return { message: d ? `${d.name} keeps a copy from now on.` : "No device keeps a copy any more." };
        }
        case "refuse":
          k.refuseRequest(target);
          return { message: "Refused." };
        case "cordon":
          return { message: `${k.cordon(target).name} takes no new work.` };
        case "uncordon":
          return { message: `${k.uncordon(target).name} takes new work again.` };
        case "drain": {
          const d = k.drain(target, now + 600_000, now);
          return { message: d.state === "drained" ? `${d.name} is drained.` : `${d.name} is finishing its work.` };
        }
        case "breakLease":
          k.breakLease(target);
          return { message: "The lease is free." };
        case "liftHold":
          k.liftHold(target);
          return { message: "Hold lifted." };
        case "check":
          if (target === k.coordinatorId) {
            await this.probeSelf();
            return { message: "Checked." };
          }
          k.requestProbe(target);
          return { message: "Asked. The answer shows here in a few seconds." };
        case "verify": {
          const dot = target.lastIndexOf(".");
          const backend = BACKEND_NAMES.find(([id]) => id === target.slice(dot + 1));
          if (dot < 0 || !backend) break;
          if (target.slice(0, dot) === k.coordinatorId) {
            await this.d.monitor.checkOne(backend[0] as Parameters<HostBackendMonitor["checkOne"]>[0]);
            await this.probeSelf();
            return { message: `Checked ${backend[1]}.` };
          }
          await this.command(target.slice(0, dot), { verify: backend[0] });
          return { message: `Checking ${backend[1]}. The answer shows here in a few seconds.` };
        }
        case "settings":
          return { device: target, message: "Update Cantrip on this device to change another device's settings here." };
      }
    } catch (e) {
      throw refusal(e);
    } finally {
      this.refresh();
    }
    throw new SettingsRefusal(422, `There's no action ${action}.`);
  }

  /** After an approval, from the app or the CLI: the worker list as it is, then the settings. */
  admitted(id: string): void {
    const k = this.d.kernel()!;
    k.resealFor(id, { id: k.coordinatorId!, key: this.d.deviceKey() });
    if (!k.attachedWorkers().length && existsSync(this.d.workersFile)) k.saveAttachedWorkers(migrateWorkers(readFileSync(this.d.workersFile, "utf8")).entries, "workers.json");
    this.settle();
  }

  /** For `{"changes"}`: refuses cluster values on a member and gets the approval a signed one needs. Run the
   *  returned step after every other check passed and before saving. */
  async prepare(changes: Json, approvals: unknown, local: boolean): Promise<(() => void) | null> {
    const shared = Object.keys(changes).filter((key) => isClusterScope(scopeOf(key)));
    if (!shared.length) return null;
    const own = this.membership?.cluster;
    if (own) {
      const reason = `Change this on ${own.coordinatorName}. It applies to all devices.`;
      throw new SettingsRefusal(422, reason, Object.fromEntries(shared.map((key) => [key, reason])));
    }
    const k = this.sharing();
    if (!k) return null;
    const signed = shared.filter((key) => scopeOf(key) === "clusterSigned" && valueText(changes[key]) !== this.current(key));
    if (!signed.length) return null;
    if (signed.length > 1) throw new SettingsRefusal(422, "Change one of these at a time: each needs its own approval.");
    const key = signed[0];
    const value = valueText(changes[key]);
    const revision = k.settingsRevision;
    const approval = readApproval((approvals as Json | undefined)?.[key]);
    await this.signatures(approval, local, `Change “${SIGNED_LABELS[key] ?? key}” on all your devices`, (me) => settingText(key, value, revision + 1, me));
    return () => {
      try {
        k.setClusterSetting(key, value, revision, { signerId: approval.signerId, signature: approval.signature });
      } catch (e) {
        throw refusal(e);
      }
    };
  }

  /** Why `cantrip config set` can't change this here, or null. */
  configRefusal(key: string): string | null {
    if (!isClusterScope(scopeOf(key))) return null;
    const own = this.membership?.cluster;
    if (own) return `Change this on ${own.coordinatorName}. It applies to all devices.`;
    return scopeOf(key) === "clusterSigned" && this.sharing() ? `'${key}' applies to all devices and needs your approval. Change it in Settings.` : null;
  }

  // ---- ?device= ----

  isThisDevice(id: string): boolean {
    const m = this.membership;
    return m ? m.deviceId === id : this.d.kernel()?.coordinatorId === id;
  }

  deviceManifest(id: string): Json {
    const k = this.d.kernel();
    if (!k || !this.coordinates) throw new SettingsRefusal(404, "There's no other device here.");
    const d = k.device(id);
    if (!d || d.state === "removed") throw new SettingsRefusal(404, "That device is no longer in the cluster.");
    const saved = k.deviceSettings(id);
    if (!saved) throw new SettingsRefusal(404, `${d.name} hasn't sent its settings yet.`);
    return { ...(JSON.parse(saved.manifest) as Json), device: id, mac: d.name, local: false, revision: saved.revision };
  }

  async handleDevice(id: string, json: Json): Promise<Json> {
    const before = this.deviceManifest(id);
    let body: Json;
    if (json.changes && typeof json.changes === "object") {
      if (!sameValues(json.revision, before.revision)) throw new SettingsRefusal(409, RELOADED);
      body = { changes: json.changes, revision: json.revision };
    } else if (typeof json.action === "string") body = { action: json.action };
    else throw new SettingsRefusal(400, "Send changes with the revision you loaded, or an action.");
    const reply = await this.command(id, body);
    const result = reply.result as Json | undefined;
    return { ...this.deviceManifest(id), ...(result && Object.keys(result).length ? { result } : {}) };
  }

  private async command(device: string, body: Json): Promise<Json> {
    const k = this.d.kernel()!;
    const name = k.device(device)?.name ?? device;
    let id: string;
    try {
      id = k.queueCommand(device, JSON.stringify(body), this.now());
    } catch (e) {
      throw refusal(e);
    }
    const reply = await this.d.service.result(id, this.d.commandMs ?? 10_000);
    if (!reply) {
      k.cancelCommand(id);
      throw new SettingsRefusal(504, this.d.service.wasDelivered(id) ? `${name} got the change but hasn't confirmed it. Reload to see its settings.` : `${name} didn't answer, so nothing changed.`);
    }
    if (typeof reply.error === "string") throw new SettingsRefusal(Number(reply.status ?? 422), reply.error, (reply.fields as Record<string, string>) ?? {});
    return reply;
  }

  // ---- on the member ----

  /** This PC's Device and Pinned settings for the coordinator: pinned ones as on or off, its connection, paths and keys read-only. */
  ownSettings(): { revision: string; manifest: Json } {
    const elsewhere = `Change this on ${this.d.config.current.hostName}.`;
    const plain = this.d.config.plainManifest(this.d.listener());
    const pages = (plain.pages as Json[]).flatMap((page) => {
      const sections = (page.sections as Json[]).flatMap((section) => {
        const fields = (section.fields as Json[]).flatMap((f): Json[] => {
          const scope = scopeOf(String(f.key));
          if (!scope || isClusterScope(scope)) return [];
          if (scope === "pinned") return [{ key: f.key, type: "info", label: f.label, scope, value: f.value ? "On" : "Off", ...(f.help ? { help: f.help } : {}) }];
          const { guarded: _guarded, ...rest } = f;
          return [{ ...rest, scope, ...(f.type !== "info" && !changeable(f) ? { readOnly: true, readOnlyReason: elsewhere } : {}) }];
        });
        return fields.length ? [{ ...section, fields }] : [];
      });
      return sections.length ? [{ ...page, sections }] : [];
    });
    const manifest = { version: plain.version, pages };
    // What can be changed from another device first, then everything shown: a status line or a detected address that moves by itself is sent again but doesn't refuse an edit.
    const values = pages.flatMap((p) => (p.sections as Json[]).flatMap((s) => (s.fields as Json[]).filter((f) => f.type !== "info" && !f.readOnly).map((f) => [f.key, f.value ?? null])));
    return { revision: `${hashHex(sortedJSON(values)).slice(0, 12)}-${hashHex(sortedJSON(manifest)).slice(0, 11)}`, manifest };
  }

  async runCommand(command: Json): Promise<Json> {
    try {
      if (typeof command.verify === "string") {
        if (!BACKEND_NAMES.some(([id]) => id === command.verify)) throw new SettingsRefusal(422, "Unknown sign-in.");
        void this.d.monitor.checkOne(command.verify as Parameters<HostBackendMonitor["checkOne"]>[0]).then(() => this.d.member.probeSoon());
        return { result: { message: "Checking." } };
      }
      const own = this.ownSettings();
      const fields = new Map((own.manifest.pages as Json[]).flatMap((p) => (p.sections as Json[]).flatMap((s) => (s.fields as Json[]).map((f): [string, Json] => [String(f.key), f]))));
      const changes = command.changes as Json | undefined;
      const keys = changes ? Object.keys(changes) : [String(command.action ?? "")];
      const blocked = keys.find((key) => !fields.has(key) || !changeable(fields.get(key)!));
      if (blocked !== undefined) throw new SettingsRefusal(422, `Change ${String(fields.get(blocked)?.label ?? "this")} on ${this.d.config.current.hostName}.`);
      if (!changes) throw new SettingsRefusal(422, "There's no such action.");
      if (!sameValues(command.revision, own.revision)) throw new SettingsRefusal(409, RELOADED);
      await this.d.applyChanges(changes);
      return { result: {} };
    } catch (e) {
      const r = refusal(e);
      return { error: r.message, status: r.status, fields: r.fields };
    }
  }
}

/** Whether two revisions of a device's settings have the same changeable values (the part before "-"). */
export function sameValues(a: unknown, b: unknown): boolean {
  return typeof a === "string" && typeof b === "string" && a.split("-")[0] === b.split("-")[0];
}

function changeable(f: Json): boolean {
  const key = String(f.key);
  return scopeOf(key) === "device" && !LOCAL_ONLY.has(key) && !["info", "path", "secret", "action"].includes(String(f.type)) && f.readOnly !== true;
}

export function refusal(e: unknown): SettingsRefusal {
  if (e instanceof SettingsRefusal) return e;
  if (e instanceof ClusterError) return new SettingsRefusal(e.status, e.message);
  return new SettingsRefusal(500, "The cluster request failed.");
}

export const waitingMessage = (host: string, r: { name: string; publicKey: string }): string =>
  `Now open Settings › Devices in Cantrip on ${host} and let ${r.name} approve. Check that both show ${fingerprint(r.publicKey)}.`;
