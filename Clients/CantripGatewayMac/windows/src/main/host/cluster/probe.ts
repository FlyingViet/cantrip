// The capability probe (design sections 7.1 and 10.3). For members the probe is
// the source of truth; a Linux member's output is filtered again by its tier.
import { execFile } from "node:child_process";
import { existsSync, readFileSync, statfsSync } from "node:fs";
import { request } from "node:http";
import { arch, cpus, freemem, platform, release, totalmem } from "node:os";
import { promisify } from "node:util";
import { CLUSTER_PROTOCOL_VERSION, sanitizeCapabilities, type DeviceTier } from "./protocol";

const execFileAsync = promisify(execFile);

export interface ProbeReport {
  protocol: number;
  capabilities: string[];
  signins: Record<string, "verified" | "signed-out" | "expired" | "unknown">;
  details: {
    os: string;
    osVersion: string;
    arch: string;
    cores: number;
    totalRamGB: number;
    freeRamGB: number;
    /** The machine's memory when a container limit makes totalRamGB smaller. */
    hostTotalRamGB?: number;
    disk: { path: string; totalGB: number; freeGB: number } | null;
    container: boolean;
    docker: { engine: string | null; socket: boolean; note: string };
    slotsTotal: number;
    slotsFree: number;
    pendingManualSteps: string[];
    /** The Cantrip that runs there. */
    build?: string;
    /** Where the other devices reach it. */
    address?: string;
    /** `host:port` of its encrypted LAN port, for paired clients. */
    direct?: string[];
  };
}

/** What the Linux member was built from: scripts/build-member.mjs writes it into the program. */
const MEMBER_BUILD = process.env.CANTRIP_MEMBER_BUILD ?? "";

const GB = 1024 ** 3;
const round1 = (n: number) => Math.round(n * 10) / 10;

export function normalizeArch(a: string): string {
  if (a === "x64" || a === "x86_64") return "amd64";
  if (a === "arm64" || a === "aarch64") return "arm64";
  return a;
}

function inContainer(): boolean {
  if (existsSync("/.dockerenv") || existsSync("/run/.containerenv")) return true;
  try {
    return /docker|containerd|kubepods|libpod/.test(readFileSync("/proc/1/cgroup", "utf8"));
  } catch {
    return false;
  }
}

/** A container may be limited below the host's memory; cgroup v2 then v1. */
function cgroupMemoryLimit(): number | null {
  for (const path of ["/sys/fs/cgroup/memory.max", "/sys/fs/cgroup/memory/memory.limit_in_bytes"]) {
    try {
      const raw = readFileSync(path, "utf8").trim();
      if (raw === "max") return null;
      const n = Number(raw);
      if (Number.isFinite(n) && n > 0 && n < 2 ** 60) return n;
    } catch {
      /* not limited or not Linux */
    }
  }
  return null;
}

function cgroupMemoryUsed(): number | null {
  for (const path of ["/sys/fs/cgroup/memory.current", "/sys/fs/cgroup/memory/memory.usage_in_bytes"]) {
    try {
      const n = Number(readFileSync(path, "utf8").trim());
      if (Number.isFinite(n) && n >= 0) return n;
    } catch {
      /* not available */
    }
  }
  return null;
}

function linuxOSVersion(): string {
  try {
    const text = readFileSync("/etc/os-release", "utf8");
    const pretty = /^PRETTY_NAME="?([^"\n]+)"?/m.exec(text);
    return pretty ? `${pretty[1]} · kernel ${release()}` : release();
  } catch {
    return release();
  }
}

function dockerVersionOverSocket(socketPath: string): Promise<string | null> {
  return new Promise((resolve) => {
    const req = request({ socketPath, path: "/version", method: "GET", timeout: 2000 }, (res) => {
      let body = "";
      res.on("data", (c) => (body += c));
      res.on("end", () => {
        try {
          resolve(String(JSON.parse(body).Version ?? "") || null);
        } catch {
          resolve(null);
        }
      });
    });
    req.on("error", () => resolve(null));
    req.on("timeout", () => {
      req.destroy();
      resolve(null);
    });
    req.end();
  });
}

async function dockerProbe(container: boolean): Promise<ProbeReport["details"]["docker"]> {
  const socket = "/var/run/docker.sock";
  if (platform() !== "win32" && existsSync(socket)) {
    const engine = await dockerVersionOverSocket(socket);
    return { engine, socket: true, note: engine ? "engine reachable" : "socket present, engine not answering" };
  }
  try {
    const { stdout } = await execFileAsync("docker", ["version", "--format", "{{.Server.Version}}"], { timeout: 4000 });
    const engine = stdout.trim() || null;
    return { engine, socket: false, note: engine ? "docker CLI" : "docker CLI without engine" };
  } catch {
    return {
      engine: null,
      socket: false,
      note: container ? "running in a container; the host's Docker engine is not mounted (by design)" : "Docker not installed",
    };
  }
}

export async function probeLocal(opts: { tier: DeviceTier; diskPath: string; slotsTotal?: number; extraCapabilities?: string[] }): Promise<ProbeReport> {
  const os = platform() === "darwin" ? "macos" : platform() === "win32" ? "windows" : platform();
  const container = os === "linux" && inContainer();
  const limit = os === "linux" ? cgroupMemoryLimit() : null;
  const total = limit ? Math.min(limit, totalmem()) : totalmem();
  let disk: ProbeReport["details"]["disk"] = null;
  try {
    const st = statfsSync(opts.diskPath);
    disk = { path: opts.diskPath, totalGB: round1((st.blocks * st.bsize) / GB), freeGB: round1((st.bavail * st.bsize) / GB) };
  } catch {
    disk = null;
  }
  const docker = await dockerProbe(container);
  const a = normalizeArch(arch());
  const caps = [os, `arch:${a}`, "node", ...(opts.extraCapabilities ?? [])];
  if (docker.engine) caps.push("docker");
  if (container) caps.push("container");
  const slotsTotal = opts.slotsTotal ?? Math.max(1, Math.floor(cpus().length / 2));
  const pending: string[] = [];
  if (opts.tier === "linux-member" && !docker.engine) pending.push("Docker jobs need the host's Docker engine; this member runs only plain Linux jobs until the owner mounts it");
  return {
    protocol: CLUSTER_PROTOCOL_VERSION,
    capabilities: sanitizeCapabilities(opts.tier, caps),
    signins: {},
    details: {
      os,
      osVersion: os === "linux" ? linuxOSVersion() : release(),
      arch: a,
      cores: cpus().length,
      totalRamGB: round1(total / GB),
      freeRamGB: round1((limit ? Math.max(0, total - (cgroupMemoryUsed() ?? 0)) : Math.min(freemem(), total)) / GB),
      ...(limit && limit < totalmem() ? { hostTotalRamGB: round1(totalmem() / GB) } : {}),
      disk,
      container,
      docker,
      slotsTotal,
      slotsFree: slotsTotal,
      pendingManualSteps: pending,
      ...(opts.tier === "linux-member" && MEMBER_BUILD ? { build: MEMBER_BUILD } : {}),
    },
  };
}
