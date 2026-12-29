// The Windows host as a full member of another device's cluster (design 10.2-10.5 and 19.5): signed
// heartbeats, cluster settings it verifies itself, its own settings for `?device=`, and the changes a
// paired client addressed to it. Nothing here runs, and no file exists, until a join is approved.
import { join } from "node:path";
import { existsSync, mkdirSync, readFileSync, statSync } from "node:fs";
import type { ClientHost, ClusterClient, ClusterClients } from "./clients";
import { adoptionError, type AdoptionInvitation } from "./adoption";
import { adoptablePath } from "./adoptionPage";
import { hashHex } from "./crypto";
import { ClusterError } from "./errors";
import type { DeviceKeyStore } from "./keyStore";
import type { Approver, SettingRow } from "./kernel";
import { isSignedSetting } from "./kernel";
import { memberAddress } from "./leader";
import { MemberAgent, writePrivate, type Fetch, type Membership } from "./member";
import type { Away } from "./reporting";
import type { ProbeReport } from "./probe";
import { type CopyMember, StandbyCopy } from "./standbyFeed";
import { ClusterTrust } from "./trust";
import type { ClusterVoting } from "./voting";
import { BUNDLE_LABELS, MCP_KEY, type Managed } from "./bundles";
export { memberAddress };

export const SEED_PREFIX = "seed.";
const HEARTBEAT_MS = 2000;
const PROBE_EVERY = 60;

/** What this PC took from the cluster, next to its membership. */
export interface AppliedState {
  settingsRevision: number;
  /** Newest revision applied of each signed setting. */
  applied: Record<string, number>;
  /** Cluster values as applied here, so a change made around Settings is put back. */
  values: Record<string, string>;
  seeded: boolean;
  managed: Managed;
  bundles: Record<string, string>;
  /** What still needs a person on this PC, by bundle or refused setting. */
  steps: Record<string, string[]>;
}

export interface HostMemberLocal {
  /** Applies one verified value; returns it as this PC stored it, or why it can't. Null: not a setting here. */
  apply(key: string, text: string): { stored: string } | { step: string } | null;
  settings(): { revision: string; manifest: Record<string, unknown> };
  run(command: Record<string, unknown>): Promise<Record<string, unknown>>;
  probe(): Promise<ProbeReport>;
  applyBundle(key: string, body: string, managed: Managed): string[];
}

const emptyState = (): AppliedState => ({ settingsRevision: 0, applied: {}, values: {}, seeded: false, managed: { servers: [], skills: [] }, bundles: {}, steps: {} });

export class HostMember extends MemberAgent implements CopyMember {
  /** The copy of the cluster's records, on the standby. */
  readonly copy = new StandbyCopy(this);
  local: HostMemberLocal | null = null;
  onChange: (() => void) | null = null;
  /** This device's vote, in the app. `cantrip cluster` has none: the app does what it wrote down. */
  voting: Pick<ClusterVoting, "report" | "told" | "erase"> | null = null;
  clients: Pick<ClusterClients, "report" | "changed"> | null = null;
  online = false;
  /** When the coordinator last answered, on a clock that nobody sets. */
  private heardAt: number | null = null;
  private timer: ReturnType<typeof setInterval> | null = null;
  private beating = false;
  private beats = 0;
  private wantsProbe = true;
  private sentSettings = "";
  private results: Array<Record<string, unknown>> = [];
  private finished: string[] = [];
  private cachedState: AppliedState | null = null;

  constructor(dir: string, keys: DeviceKeyStore, http?: Fetch, clock?: () => number) {
    super(dir, "member", http, clock, dir, keys);
  }

  private get statePath(): string {
    return join(this.stateDir, "applied.json");
  }

  get state(): AppliedState {
    if (!this.cachedState) {
      try {
        this.cachedState = { ...emptyState(), ...(JSON.parse(readFileSync(this.statePath, "utf8")) as Partial<AppliedState>) };
      } catch {
        this.cachedState = emptyState();
      }
    }
    return this.cachedState;
  }

  /** Reads what another process (`cantrip cluster join`) wrote. */
  reload(): void {
    this.cachedState = null;
    this.forgetKey();
  }

  override async requestJoin(address: string, opts: Parameters<MemberAgent["requestJoin"]>[1] = {}): ReturnType<MemberAgent["requestJoin"]> {
    if (this.membership()) throw new ClusterError("exists", "This PC is already in a cluster. Run `cantrip cluster leave` first.", 409);
    return super.requestJoin(memberAddress(address), opts);
  }

  private get pendingPath(): string {
    return join(this.stateDir, "pending-join.json");
  }

  /** A request lives five minutes. One that Cantrip quit in the middle of leaves its file, which stops counting. */
  get hasPendingJoin(): boolean {
    const written = statSync(this.pendingPath, { throwIfNoEntry: false })?.mtimeMs;
    return written !== undefined && Date.now() - written < 600_000;
  }

  forgetPendingJoin(): void {
    this.removeFile(this.pendingPath);
  }

  /** Adoption: checks that the main device's encrypted address answers here, then remembers where to finish
   *  and whose key proved the code. */
  async expectAdmission(invitation: AdoptionInvitation, deviceId: string): Promise<void> {
    if (this.membership()) throw adoptionError("closed");
    const address = memberAddress(invitation.address);
    const reply = await this.http(`${address}/cluster/v1/discovery`, { method: "GET", headers: {} }).then(async (r) => ({ status: r.status, json: (await r.json()) as { protocol?: unknown } }), () => null).catch(() => null);
    if (reply?.status !== 200 || reply.json?.protocol === undefined) throw adoptionError("unreachable");
    mkdirSync(this.stateDir, { recursive: true, mode: 0o700 });
    writePrivate(this.pendingPath, JSON.stringify({ address, requestId: invitation.requestId, deviceId, coordinatorKey: invitation.mainKey }));
  }

  override eraseClusterMaterial(): void {
    this.stop();
    // Only its owner, at this PC, can offer it again (design section 10.2).
    mkdirSync(this.stateDir, { recursive: true, mode: 0o700 });
    writePrivate(adoptablePath(this.stateDir), JSON.stringify({ allowed: false }));
    super.eraseClusterMaterial();
    this.copy.drop();
    this.voting?.erase();
    this.removeFile(this.statePath);
    this.cachedState = null;
    this.online = false;
    this.onChange?.();
  }

  start(): void {
    if (this.timer || !this.membership()) return;
    void this.beat();
    this.timer = setInterval(() => void this.beat(), HEARTBEAT_MS);
    this.timer.unref();
  }

  stop(): void {
    if (this.timer) clearInterval(this.timer);
    this.timer = null;
    this.copy.stop();
  }

  /** Nothing the last coordinator signed counts any more: the next one signed everything again. */
  protected override followed(): void {
    this.copy.stop();
    Object.assign(this.state, { applied: {}, settingsRevision: 0 });
    writePrivate(this.statePath, JSON.stringify(this.state));
    this.sentSettings = "";
    this.wantsProbe = true;
    this.onChange?.();
  }

  /** This device coordinates now: it is no member any more, and its key stays. */
  forgetMembership(): void {
    this.stop();
    this.removeFile(this.membershipPath);
    this.removeFile(this.statePath);
    this.cachedState = null;
    this.online = false;
  }

  /** Milliseconds since the coordinator answered; null when it hasn't since this start. */
  silence(): number | null {
    return this.heardAt === null ? null : performance.now() - this.heardAt;
  }

  /** Tells the coordinator that this PC restarts or sleeps, so nobody is told that it is gone. An older one doesn't know
   *  the question, which changes nothing. Never takes longer than two seconds. */
  async leaves(kind: Away): Promise<boolean> {
    const m = this.membership();
    if (!m?.cluster) return false;
    const late = new Promise<null>((r) => setTimeout(() => r(null), 2_000).unref());
    const reply = await Promise.race([this.signed(m, "POST", "/cluster/v1/away", JSON.stringify({ kind })).catch(() => null), late]);
    return reply?.status === 200;
  }

  probeSoon(): void {
    this.wantsProbe = true;
  }

  async beat(): Promise<"ok" | "removed" | "unreachable" | "not-member" | "busy"> {
    if (this.beating) return "busy";
    this.beating = true;
    try {
      let outcome = await this.orNext(await this.exchange(), () => this.exchange());
      // A finished command answers right away, not a beat later.
      if (outcome === "ok" && this.results.length) outcome = await this.exchange();
      return outcome;
    } finally {
      this.beating = false;
    }
  }

  private async exchange(): Promise<"ok" | "removed" | "unreachable" | "not-member"> {
    const m = this.membership();
    const local = this.local;
    if (!m?.cluster || !local) return "not-member";
    const stays = this.staying(m);
    const state = this.state;
    const before = JSON.stringify([m, state]);
    this.beats += 1;
    const probing = this.wantsProbe || this.beats % PROBE_EVERY === 0;
    this.wantsProbe = false;
    const sending = [...this.results];
    const own = local.settings();
    const body: Record<string, unknown> = { settingsRevision: state.settingsRevision };
    if (sending.length) body.results = sending;
    const vote = this.voting?.report(m.deviceId);
    if (vote) body.store = vote;
    const clients = this.clients?.report(probing);
    if (clients) body.clients = clients;
    if (own.revision !== this.sentSettings) body.settings = own;
    if (probing) {
      this.retryServers(state, local);
      const probe = await local.probe();
      probe.details.pendingManualSteps = Object.keys(state.steps).sort().flatMap((k) => state.steps[k]);
      this.lastProbe = probe;
      body.probe = probe;
    }
    if (!stays()) return this.left(); // Signing would make a new key.
    const reply = await this.signed(m, "POST", "/cluster/v1/heartbeat", JSON.stringify(body));
    if (!stays()) return this.left();
    if (reply?.status === 401 && reply.json.code === "revoked") {
      this.eraseClusterMaterial();
      return "removed";
    }
    if (reply?.status !== 200) {
      if (probing) this.wantsProbe = true;
      if (this.online) {
        this.online = false;
        this.onChange?.();
      }
      return "unreachable";
    }
    const json = reply.json;
    this.sentSettings = own.revision;
    this.heardAt = performance.now();
    this.results = this.results.slice(sending.length);
    const next: Membership = {
      ...m,
      epoch: Number(json.epoch ?? m.epoch),
      revoked: (json.revoked as string[]) ?? m.revoked,
      members: (json.members as Membership["members"]) ?? m.members,
      roles: (json.roles as Membership["roles"]) ?? m.roles,
      state: String(json.state ?? m.state),
      secrets: (json.secrets as Membership["secrets"]) ?? [],
      cluster: { ...m.cluster, name: String(json.clusterName ?? m.cluster.name), coordinatorName: String(json.coordinatorName ?? m.cluster.coordinatorName) },
      ...this.succession(m, json),
      ...(Array.isArray(json.clients) ? { clients: json.clients as ClusterClient[] } : {}),
      ...(Array.isArray(json.hosts) ? { hosts: json.hosts as ClientHost[] } : {}),
    };
    if (json.probe === true) this.wantsProbe = true;
    await this.applySettings(json, next, state, local, stays);
    if (!stays()) return this.left();
    const changed = JSON.stringify([next, state]) !== before;
    // Written when something changed, and once a minute for "Settings from …" while offline.
    if (changed || this.clock() - m.lastHeartbeat > 60_000) {
      next.lastHeartbeat = this.clock();
      this.save(next);
    }
    if (changed) writePrivate(this.statePath, JSON.stringify(state));
    if (changed) this.clients?.changed();
    const visible = changed || !this.online;
    this.online = true;
    for (const command of (json.commands as Array<Record<string, unknown>>) ?? []) {
      const id = String(command.id ?? "");
      if (!id || this.finished.includes(id)) continue;
      this.finished = [...this.finished.slice(-50), id];
      this.results.push({ ...(await local.run(command)), id });
      if (!stays()) return this.left();
    }
    if (typeof json.standby === "boolean" && this.timer) this.copy.set(json.standby);
    if (json.store && this.timer) this.voting?.told(json.store, next);
    if (next.state === "draining") await this.signed(next, "POST", "/cluster/v1/drained", "{}");
    if (visible) this.onChange?.();
    return "ok";
  }

  /** This PC left during the heartbeat: nothing it brought counts. */
  private left(): "not-member" {
    this.online = false;
    return "not-member";
  }

  request(m: Membership, method: string, path: string, body: string, init: Pick<Parameters<Fetch>[1], "timeoutMs" | "signal">): ReturnType<HostMember["signed"]> {
    return this.signed(m, method, path, body, init);
  }

  private async signed(m: Membership, method: string, path: string, body = "", init: Pick<Parameters<Fetch>[1], "timeoutMs" | "signal"> = {}): Promise<{ status: number; json: Record<string, unknown> } | null> {
    try {
      const res = await this.http(`${m.address.replace(/\/+$/, "")}${path}`, { method, headers: await this.signedHeaders(m.deviceId, method, path, body), ...(body ? { body } : {}), ...init });
      return { status: res.status, json: ((await res.json()) ?? {}) as Record<string, unknown> };
    } catch {
      return null;
    }
  }

  private async applySettings(json: Record<string, unknown>, m: Membership, state: AppliedState, local: HostMemberLocal, stays: () => boolean): Promise<void> {
    if (typeof json.settingsRevision !== "number") return;
    const trust = new ClusterTrust(m.cluster!.coordinatorId, m.cluster!.coordinatorKey, (json.approvers as Approver[]) ?? [], m.revoked);
    const rows = ((json.settings as SettingRow[]) ?? []).filter((r) => typeof r?.key === "string" && typeof r.value === "string" && Number.isInteger(r.revision)).sort((a, b) => a.revision - b.revision);
    for (const row of rows) {
      if (!stays()) return;
      const refusal = trust.refusal(row, state.applied[row.key] ?? 0);
      if (refusal) {
        state.steps[row.key] = [`The change to ${BUNDLE_LABELS[row.key] ?? row.key} was refused: ${refusal}`];
        continue;
      }
      if (BUNDLE_LABELS[row.key]) {
        if (!(await this.applyBundle(row.key, row.value, m, state, local, stays))) return; // Asked for again next time.
      } else if (row.key.startsWith(SEED_PREFIX)) {
        if (!state.seeded) local.apply(row.key.slice(SEED_PREFIX.length), row.value);
      } else {
        const result = local.apply(row.key, row.value);
        delete state.steps[row.key];
        if (result && "stored" in result) state.values[row.key] = result.stored;
        else if (result) state.steps[row.key] = [result.step];
      }
      if (isSignedSetting(row.key)) state.applied[row.key] = row.revision;
    }
    state.seeded = true;
    state.settingsRevision = json.settingsRevision;
  }

  /** False when the bundle couldn't be fetched now. */
  private async applyBundle(key: string, hash: string, m: Membership, state: AppliedState, local: HostMemberLocal, stays: () => boolean): Promise<boolean> {
    if (!/^[0-9a-f]{64}$/.test(hash)) {
      state.steps[key] = [`The shared ${BUNDLE_LABELS[key]} couldn't be read`];
      return true;
    }
    const reply = await this.signed(m, "GET", `/cluster/v1/blob/${hash}`);
    if (reply?.status !== 200 || typeof reply.json.body !== "string" || !stays()) return false;
    const body = reply.json.body;
    if (hashHex(body) !== hash) {
      state.steps[key] = [`The shared ${BUNDLE_LABELS[key]} didn't match its signature`];
      return true;
    }
    try {
      state.steps[key] = local.applyBundle(key, body, state.managed);
      state.bundles[key] = hash;
      if (key === MCP_KEY) writePrivate(this.serversPath, body);
    } catch (e) {
      state.steps[key] = [e instanceof Error ? e.message : String(e)];
    }
    if (!state.steps[key].length) delete state.steps[key];
    return true;
  }

  private get serversPath(): string {
    return join(this.stateDir, "bundle-mcp.servers.json");
  }

  /** A tool installed since then makes its server usable: checked with each probe. */
  private retryServers(state: AppliedState, local: HostMemberLocal): void {
    if (!state.steps[MCP_KEY]?.length || !state.bundles[MCP_KEY]) return;
    try {
      const body = readFileSync(this.serversPath, "utf8");
      if (hashHex(body) !== state.bundles[MCP_KEY]) return;
      const steps = local.applyBundle(MCP_KEY, body, state.managed);
      if (steps.length) state.steps[MCP_KEY] = steps;
      else delete state.steps[MCP_KEY];
    } catch {
      /* fetched again when it changes */
    }
  }
}
