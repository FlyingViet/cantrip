// Home's copy on a storage-only member: the sealed objects of the main device's log, kept as they come.
// The key is sealed to the full hosts, so this box can neither read them nor tell what they are; it gives
// them back to a new main device that has less. Mirrors HomeCopyReceiver.swift without its memory folder.
import { createHash } from "node:crypto";
import { appendFileSync, existsSync, mkdirSync, openSync, readFileSync, readSync, closeSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import { isIP } from "node:net";
import { join } from "node:path";
import { hashHex, randomNonceText, verify } from "./crypto";
import type { MemberAgent } from "./member";
import { canonical } from "./protocol";
import { writePrivate } from "./privateFile";

export const HOME_ROUTE = "/cluster/v1/home";
const CHUNK = 1_000_000;
const LARGEST = 200_010_000;

export interface HomeRecord { n: number; size: number; hash: string; drops: number[] }
export interface HomeMeta { log: string; epoch: number; serial: number; whole: number; keys: Record<string, string>; by: string; signature: string }

/** Only between the owner's own devices: this one, the home network, or Tailscale's encrypted link. Mirrors HomeCopy.isOwnNetwork. */
export function isOwnNetwork(host: string): boolean {
  const h = host.toLowerCase().replace(/^\[|\]$/g, "");
  if (h === "localhost" || h === "::1" || h.endsWith(".ts.net") || h.endsWith(".local") || (h.startsWith("fd") && h.includes(":")) || h.startsWith("fe80:")) return true;
  if (isIP(h) !== 4) return false;
  const [a, b] = h.split(".").map(Number) as [number, number];
  return a === 127 || a === 10 || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168) || (a === 100 && b >= 64 && b <= 127) || (a === 169 && b === 254);
}

export const metaText = (m: HomeMeta): string =>
  ["cantrip-home-log", m.log, m.epoch, m.serial, m.whole, m.by, ...Object.keys(m.keys).sort().map((k) => `${k}=${m.keys[k]}`)].join("\n");

const isRecord = (r: unknown): r is HomeRecord => {
  const x = r as HomeRecord;
  return Number.isSafeInteger(x?.n) && x.n > 0 && Number.isSafeInteger(x.size) && x.size > 0 && x.size <= LARGEST && /^[0-9a-f]{64}$/.test(x.hash) && Array.isArray(x.drops) && x.drops.every(Number.isSafeInteger);
};
const isMeta = (m: unknown): m is HomeMeta => {
  const x = m as HomeMeta;
  return typeof x?.log === "string" && /^[0-9a-f-]{36}$/.test(x.log) && [x.epoch, x.serial, x.whole].every(Number.isSafeInteger) && typeof x.by === "string" && typeof x.signature === "string" && !!x.keys && typeof x.keys === "object";
};

/** One log on disk: `meta.json`, one line per object in `objects.jsonl`, and the sealed objects. */
export class HomeLog {
  meta: HomeMeta | null = null;
  records = new Map<number, HomeRecord>();
  head = 0;

  constructor(readonly folder: string) {
    try {
      const meta: unknown = JSON.parse(readFileSync(join(folder, "meta.json"), "utf8"));
      if (!isMeta(meta)) return;
      this.meta = meta;
      for (const line of readFileSync(join(folder, "objects.jsonl"), "utf8").split("\n")) {
        try {
          const r: unknown = JSON.parse(line);
          if (isRecord(r)) this.take(r);
        } catch {
          // Empty, or cut off by a power loss: it was never announced.
        }
      }
    } catch {
      // No log here.
    }
  }

  file = (n: number): string => join(this.folder, "o", String(n));

  private take(r: HomeRecord): void {
    for (const old of r.drops) this.records.delete(old);
    this.records.set(r.n, r);
    this.head = Math.max(this.head, r.n);
  }

  begin(meta: HomeMeta): void {
    rmSync(this.folder, { recursive: true, force: true });
    mkdirSync(join(this.folder, "o"), { recursive: true, mode: 0o700 });
    writePrivate(join(this.folder, "objects.jsonl"), "");
    this.records.clear();
    this.head = 0;
    this.set(meta);
  }

  set(meta: HomeMeta): void {
    writePrivate(join(this.folder, "meta.json"), JSON.stringify(meta));
    this.meta = meta;
  }

  append(r: HomeRecord, data: Buffer): void {
    writeFileSync(`${this.file(r.n)}.new`, data, { mode: 0o600 });
    renameSync(`${this.file(r.n)}.new`, this.file(r.n));
    appendFileSync(join(this.folder, "objects.jsonl"), `${JSON.stringify(r)}\n`);
    this.take(r);
    for (const old of r.drops) rmSync(this.file(old), { force: true });
  }

  all = (): HomeRecord[] => [...this.records.values()].sort((a, b) => a.n - b.n);
  get report(): Record<string, unknown> | undefined {
    const m = this.meta;
    return m ? { log: m.log, epoch: m.epoch, serial: m.serial, n: this.head, whole: m.whole > 0 && this.head >= m.whole } : undefined;
  }

  read(n: number, index: number): { data: string; end: boolean } {
    const size = statSync(this.file(n)).size, buffer = Buffer.alloc(Math.max(0, Math.min(CHUNK, size - index * CHUNK))), fd = openSync(this.file(n), "r");
    try {
      const got = readSync(fd, buffer, 0, buffer.length, index * CHUNK);
      return { data: buffer.subarray(0, got).toString("base64"), end: index * CHUNK + got >= size };
    } finally {
      closeSync(fd);
    }
  }
}

export class HomeCopyKeeper {
  private kept: HomeLog;
  private next: HomeLog | null;
  private running = false;
  private pause = 0;

  constructor(private readonly agent: MemberAgent, private readonly log: (line: string) => void = () => undefined) {
    this.kept = new HomeLog(this.folder);
    this.next = existsSync(`${this.folder}.new`) ? new HomeLog(`${this.folder}.new`) : null;
    if (!this.next?.meta) this.next = null;
  }

  private get folder(): string {
    return join(this.agent.stateDir, "home-copy");
  }

  get copy(): HomeLog {
    return this.kept;
  }

  /** After each heartbeat: what the main device said about the copy. Undefined: an older one, which says nothing. */
  follow(on: boolean | undefined): void {
    if (on === false && (this.kept.meta || this.next)) this.drop();
    if (on !== true || this.running) return;
    this.running = true;
    void this.run().finally(() => (this.running = false));
  }

  /** Removed, or the owner turned it off. */
  drop(): void {
    for (const f of [this.folder, `${this.folder}.new`]) rmSync(f, { recursive: true, force: true });
    this.kept = new HomeLog(this.folder);
    this.next = null;
  }

  private async run(): Promise<void> {
    while (this.agent.homeCopy === true) {
      let ok = false;
      try {
        ok = await this.poll();
      } catch (e) {
        this.log(`home-copy: a part didn't arrive: ${e instanceof Error ? e.message : String(e)}`);
      }
      this.pause = ok ? 0 : Math.min(10_000, this.pause ? this.pause * 2 : 1_000);
      if (this.pause) await new Promise((r) => setTimeout(r, this.pause));
    }
  }

  /** One question to the main device, and what its answer brings. */
  async poll(): Promise<boolean> {
    const m = this.agent.membership(), leader = m?.leader;
    if (!m || !leader?.key || !isOwnNetwork(new URL(m.address).hostname)) return false;
    const nonce = randomNonceText(), at = this.next ?? this.kept;
    const reply = await this.agent.ask("POST", HOME_ROUTE, { nonce, log: at.meta?.log ?? "", n: at.head, has: this.kept.report }, 45_000);
    const payload = reply.json.payload, signature = reply.json.signature;
    if (reply.status !== 200 || typeof payload !== "string" || typeof signature !== "string") return false;
    if (!verify(canonical("standby", [["device", m.deviceId], ["nonce", nonce], ["body", hashHex(payload)]]), signature, leader.key)) return false;
    const json = JSON.parse(payload) as Record<string, unknown>;
    if (json.want === true) await this.give();
    if (json.wait === true) return false;
    if (!isMeta(json.meta) || !Array.isArray(json.objects)) return true;
    const meta = json.meta;
    if (meta.by !== leader.id || !verify(metaText(meta), meta.signature, leader.key)) throw new Error("it isn't signed by the main device");
    let to: HomeLog;
    if (this.kept.meta?.log === meta.log) to = this.kept;
    else if (this.next?.meta?.log === meta.log) to = this.next;
    else {
      to = this.next = new HomeLog(`${this.folder}.new`);
      to.begin(meta);
    }
    if (JSON.stringify(to.meta) !== JSON.stringify(meta)) to.set(meta);
    for (const r of json.objects.filter(isRecord)) {
      if (r.n <= to.head) continue;
      const data = await this.fetch(meta.log, r);
      if (data) to.append(r, data); // Replaced meanwhile: the next answer names the newer one.
    }
    if (to === this.next && meta.whole > 0 && to.head >= meta.whole) {
      rmSync(this.folder, { recursive: true, force: true });
      renameSync(`${this.folder}.new`, this.folder);
      this.kept = new HomeLog(this.folder);
      this.next = null;
      this.log(`home-copy: whole here, ${this.kept.records.size} sealed part(s)`);
    }
    return true;
  }

  private async fetch(log: string, r: HomeRecord): Promise<Buffer | null> {
    const parts: Buffer[] = [];
    for (let index = 0, size = 0, end = false; !end; index++) {
      const reply = await this.agent.ask("GET", `${HOME_ROUTE}/${log}/${r.n}/${index}`, undefined, 60_000);
      if (reply.status === 404 && reply.json.code === "no-copy") return null;
      if (reply.status !== 200 || typeof reply.json.data !== "string") throw new Error(String(reply.json.code ?? reply.status));
      const part = Buffer.from(reply.json.data, "base64");
      size += part.length;
      if (size > r.size) throw new Error("damaged");
      parts.push(part);
      end = reply.json.end !== false;
    }
    const all = Buffer.concat(parts);
    if (all.length !== r.size || createHash("sha256").update(all).digest("hex") !== r.hash) throw new Error("damaged");
    return all;
  }

  /** A new main device has less than this one. */
  private async give(): Promise<void> {
    const { kept } = this;
    if (!kept.meta) return;
    for (;;) {
      const reply = await this.agent.ask("POST", `${HOME_ROUTE}/give`, { meta: kept.meta, objects: kept.all() }, 60_000), missing = reply.json.missing;
      if (reply.status !== 200 || !Array.isArray(missing)) throw new Error(`the copy wasn't taken (${String(reply.json.code ?? reply.status)})`);
      if (!missing.length) return this.log("home-copy: gave the main device this copy");
      for (const n of missing as number[]) {
        for (let index = 0, end = false; !end; index++) {
          const part = kept.read(n, index);
          const answer = await this.agent.ask("POST", `${HOME_ROUTE}/give/${n}/${index}`, part, 60_000);
          if (answer.status !== 200) throw new Error(`the copy wasn't taken (${String(answer.json.code ?? answer.status)})`);
          end = part.end;
        }
      }
    }
  }
}
