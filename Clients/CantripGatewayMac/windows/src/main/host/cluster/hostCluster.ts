// The Windows host's cluster side, loaded with a dynamic import only when a kernel or membership file
// exists or a /cluster/v1/ request arrives: a single device never loads libsodium or node:sqlite (design 19.1).
import { randomUUID } from "node:crypto";
import { existsSync } from "node:fs";
import { join } from "node:path";
import type { HostBackendMonitor } from "../cliDiscovery";
import type { HostConfigStore, HostListenerStatus } from "../hostConfig";
import type { HostMCPStore, HostSkillsStore } from "../hostExtras";
import type { AgentPolicyStore } from "../policyAndHooks";
import { HostBundles } from "./bundles";
import { ClusterClients } from "./clients";
import { clusterPaths, hostKeyStore } from "./clusterCli";
import { cryptoReady, sign } from "./crypto";
import { HostMember } from "./hostMember";
import { ClusterError, ClusterKernel } from "./kernel";
import { type DeviceKeyStore, loadOrCreate } from "./keyStore";
import { defaultFetch, sanitizeId } from "./member";
import { type ConfirmOwner, windowsHello } from "./ownerPresence";
import { OutageWatch } from "./outageWatch";
import type { ProbeReport } from "./probe";
import { ClusterPush } from "./push";
import { ClusterService } from "./service";
import { ClusterSettings, type ClusterSettingsDeps } from "./settings";
import { StandbyFeed } from "./standbyFeed";
import { databaseFiles, outdatedRole, removeFiles, stepDown, SuccessionWatch } from "./succession";
import { clusterStatus, memberStatus, singleDeviceStatus } from "./status";
import type { VoterStoreOptions } from "./voterStore";
import { ClusterTakeover } from "./takeover";
import { ClusterVoting } from "./voting";

export { SettingsRefusal } from "./settings";

export interface HostClusterOptions {
  dataDir: string;
  hostName(): string;
  config: HostConfigStore;
  policy: AgentPolicyStore;
  mcp: HostMCPStore;
  skills: HostSkillsStore;
  monitor: HostBackendMonitor;
  listener(): HostListenerStatus;
  applyChanges(changes: Record<string, unknown>): Promise<void>;
  workersFile: string;
  version?: string;
  /** Tests: a file key and a person who isn't there. */
  keyStore?: DeviceKeyStore;
  confirmOwner?: ConfirmOwner;
  adoption?: ClusterSettingsDeps["adoption"];
  probe?: () => Promise<ProbeReport>;
  /** This device's pairing token: a removed client that knew it makes it change. */
  pairing: { tokens(): string[]; replace(): void };
  /** A removed client's open connections. */
  clientGone(id: string): void;
  /** Tests: several hosts in one process each have a store at an address of their own. */
  voter?: VoterStoreOptions;
  /** Tests: where alerts go instead of to Apple. */
  push?: { origin: string; retryMs?: number };
  /** A notification on this PC. */
  notify?: (title: string, body: string) => void;
  log?: (line: string) => void;
}

export interface HostCluster {
  readonly service: ClusterService;
  readonly settings: ClusterSettings;
  readonly member: HostMember;
  readonly feed: StandbyFeed;
  readonly voting: ClusterVoting;
  readonly clients: ClusterClients;
  readonly push: ClusterPush;
  readonly takeover: ClusterTakeover;
  readonly outages: OutageWatch;
  kernel(): ClusterKernel | null;
  status(now: number): unknown;
  /** `cantrip cluster` changed the files from its own process. */
  reload(): void;
  close(): void;
}

export async function createHostCluster(options: HostClusterOptions): Promise<HostCluster> {
  await cryptoReady();
  const paths = clusterPaths(options.dataDir, options.workersFile);
  const keys = options.keyStore ?? hostKeyStore(paths);
  let kernel: ClusterKernel | null = null;
  let closed = false;
  const open = (): ClusterKernel | null => {
    if (kernel) return kernel;
    if (closed) return null;
    if (!ClusterKernel.exists(paths.kernel)) return null;
    kernel = ClusterKernel.open(paths.kernel);
    if (kernel.isReplicated) voting.attach(kernel);
    return kernel;
  };
  const found = (): ClusterKernel => {
    const existing = open();
    if (existing?.clusterId) return existing;
    const key = loadOrCreate(keys);
    const k = existing ?? ClusterKernel.open(paths.kernel);
    const name = options.hostName();
    k.found({ clusterName: name, device: { id: sanitizeId(name), name, publicKey: key.publicKey, tier: "member", capabilities: ["windows"], probe: {}, signins: {} } }, Date.now());
    kernel = k;
    return k;
  };
  const member = new HostMember(paths.dir, keys);
  member.log = member.copy.log = options.log;
  /** Ends this device's own kernel. */
  const retire = (): void => {
    kernel?.close();
    kernel = null;
    removeFiles(...databaseFiles(paths.kernel));
  };
  /** A change of role that was cut off: the newer of the two counts. */
  const settleRole = (): void => {
    const m = member.membership(), k = m && open();
    const old = k ? outdatedRole(k, m) : null;
    if (old === "kernel") retire();
    else if (old === "membership") member.forgetMembership();
  };
  let settings: ClusterSettings | null = null;
  const voting: ClusterVoting = new ClusterVoting({
    dir: paths.dir,
    kernel: open,
    membership: () => member.membership(),
    key: () => loadOrCreate(keys),
    finish: (next) => {
      feed.close();
      retire();
      member.copy.finish(next, paths.kernel);
      settleRole();
      member.copy.drop();
    },
    changed: () => {
      member.reload();
      refreshed();
      watchStandby();
    },
    onChange: () => refreshed(),
    log: options.log,
    store: options.voter,
  });
  member.voting = voting;
  const clients = new ClusterClients({
    kernel: open,
    membership: () => member.membership(),
    key: () => loadOrCreate(keys),
    leads: () => voting.leads,
    silence: () => member.silence(),
    takeover: () => takeover.forClient(),
    forward: async (body) => {
      const m = member.membership();
      return m ? member.request(m, "POST", "/cluster/v1/client", body, {}) : null;
    },
    hear: async () => {
      if ((await member.beat()) !== "ok") await new Promise((r) => setTimeout(r, 50));
    },
    tokens: options.pairing.tokens,
    replaceToken: options.pairing.replace,
    gone: options.clientGone,
    onChange: () => settings?.refresh(),
    log: options.log,
  });
  member.clients = clients;
  const takeover = new ClusterTakeover({
    member,
    votes: () => existsSync(join(paths.dir, "voter", "plan.json")),
    hostName: options.hostName,
    now: () => Date.now(),
    sign: (text) => sign(text, loadOrCreate(keys).secretKey),
    promote: async (p) => {
      await member.copy.promote(p, paths.kernel, Date.now());
      reload();
    },
    log: options.log,
  });
  const leads = (): boolean => {
    const k = member.membership() ? null : open();
    return k !== null && (!k.isReplicated || voting.leads);
  };
  const push = new ClusterPush({
    kernel: open,
    leads,
    key: () => loadOrCreate(keys),
    ...options.push,
    log: options.log,
  });
  const outages = new OutageWatch({
    kernel: open,
    leads,
    tell: (title, body) => {
      push.tell({ kind: "clusterDevice", id: randomUUID().toUpperCase(), sessionID: "00000000-0000-0000-0000-000000000000", title, summary: body });
      options.notify?.(title, body);
    },
    log: options.log,
  });
  /** What a change of the cluster means for the rest of this host. */
  const refreshed = (): void => {
    settings?.refresh();
    push.share();
    outages.refresh(!member.membership() && (open()?.devices().length ?? 0) > 1);
  };
  settleRole();
  const service = new ClusterService({ kernel: open, found: () => {
      const m = member.membership();
      // One device is in one cluster: joins go to its coordinator.
      if (m) throw new ClusterError("member", `This device is in a cluster coordinated by ${m.cluster?.coordinatorName ?? "another device"}. Join there.`, 409);
      return found();
    }, sign: (text) => sign(text, loadOrCreate(keys).secretKey), heard: (id, said, k) => voting.heard(id, said, k), clients, onChange: refreshed });
  const feed = new StandbyFeed({ kernel: open, service, key: () => loadOrCreate(keys), log: options.log });
  const watch = new SuccessionWatch({
    http: defaultFetch,
    kernel: open,
    isHeard: () => feed.isHeard,
    leads: () => voting.leads,
    log: options.log,
    stepDown: (claim, address) => {
      const voters = open()!.isReplicated;
      const m = stepDown(open()!, paths.dir, loadOrCreate(keys), claim, address, Date.now());
      feed.close();
      retire();
      member.reload();
      options.log?.(`cluster-leader: ${claim.holder} coordinates since epoch ${claim.epoch}; ${m.deviceId} stepped down${voters ? "" : " and kept its own changes as a snapshot"}`);
      settings?.refresh();
      voting.refresh();
    },
  });
  const watchStandby = (): void => {
    if (!member.membership() && open()) watch.start();
    else watch.stop();
  };
  settings = new ClusterSettings({
    config: options.config,
    bundles: new HostBundles(options.policy, options.mcp, options.skills),
    monitor: options.monitor,
    service,
    member,
    kernel: open,
    found,
    clusterDir: paths.dir,
    hostName: options.hostName,
    adoption: options.adoption,
    deviceKey: () => loadOrCreate(keys),
    confirmOwner: options.confirmOwner ?? windowsHello,
    listener: options.listener,
    applyChanges: options.applyChanges,
    workersFile: options.workersFile,
    diskPath: options.dataDir,
    version: options.version,
    probe: options.probe,
    clients,
    takeover,
    voters: () => {
      const v = voting.status;
      return v && v.voters.length > 1 ? { ready: v.ready.length, total: v.voters.length, leads: v.leads } : undefined;
    },
    canVote: () => voting.store.binary !== null,
    log: options.log,
  });
  const reload = (): void => {
    member.reload();
    settleRole();
    if (!member.membership()) {
      member.copy.drop();
      if (!open()) voting.erase();
    }
    refreshed();
    watchStandby();
    voting.refresh();
  };
  refreshed();
  watchStandby();
  voting.refresh();
  return {
    service,
    settings,
    member,
    feed,
    voting,
    clients,
    push,
    takeover,
    outages,
    kernel: open,
    status: (now) => {
      const m = member.membership();
      if (m) return memberStatus(m, member.state.steps, options.hostName(), now);
      const k = open();
      return k ? clusterStatus(k, now, voting.status) : singleDeviceStatus(options.hostName());
    },
    reload,
    close: () => {
      closed = true;
      push.close();
      outages.stop();
      watch.stop();
      feed.close();
      voting.halt();
      settings.close();
      kernel?.close();
      kernel = null;
    },
  };
}
