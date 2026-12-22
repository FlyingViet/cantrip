// The Windows host's cluster side, loaded with a dynamic import only when a kernel or membership file
// exists or a /cluster/v1/ request arrives: a single device never loads libsodium or node:sqlite (design 19.1).
import type { HostBackendMonitor } from "../cliDiscovery";
import type { HostConfigStore, HostListenerStatus } from "../hostConfig";
import type { HostMCPStore, HostSkillsStore } from "../hostExtras";
import type { AgentPolicyStore } from "../policyAndHooks";
import type { Socket } from "node:net";
import { isDirect, localAddresses } from "./adoptionNetwork";
import { HostBundles } from "./bundles";
import { clusterPaths, hostKeyStore } from "./clusterCli";
import { cryptoReady } from "./crypto";
import { HostMember } from "./hostMember";
import { ClusterError, ClusterKernel } from "./kernel";
import { type DeviceKeyStore, loadOrCreate } from "./keyStore";
import { sanitizeId } from "./member";
import { type ConfirmOwner, windowsHello } from "./ownerPresence";
import type { ProbeReport } from "./probe";
import { ClusterService } from "./service";
import { ClusterSettings, type ClusterSettingsDeps } from "./settings";
import { clusterStatus, memberStatus, singleDeviceStatus } from "./status";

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
  /** Tests: a file key and a person who isn't there. */
  keyStore?: DeviceKeyStore;
  confirmOwner?: ConfirmOwner;
  adoption?: ClusterSettingsDeps["adoption"];
  probe?: () => Promise<ProbeReport>;
  log?: (line: string) => void;
}

export interface HostCluster {
  readonly service: ClusterService;
  readonly settings: ClusterSettings;
  readonly member: HostMember;
  kernel(): ClusterKernel | null;
  status(now: number): unknown;
  /** Whether a request came straight over this PC's local network. */
  isDirect(socket: Socket): Promise<boolean>;
  /** `cantrip cluster` changed the files from its own process. */
  reload(): void;
  close(): void;
}

export async function createHostCluster(options: HostClusterOptions): Promise<HostCluster> {
  await cryptoReady();
  const paths = clusterPaths(options.dataDir, options.workersFile);
  const keys = options.keyStore ?? hostKeyStore(paths);
  let kernel: ClusterKernel | null = null;
  const open = (): ClusterKernel | null => {
    if (kernel) return kernel;
    if (!ClusterKernel.exists(paths.kernel)) return null;
    kernel = ClusterKernel.open(paths.kernel);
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
  let settings: ClusterSettings | null = null;
  const service = new ClusterService({ kernel: open, found: () => {
      const m = member.membership();
      // One device is in one cluster: joins go to its coordinator.
      if (m) throw new ClusterError("member", `This device is in a cluster coordinated by ${m.cluster?.coordinatorName ?? "another device"}. Join there.`, 409);
      return found();
    }, onChange: () => settings?.refresh() });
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
    probe: options.probe,
    log: options.log,
  });
  settings.refresh();
  return {
    service,
    settings,
    member,
    kernel: open,
    isDirect: (socket) => isDirect(socket, options.adoption?.interfaces ?? localAddresses),
    status: (now) => {
      const m = member.membership();
      if (m) return memberStatus(m, member.state.steps, options.hostName());
      const k = open();
      return k ? clusterStatus(k, now) : singleDeviceStatus(options.hostName());
    },
    reload: () => {
      member.reload();
      settings.refresh();
    },
    close: () => {
      settings.close();
      kernel?.close();
      kernel = null;
    },
  };
}
