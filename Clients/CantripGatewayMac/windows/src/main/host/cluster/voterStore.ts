// This device's vote: the replicated store (rqlite) as a program of its own, started with exactly the voters the
// coordinator signed for (design section 6.3). Mirrors VoterStore.swift; `cantrip-witness` does the same in store.go.
// Nothing here runs, and the folder doesn't exist, on a device that doesn't vote.
import { execFile, spawn, type ChildProcess } from "node:child_process";
import { existsSync, mkdirSync, readFileSync } from "node:fs";
import { createServer } from "node:net";
import { networkInterfaces } from "node:os";
import { basename, join } from "node:path";
import { ClusterError } from "./errors";
import { writePrivate } from "./privateFile";
import { RqliteDatabase } from "./rqlite";
import { KernelStore } from "./store";
import { makeVoterCertificate, VOTER_NAME, type VoterNode, type VoterPlan } from "./voters";

export const STORE_PORT = 7788;

/** How others in this device's processes (`cantrip cluster`) find the running store. */
interface Running {
  pid: number;
  port: number;
  password: string;
  generation: number;
}

/** The store that comes with the app; null in a build without one, which then never offers to vote. */
export function storeBinary(): string | null {
  const set = process.env.CANTRIP_STORE_BINARY;
  if (set) return set;
  const file = process.resourcesPath ? join(process.resourcesPath, "cantrip-store", process.platform === "win32" ? "cantrip-store.exe" : "cantrip-store") : "";
  return file && existsSync(file) ? file : null;
}

/** Where the other voters reach this one: its address on the tailnet, else on the local network. */
export function storeAddress(all = networkInterfaces()): string | null {
  if (process.env.CANTRIP_STORE_ADDRESS) return process.env.CANTRIP_STORE_ADDRESS;
  const rank = (ip: string): number | null => {
    const [a, b] = ip.split(".").map(Number);
    if (a === 100 && b >= 64 && b < 128) return 0;
    return (a === 192 && b === 168) || a === 10 || (a === 172 && b >= 16 && b < 32) ? 1 : null;
  };
  const found = Object.values(all).flatMap((l) => l ?? []).filter((i) => i.family === "IPv4" && !i.internal && rank(i.address) !== null).map((i) => i.address);
  const best = found.sort((a, b) => rank(a)! - rank(b)! || (a < b ? -1 : a > b ? 1 : 0))[0];
  return best ? `${best}:${STORE_PORT}` : null;
}

/** Tests: a store and an address of its own for each of several hosts in one process. */
export interface VoterStoreOptions {
  binary?: string | null;
  address?: string;
}

const isGone = (c: ChildProcess) => c.exitCode !== null || c.signalCode !== null;
const pause = (ms: number) => new Promise<void>((r) => setTimeout(r, ms));

export class VoterStore {
  log?: (line: string) => void;
  private child: ChildProcess | null = null;
  private started = -Infinity;
  private pause = 1_000;
  private client: RqliteDatabase | null = null;
  private lastLine = 0;
  /** How often it was stopped: a start that was under way then must not go on. */
  private halts = 0;

  constructor(
    readonly folder: string,
    private readonly options: VoterStoreOptions = {},
  ) {}

  private file(name: string): string {
    return join(this.folder, name);
  }

  private read<T>(name: string): T | null {
    try {
      return JSON.parse(readFileSync(this.file(name), "utf8")) as T;
    } catch {
      return null;
    }
  }

  private write(name: string, text: string): void {
    mkdirSync(this.folder, { recursive: true, mode: 0o700 });
    writePrivate(this.file(name), text);
  }

  get exists(): boolean {
    return existsSync(this.folder);
  }

  get binary(): string | null {
    return this.options.binary !== undefined ? this.options.binary : storeBinary();
  }

  /** What this device offers when asked to vote. The key is made once and never leaves the folder. */
  node(me: string): VoterNode | null {
    const address = this.options.address ?? storeAddress();
    if (!this.binary || !address) return null;
    if (existsSync(this.file("voter.key")) && existsSync(this.file("voter.crt"))) return { id: me, address, cert: readFileSync(this.file("voter.crt"), "utf8") };
    const made = makeVoterCertificate();
    this.write("voter.key", made.key);
    this.write("voter.crt", made.cert);
    return { id: me, address, cert: made.cert };
  }

  // ---- the list this device votes with ----

  get plan(): VoterPlan | null {
    return this.read<VoterPlan>("plan.json");
  }

  keep(p: VoterPlan): void {
    const text = JSON.stringify(p);
    if (JSON.stringify(this.plan) !== text) this.write("plan.json", text);
  }

  // ---- the process ----

  private get running(): Running | null {
    return this.read<Running>("running.json");
  }

  /** Called every second while this device votes: starts the store, and again when it ended or the list is another one. */
  async run(p: VoterPlan, me: string): Promise<void> {
    const now = this.running, clock = performance.now();
    if (this.child && !isGone(this.child) && now?.generation === p.generation) {
      if (clock - this.started > 60_000) this.pause = 1_000;
      return;
    }
    if (now?.generation === p.generation && clock - this.started < this.pause) return;
    const binary = this.binary;
    if (!binary) throw new ClusterError("no-store", "This build of Cantrip comes without the cluster's store.", 501);
    const halts = this.halts;
    await this.end(me);
    const port = await freePort();
    if (this.halts !== halts) return;
    const args = this.arguments(p, me, port);
    const env = { ...Object.fromEntries(Object.entries(process.env).filter(([k]) => !k.startsWith("RQLITE_"))), GOMEMLIMIT: "48MiB" };
    this.pause = Math.min(this.pause * 2, 30_000);
    this.started = clock;
    const child = spawn(binary, args, { env, stdio: ["ignore", "ignore", "pipe"], windowsHide: true });
    child.on("error", (e) => this.log?.(`cluster-voter: the store can't start: ${e.message}`));
    child.stderr.on("data", (d: Buffer) => this.said(d.toString("utf8")));
    child.unref();
    (child.stderr as unknown as { unref?(): void }).unref?.();
    this.child = child;
    if (!child.pid) return;
    this.write("running.json", JSON.stringify({ pid: child.pid, port, password: p.password, generation: p.generation } satisfies Running));
    this.log?.(`cluster-voter: the store runs with ${p.nodes.length} voters, list ${p.generation}`);
  }

  /** The store's own warnings, one line a second at most. */
  private said(text: string): void {
    if (Date.now() - this.lastLine < 1_000) return;
    this.lastLine = Date.now();
    this.log?.(`cluster-voter: store: ${text.trim().split("\n")[0].slice(0, 200)}`);
  }

  private arguments(p: VoterPlan, me: string, port: number): string[] {
    const own = p.nodes.find((n) => n.id === me), colon = own?.address.lastIndexOf(":") ?? -1;
    if (!own || colon < 0) throw new ClusterError("bad-voters", "The voters' list doesn't name this device.");
    this.write("trusted.pem", p.nodes.map((n) => n.cert).join(""));
    this.write("auth.json", JSON.stringify([{ username: "cantrip", password: p.password, perms: ["all"] }]));
    const host = own.address.slice(0, colon), others = p.nodes.filter((n) => n.id !== me).map((n) => n.address);
    const listen = host === "127.0.0.1" || host === "[::1]" ? own.address : `0.0.0.0:${own.address.slice(colon + 1)}`;
    const f = (name: string) => this.file(name);
    return [
      "-node-id", me, "-http-addr", `127.0.0.1:${port}`, "-raft-addr", listen, "-raft-adv-addr", own.address, "-auth", f("auth.json"), "-join-as", "cantrip",
      "-node-cert", f("voter.crt"), "-node-key", f("voter.key"), "-node-ca-cert", f("trusted.pem"), "-node-verify-client", "-node-verify-server-name", VOTER_NAME,
      "-raft-log-level", "WARN", "-join-interval", "2s", "-join-attempts", "1000000",
      // The first voters start the store together; later ones join it.
      ...(p.generation === 1 ? ["-bootstrap-expect", String(p.nodes.length), "-bootstrap-expect-timeout", "10m", "-join", [...others, own.address].join(",")] : ["-join", others.join(",")]),
      f("data"),
    ];
  }

  /** Ends the store, also one that a Cantrip before this one left behind when it was killed. */
  private async end(me: string | null): Promise<void> {
    const child = this.child, old = this.running;
    this.child = null;
    this.client = null;
    if (child) {
      if (!isGone(child) && child.pid) {
        const gone = new Promise<void>((r) => child.once("exit", () => r()));
        child.kill();
        await Promise.race([gone, pause(5_000)]);
        if (!isGone(child)) {
          child.kill("SIGKILL");
          await Promise.race([gone, pause(5_000)]);
        }
      }
      return;
    }
    if (!old || old.pid < 2) return;
    // A process number is used again after a while, so its program is checked too. A store that is ending, or has no
    // time to answer, still holds its port and its files: only its end counts, not its silence.
    if (!(await this.isStore(old.pid))) return;
    const id = await new RqliteDatabase(old.port, old.password).nodeId();
    if (me !== null && id !== null && id !== me) return;
    this.log?.("cluster-voter: ending the store an earlier run left behind");
    for (const signal of ["SIGTERM", "SIGKILL"] as const) {
      try {
        process.kill(old.pid, signal);
      } catch {
        return;
      }
      for (const from = performance.now(); performance.now() - from < 5_000; await pause(50)) if (!(await this.isStore(old.pid))) return;
    }
  }

  private async isStore(pid: number): Promise<boolean> {
    const name = await programOf(pid);
    return name !== null && !!this.binary && name === basename(this.binary);
  }

  /** Cantrip quits: the vote pauses with it. */
  halt(): void {
    this.halts += 1;
    if (this.child && !isGone(this.child)) this.child.kill();
    this.child = null;
    this.client = null;
  }

  /** This device votes no more: the store ends. The caller then removes the folder. */
  async stop(): Promise<void> {
    this.halts += 1;
    await this.end(null);
  }

  // ---- asking it ----

  private get database(): RqliteDatabase | null {
    const r = this.running;
    if (!r) return null;
    if (this.client?.port !== r.port) this.client = new RqliteDatabase(r.port, r.password);
    return this.client;
  }

  /** Which list the store runs with, and whether it has joined the others. */
  async state(): Promise<{ generation: number; ready: boolean }> {
    const r = this.running;
    return { generation: r?.generation ?? 0, ready: (await this.database?.isReady()) ?? false };
  }

  /** This voter passes the store's own lead on to the coordinator, if it has it. */
  async handOver(to: string): Promise<boolean> {
    return (await this.database?.handOver(to)) ?? false;
  }

  async forget(id: string): Promise<void> {
    await this.asked().remove(id);
  }

  private asked(): RqliteDatabase {
    const d = this.database;
    if (!d) throw new ClusterError("no-majority", "Most of the cluster's voters can't be reached, so nothing can change right now. Running work goes on.", 503);
    return d;
  }

  /** The store through whichever process runs it now. */
  readonly store = new KernelStore(
    { execute: (s) => this.asked().execute(s), query: (s, agreed) => this.asked().query(s, agreed) },
    { execute: async (s) => this.asked().lease.execute(s), query: async (s, agreed) => this.asked().lease.query(s, agreed) },
  );
}

/** The file name of the program that runs as this process; null when none does. */
export function programOf(pid: number): Promise<string | null> {
  const [tool, args] = process.platform === "win32" ? ["tasklist", ["/FI", `PID eq ${pid}`, "/FO", "CSV", "/NH"]] : ["/bin/ps", ["-o", "comm=", "-p", String(pid)]];
  return new Promise((resolve) =>
    execFile(tool as string, args as string[], { windowsHide: true, timeout: 10_000 }, (_, out) => {
      const name = process.platform === "win32" ? /^"([^"]+)","\d+"/m.exec(out)?.[1] : out.trim();
      resolve(name ? basename(name) : null);
    }),
  );
}

async function freePort(): Promise<number> {
  const server = createServer();
  await new Promise<void>((resolve, reject) => server.once("error", reject).listen(0, "127.0.0.1", resolve));
  const { port } = server.address() as { port: number };
  await new Promise<void>((r) => server.close(() => r()));
  return port;
}
