// `cantrip cluster ...` on a host. Works on the local kernel file directly, so it
// needs no running server and starts nothing. With no kernel, only `status` answers
// (one device, every role) and nothing is created.
import { chmodSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { hostname } from "node:os";
import { dirname, join } from "node:path";
import { cryptoReady, generateDeviceKey, sign, type DeviceKeyPair } from "./crypto";
import { ClusterError, ClusterKernel } from "./kernel";
import { approvalText, removalText, type Role } from "./protocol";
import { clusterStatus, renderStatus, singleDeviceStatus } from "./status";
import { migrateWorkers } from "./migration";

export interface ClusterCliIO {
  out(line: string): void;
  err(line: string): void;
  env: Record<string, string | undefined>;
  stdinIsTTY: boolean;
  stdoutIsTTY: boolean;
  readStdin(): Promise<string>;
  /** Asks the person at the console to confirm; returns their typed answer. */
  prompt(question: string): Promise<string>;
  now(): number;
}

/** Environment markers that mean an agent, a hook, the sandbox or `secret run` is asking. */
export const AGENT_MARKERS = ["CANTRIP_TAB_ID", "CANTRIP_HOOK", "CANTRIP_SANDBOX_MODE", "CANTRIP_SECRET_RUN", "CLAUDECODE", "CANTRIP_REMOTE_API"];

/** `approve`, `remove` and the recovery key need a person at an interactive console (design 10.2). */
export function ownerConsoleRefusal(io: Pick<ClusterCliIO, "env" | "stdinIsTTY" | "stdoutIsTTY">): string | null {
  const marker = AGENT_MARKERS.find((m) => (io.env[m] ?? "") !== "");
  if (marker) return `Refused: this command needs the owner at a console, and ${marker} shows it was run by an agent, a hook or the sandbox. Run it yourself in a terminal on the coordinator.`;
  if (!io.stdinIsTTY || !io.stdoutIsTTY) return "Refused: this command needs an interactive terminal. Run it yourself in a terminal on the coordinator.";
  return null;
}

export interface ClusterPaths {
  dir: string;
  kernel: string;
  key: string;
  workers: string;
}

export function clusterPaths(dataDir: string, workersFile: string): ClusterPaths {
  return { dir: join(dataDir, "cluster"), kernel: join(dataDir, "cluster", "kernel.sqlite"), key: join(dataDir, "cluster", "device-key.json"), workers: workersFile };
}

export function loadOrCreateKey(path: string): DeviceKeyPair {
  if (existsSync(path)) return JSON.parse(readFileSync(path, "utf8")) as DeviceKeyPair;
  const key = generateDeviceKey();
  mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
  writeFileSync(path, JSON.stringify(key), { mode: 0o600 });
  try {
    chmodSync(path, 0o600);
  } catch {
    /* Windows */
  }
  return key;
}

function flag(args: string[], name: string): string | undefined {
  const i = args.indexOf(name);
  if (i >= 0 && i + 1 < args.length) return args[i + 1];
  const eq = args.find((a) => a.startsWith(`${name}=`));
  return eq ? eq.slice(name.length + 1) : undefined;
}

export function parseDuration(text: string | undefined, fallbackMs: number): number {
  if (!text) return fallbackMs;
  const m = /^(\d+)(s|m|h)?$/.exec(text.trim());
  if (!m) throw new ClusterError("bad-duration", `Can't read the duration "${text}". Use 30s, 10m or 2h.`);
  const n = Number(m[1]);
  return n * (m[2] === "h" ? 3_600_000 : m[2] === "m" ? 60_000 : 1000);
}

export async function runClusterCli(args: string[], paths: ClusterPaths, io: ClusterCliIO): Promise<number> {
  await cryptoReady();
  const sub = args[0] ?? "status";
  const rest = args.slice(1);
  const positional = rest.filter((a, i) => !a.startsWith("--") && !(i > 0 && rest[i - 1].startsWith("--") && !rest[i - 1].includes("=")));
  const json = args.includes("--json");
  const now = io.now();
  const hasKernel = ClusterKernel.exists(paths.kernel);

  try {
    if (sub === "status") {
      const status = hasKernel ? withKernel(paths, (k) => clusterStatus(k, now)) : singleDeviceStatus(hostname());
      io.out(json ? JSON.stringify(status, null, 2) : renderStatus(status));
      return 0;
    }
    if (sub === "migrate") {
      const plan = migrateWorkers(existsSync(paths.workers) ? readFileSync(paths.workers, "utf8") : null);
      io.out(json ? JSON.stringify(plan, null, 2) : plan.steps.map((s) => `- ${s}`).join("\n") || "Nothing to migrate.");
      return 0;
    }
    if (!hasKernel) {
      io.err("This device is not in a cluster. A cluster starts when another device runs `cantrip cluster join <this device>` and you approve it.");
      return 1;
    }
    return await withKernelAsync(paths, async (k) => {
      const ownerKey = loadOrCreateKey(paths.key);
      const self = k.devices().find((d) => d.publicKey === ownerKey.publicKey);
      const needOwner = async (): Promise<boolean> => {
        const refusal = ownerConsoleRefusal(io);
        if (refusal) {
          io.err(refusal);
          return false;
        }
        if (!self?.owner) {
          io.err("Refused: this device is not an owner device.");
          return false;
        }
        return true;
      };
      switch (sub) {
        case "approve": {
          if (!(await needOwner())) return 2;
          const id = positional[0];
          const request = k.pendingRequests(now).find((r) => r.id === id || r.id.startsWith(id ?? "-"));
          if (!request) throw new ClusterError("no-request", "No pending join request with that ID. Run `cantrip cluster status` to see requests.");
          const roles = (flag(rest, "--roles")?.split(",") ?? request.requestedRoles) as Role[];
          let code = flag(rest, "--code") ?? "";
          if (!request.tailnetNode && !code) code = (await io.prompt(`Type the code shown on ${request.name}: `)).trim();
          const confirm = (await io.prompt(`Admit ${request.name} (${request.tier}) as ${roles.join(" ")}? Type the device name to confirm: `)).trim();
          if (confirm !== request.name) throw new ClusterError("not-confirmed", "Not confirmed; nothing changed.");
          const unsigned = k.approvalFor(request, self!.id, roles, now, code);
          const device = k.admit({ ...unsigned, signature: sign(approvalText(unsigned), ownerKey.secretKey) }, now);
          const resealed = k.resealFor(device.id, { id: self!.id, key: ownerKey });
          io.out(`Admitted ${device.name} as ${device.roles.join(" ")}.${resealed.sealed.length ? ` Sealed ${resealed.sealed.length} secret(s) to it.` : ""}`);
          if (!k.hasRecoveryKey()) io.out("Next: create the offline recovery key with `cantrip cluster recovery-key --out <file>` and keep it in your password manager.");
          return 0;
        }
        case "cordon":
        case "uncordon": {
          const d = sub === "cordon" ? k.cordon(positional[0] ?? "") : k.uncordon(positional[0] ?? "");
          io.out(`${d.name}: ${d.state}`);
          return 0;
        }
        case "drain": {
          const deadline = now + parseDuration(flag(rest, "--deadline"), 10 * 60_000);
          const d = k.drain(positional[0] ?? "", deadline, now);
          io.out(`${d.name}: ${d.state} · ${k.runningJobs(d.id).length} job(s) running · deadline ${new Date(deadline).toISOString()}`);
          return 0;
        }
        case "remove": {
          if (!(await needOwner())) return 2;
          const target = k.device(positional[0] ?? "");
          if (!target) throw new ClusterError("unknown-device", "No such device.");
          const lost = rest.includes("--lost");
          const confirm = (await io.prompt(`Remove ${target.name}${lost ? " as lost" : ""}? Type the device name to confirm: `)).trim();
          if (confirm !== target.name) throw new ClusterError("not-confirmed", "Not confirmed; nothing changed.");
          const signature = sign(removalText(target.id, target.publicKey, k.epoch, self!.id, lost), ownerKey.secretKey);
          const { rotate } = k.remove(target.id, { signerId: self!.id, signature, lost }, now);
          io.out(`Removed ${target.name}; its key is refused from epoch ${k.epoch}.${rotate.length ? ` Rotate at their source: ${rotate.join(", ")}.` : ""}`);
          return 0;
        }
        case "recovery-key": {
          if (!(await needOwner())) return 2;
          const out = flag(rest, "--out");
          if (!out) throw new ClusterError("no-out", "Give a file: `cantrip cluster recovery-key --out <file>`. The key is never printed.");
          const rk = generateDeviceKey();
          writeFileSync(out, `${JSON.stringify({ kind: "cantrip-cluster-recovery-key", clusterId: k.clusterId, ...rk })}\n`, { mode: 0o600, flag: "wx" });
          k.addRecoveryKey(rk.publicKey, now);
          io.out(`Wrote the recovery key to ${out}. Move it into your password manager, then delete the file.`);
          return 0;
        }
        case "hold": {
          const action = positional[0];
          if (action === "add") {
            const h = k.setHold({ scope: flag(rest, "--scope") ?? "cluster", source: flag(rest, "--source") ?? "person", reason: flag(rest, "--reason") ?? "held", until: flag(rest, "--for") ? now + parseDuration(flag(rest, "--for"), 0) : null });
            io.out(json ? JSON.stringify(h) : `Hold ${h.id} on ${h.scope}`);
            return 0;
          }
          if (action === "lift") {
            k.liftHold(positional[1] ?? "");
            io.out("Lifted.");
            return 0;
          }
          io.out(JSON.stringify(k.holds(now), null, 2));
          return 0;
        }
        case "lease": {
          const action = positional[0];
          const resource = positional[1] ?? "";
          if (action === "acquire") {
            const r = k.acquireLease(resource, flag(rest, "--holder") ?? `cli-${process.pid}`, self?.id ?? "this-device", parseDuration(flag(rest, "--ttl"), 30 * 60_000), now);
            io.out(JSON.stringify(r));
            return r.ok ? 0 : 3;
          }
          if (action === "release") {
            k.releaseLease(resource, Number(positional[2]));
            io.out("Released.");
            return 0;
          }
          if (action === "check") {
            k.checkLease(resource, Number(positional[2]), now);
            io.out("Current.");
            return 0;
          }
          io.out(JSON.stringify(k.leases(now), null, 2));
          return 0;
        }
        case "secret": {
          const action = positional[0];
          if (action === "put") {
            const name = positional[1] ?? "";
            const scopeText = flag(rest, "--scope") ?? "all";
            const scope =
              scopeText === "all"
                ? { allMembers: true }
                : scopeText.startsWith("device:")
                  ? { devices: scopeText.slice(7).split(",") }
                  : { roles: scopeText.replace(/^role:/, "").split(",") };
            const value = await io.readStdin();
            if (!value) throw new ClusterError("empty", "Pipe the value on stdin; it is never taken from arguments.");
            const env = k.putSecret(name, new TextEncoder().encode(value.replace(/\n$/, "")), scope, { id: self!.id, key: ownerKey });
            io.out(`${name} v${env.version} sealed to ${Object.keys(env.sealed).length} device(s).`);
            return 0;
          }
          io.out(JSON.stringify(k.secretList(), null, 2));
          return 0;
        }
        default:
          io.err(`Unknown cluster command: ${sub}`);
          return 1;
      }
    });
  } catch (e) {
    io.err(e instanceof Error ? e.message : String(e));
    return 1;
  }
}

function withKernel<T>(paths: ClusterPaths, fn: (k: ClusterKernel) => T): T {
  const k = ClusterKernel.open(paths.kernel);
  try {
    return fn(k);
  } finally {
    k.close();
  }
}

async function withKernelAsync<T>(paths: ClusterPaths, fn: (k: ClusterKernel) => Promise<T>): Promise<T> {
  const k = ClusterKernel.open(paths.kernel);
  try {
    return await fn(k);
  } finally {
    k.close();
  }
}
