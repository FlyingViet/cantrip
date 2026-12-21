// The Windows host's cluster side, loaded with a dynamic import only when a kernel file exists or a
// /cluster/v1/ request arrives: a single device never loads libsodium or node:sqlite (design 19.1).
import { cryptoReady } from "./crypto";
import { ClusterKernel } from "./kernel";
import { ClusterService } from "./service";
import { clusterPaths, loadOrCreateKey } from "./clusterCli";
import { clusterStatus, singleDeviceStatus } from "./status";
import { sanitizeId } from "./member";

export interface HostCluster {
  readonly service: ClusterService;
  kernel(): ClusterKernel | null;
  status(now: number): unknown;
  close(): void;
}

export async function createHostCluster(dataDir: string, hostName: () => string): Promise<HostCluster> {
  await cryptoReady();
  const paths = clusterPaths(dataDir, "");
  let kernel: ClusterKernel | null = null;
  const open = (): ClusterKernel | null => {
    if (kernel) return kernel;
    if (!ClusterKernel.exists(paths.kernel)) return null;
    kernel = ClusterKernel.open(paths.kernel);
    return kernel;
  };
  const found = (): ClusterKernel => {
    const existing = open();
    if (existing) return existing;
    const k = ClusterKernel.open(paths.kernel);
    const key = loadOrCreateKey(paths.key);
    const name = hostName();
    k.found({ clusterName: name, device: { id: sanitizeId(name), name, publicKey: key.publicKey, tier: "member", capabilities: ["windows"], probe: {}, signins: {} } }, Date.now());
    kernel = k;
    return k;
  };
  const service = new ClusterService({ kernel: open, found });
  return {
    service,
    kernel: open,
    status: (now) => {
      const k = open();
      return k ? clusterStatus(k, now) : singleDeviceStatus(hostName());
    },
    close: () => {
      kernel?.close();
      kernel = null;
    },
  };
}
