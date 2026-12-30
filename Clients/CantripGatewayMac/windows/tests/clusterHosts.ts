// Throwaway Windows hosts over real loopback HTTP for the cluster tests: a file key instead of
// Credential Manager, a person who answers as told, and a fixed probe. Nothing reaches a live host.
import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { generateKeyPairSync, randomUUID, sign as nodeSign } from "node:crypto";
import { networkInterfaces, tmpdir } from "node:os";
import { join } from "node:path";
import { WindowsHostServer } from "../src/main/host/server";
import type { HostBackendRuntime } from "../src/main/host/backends";
import { addressBytes, isRefusedAddress } from "../src/main/host/cluster/adoption";
import type { LocalAddress } from "../src/main/host/cluster/adoptionNetwork";
import { runClusterCli, clusterPaths, type ClusterCliIO } from "../src/main/host/cluster/clusterCli";
import type { HostCluster } from "../src/main/host/cluster/hostCluster";
import { ClusterKernel } from "../src/main/host/cluster/kernel";
import { contentDigest } from "../src/main/host/cluster/kernelLog";
import { fileKeyStore } from "../src/main/host/cluster/keyStore";
import type { ScreenState } from "../src/main/host/cluster/adoptionHost";
import type { ClusterSettingsDeps } from "../src/main/host/cluster/settings";
import type { Presence } from "../src/main/host/cluster/ownerPresence";
import { approvalText, approverRevokeText, removalText, settingText, type DeviceTier, type Role } from "../src/main/host/cluster/protocol";
import type { VoterStoreOptions } from "../src/main/host/cluster/voterStore";
import type { SecretBox } from "../src/main/store";

export type Json = Record<string, any>;

export const plainBox: SecretBox = { isEncryptionAvailable: () => true, encryptString: (t) => Buffer.from(t, "utf8"), decryptString: (b) => b.toString("utf8") };

export class Phone {
  readonly id = `client:${randomUUID()}`;
  readonly publicKey: string;
  readonly sign: (text: string) => string;
  constructor() {
    const { publicKey, privateKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
    const jwk = publicKey.export({ format: "jwk" });
    this.publicKey = Buffer.concat([Buffer.from([4]), Buffer.from(jwk.x!, "base64url"), Buffer.from(jwk.y!, "base64url")]).toString("base64");
    this.sign = (text) => nodeSign("sha256", Buffer.from(text), { key: privateKey, dsaEncoding: "ieee-p1363" }).toString("base64");
  }
}

/** Signs what a field's `signed` payload describes, as a paired client does. */
export function approval(signed: Json, phone: Phone, over: { code?: string; roles?: Role[]; value?: string } = {}): Json {
  const s = signed;
  const main =
    s.kind === "join" ? approvalText({ requestId: s.requestId, publicKey: s.publicKey, tailnetNode: s.tailnetNode, tier: s.tier as DeviceTier, roles: over.roles ?? s.roles, nonce: s.nonce, expiresAt: s.expiresAt, code: over.code ?? "", signerId: phone.id })
    : s.kind === "remove" ? removalText(s.deviceId, s.publicKey, s.epoch, phone.id, s.lost)
    : s.kind === "revoke" ? approverRevokeText(s.id, s.publicKey, s.epoch, phone.id)
    : s.kind === "setting" ? settingText(s.key, over.value ?? "", s.revision, phone.id)
    : "share";
  const also = Object.fromEntries(((s.also ?? []) as Json[]).map((i) => [i.key, phone.sign(settingText(i.key, i.value, i.revision, phone.id))]));
  return { signerId: phone.id, code: over.code ?? "", signature: phone.sign(main), also };
}

export function fieldsOf(manifest: Json): Record<string, Json> {
  return Object.fromEntries((manifest.pages as Json[]).flatMap((p) => (p.sections as Json[]).flatMap((s) => (s.fields as Json[]).map((f) => [f.key, f]))));
}

export class TestHost {
  answer: Presence = "verified";
  asked: string[] = [];
  readonly dir = mkdtempSync(join(tmpdir(), "cantrip-cluster-"));
  readonly keyStore = fileKeyStore(join(this.dir, "cluster", "device-key.json"));
  readonly workersFile = join(this.dir, "workers.json");
  server!: WindowsHostServer;
  /** What the window with the adoption code shows. */
  screen: ScreenState = { kind: "off" };
  adoption: NonNullable<ClusterSettingsDeps["adoption"]> = {};
  /** Its vote, where a test wants voters: no store otherwise, whatever this computer has. */
  voter: VoterStoreOptions = { binary: null };
  /** Who answers prompts, and where alerts go, where a test wants either. */
  runtime?: HostBackendRuntime;
  push?: { origin: string; retryMs?: number };
  /** Kept over a restart when it isn't 0. */
  port = 0;
  readonly logs: string[] = [];

  /** How often the host asked for this computer's Tailscale address. It is never the real one: that comes a moment
   * after the start, so two answers of one host differed on a computer that has Tailscale. */
  tailscaleAsked = 0;

  constructor(readonly name: string) {}

  seed(files: Record<string, unknown>): void {
    for (const [name, value] of Object.entries(files)) {
      mkdirSync(join(this.dir, name, ".."), { recursive: true });
      writeFileSync(join(this.dir, name), typeof value === "string" ? value : JSON.stringify(value));
    }
  }

  async start(config: Json = {}): Promise<this> {
    this.server = new WindowsHostServer({
      dataDir: this.dir,
      secretBox: plainBox,
      loopbackPortOverride: this.port,
      ...(this.runtime ? { backendRuntime: this.runtime } : {}),
      log: (line) => void this.logs.push(line),
      detectTailscale: async () => {
        this.tailscaleAsked += 1;
        return null;
      },
      showAdoption: (state) => { this.screen = state; },
      clusterOverrides: {
        adoption: this.adoption,
        voter: this.voter,
        ...(this.push ? { push: this.push } : {}),
        keyStore: this.keyStore,
        workersFile: this.workersFile,
        confirmOwner: async (reason) => {
          this.asked.push(reason);
          return this.answer;
        },
        probe: async () => ({ capabilities: ["windows"], signins: {}, details: { os: "Windows", arch: "amd64", cores: 8, totalRamGB: 32, freeRamGB: 20 } }) as never,
      },
    });
    this.config.update({ hostName: this.name, ...config });
    await this.server.start();
    return this;
  }

  /** Switched off, with its files as they are: `start` is the same device again. */
  async kill(): Promise<void> {
    await this.server.stop();
  }

  async stop(): Promise<void> {
    await this.server.stop();
    rmSync(this.dir, { recursive: true, force: true });
  }

  get base(): string {
    return `http://127.0.0.1:${this.server.loopbackPort}`;
  }
  get config() {
    return (this.server as unknown as { configStore: import("../src/main/host/hostConfig").HostConfigStore }).configStore;
  }
  get cluster(): HostCluster {
    return (this.server as unknown as { cluster: HostCluster }).cluster;
  }
  get kernel(): ClusterKernel {
    return this.cluster.kernel()!;
  }
  pipe(...args: string[]): Promise<{ ok: boolean; error?: string }> {
    return (this.server as unknown as { handleCliCommand(c: string, a: string[], b: Json): Promise<{ ok: boolean; error?: string }> }).handleCliCommand(args[0], args.slice(1), {});
  }

  async request(body: Json | null, opts: { local?: boolean; device?: string } = {}): Promise<{ status: number; body: Json }> {
    const res = await fetch(`${this.base}/api/v1/settings${opts.device ? `?device=${encodeURIComponent(opts.device)}` : ""}`, {
      method: body ? "POST" : "GET",
      headers: { authorization: `Bearer ${this.server.token}`, "content-type": "application/json", ...(opts.local ? { "x-cantrip-local-key": this.server.localKey } : {}) },
      ...(body ? { body: JSON.stringify(body) } : {}),
    });
    return { status: res.status, body: (await res.json()) as Json };
  }

  async fields(local = false): Promise<Record<string, Json>> {
    return fieldsOf((await this.request(null, { local })).body);
  }

  cliIO(over: Partial<ClusterCliIO> = {}): ClusterCliIO & { lines: string[]; errors: string[] } {
    const lines: string[] = [], errors: string[] = [];
    return {
      lines, errors,
      out: (l) => void lines.push(l), err: (l) => void errors.push(l),
      env: {}, stdinIsTTY: true, stdoutIsTTY: true,
      readStdin: async () => "", prompt: async () => "", now: () => Date.now(),
      keyStore: this.keyStore, announce: async () => void (await this.pipe("cluster-changed")),
      wait: () => new Promise((r) => setTimeout(r, 10)),
      ...over,
    };
  }

  cli(args: string[], io: ClusterCliIO): Promise<number> {
    return runClusterCli(args, clusterPaths(this.dir, this.workersFile), io);
  }
}

export async function until<T>(read: () => T | Promise<T>, what: string): Promise<NonNullable<T>> {
  for (let i = 0; i < 600; i++) {
    const value = await read();
    if (value) return value as NonNullable<T>;
    await new Promise((r) => setTimeout(r, 10));
  }
  throw new Error(`never happened: ${what}`);
}

/** Runs the real `cantrip cluster join` on `member`; the code it shows and its exit status. */
export async function ask(member: TestHost, coordinator: TestHost): Promise<{ code: string; action: string; field: Json; done: Promise<number>; io: ReturnType<TestHost["cliIO"]> }> {
  const io = member.cliIO();
  const done = member.cli(["join", coordinator.base, "--name", member.name], io);
  const code = await until(() => /Code: (\d{6})/.exec(io.lines.join("\n"))?.[1], "a join code");
  const [action, field] = Object.entries(await coordinator.fields()).find(([k, f]) => k.startsWith("cluster.approve.") && f.signed.name === member.name)!;
  return { code, action, field, done, io };
}

export async function join2(member: TestHost, coordinator: TestHost): Promise<void> {
  const r = await ask(member, coordinator);
  const reply = await coordinator.request({ action: r.action, approval: { code: r.code } }, { local: true });
  if (reply.status !== 200) throw new Error(JSON.stringify(reply.body));
  if ((await r.done) !== 0) throw new Error(r.io.errors.join("\n"));
  await synced(member);
}

/** Waits until the member applied everything the coordinator has now. */
export async function synced(member: TestHost): Promise<void> {
  for (let i = 0; i < 2; i++) {
    let outcome = "busy";
    while (outcome === "busy") {
      outcome = await member.cluster.member.beat();
      if (outcome === "busy") await new Promise((r) => setTimeout(r, 5));
    }
  }
}

export async function enroll(coordinator: TestHost): Promise<Phone> {
  const phone = new Phone();
  await coordinator.request({ action: "cluster.enroll", approver: { id: phone.id, name: "Phone", publicKey: phone.publicKey } });
  const reply = await coordinator.request({ action: `cluster.trust.${phone.id}` }, { local: true });
  if (reply.status !== 200) throw new Error(JSON.stringify(reply.body));
  return phone;
}

/** This computer's own network address, for two devices that have to be on the same network. */
export const lan: LocalAddress[] = Object.values(networkInterfaces()).flatMap((l) => l ?? []).flatMap((i) => {
  const address = addressBytes(i.address);
  return !address || i.internal || !i.cidr || i.family !== "IPv4" || isRefusedAddress(address) || i.address.startsWith("169.254.") ? [] : [{ address, prefix: Number(i.cidr.split("/")[1]), text: i.address, family: 4 as const }];
}).slice(0, 1);

/** Waits as long as a busy computer needs, and says how long that was. */
export const slow = async <T>(read: () => T | Promise<T>, what: string, ms = 30_000): Promise<number> => {
  const from = Date.now();
  while (!(await read())) {
    if (Date.now() - from > ms) throw new Error(`never happened: ${what}`);
    await new Promise((r) => setTimeout(r, 20));
  }
  return Date.now() - from;
};
/** What a device's copy holds, read as another process would. */
export function copyDigest(h: TestHost): string {
  const path = join(h.dir, "cluster", "standby.sqlite");
  if (!existsSync(path)) return "none";
  const k = ClusterKernel.open(path);
  try {
    return contentDigest(k);
  } finally {
    k.close();
  }
}
/** Everything the main device has written so far is in the standby's copy. */
export const copied = (from: TestHost, to: TestHost) => slow(() => contentDigest(from.kernel) === copyDigest(to), `${to.name}'s copy`);
