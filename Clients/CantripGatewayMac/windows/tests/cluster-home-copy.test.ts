// The storage-only member's side of Home's copy: it takes only what its main device signed, keeps it sealed, and gives it back.
import { createHash } from "node:crypto";
import { mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { cryptoReady, generateDeviceKey, hashHex, sealTo, openSealed, sign, type DeviceKeyPair } from "../src/main/host/cluster/crypto";
import { HomeCopyKeeper, isOwnNetwork, metaText, type HomeMeta, type HomeRecord } from "../src/main/host/cluster/homeCopy";
import { MemberAgent, type Fetch } from "../src/main/host/cluster/member";
import { canonical } from "../src/main/host/cluster/protocol";

const sealed = (text: string) => Buffer.from(`sealed ${createHash("sha256").update(text).digest("hex")}`);

class Head {
  readonly objects = new Map<number, Buffer>();
  records: HomeRecord[] = [];
  meta: HomeMeta;
  asked: string[] = [];
  signer: DeviceKeyPair;
  want = false;
  given = new Map<number, Buffer>();
  constructor(readonly key: DeviceKeyPair, log: string, serial = 1) {
    this.signer = key;
    this.meta = { log, epoch: 1, serial, whole: 0, keys: { "desk-a": sealTo(new Uint8Array(32).fill(7), key.publicKey) }, by: "desk-a", signature: "" };
  }
  add(n: number, text: string, drops: number[] = []): void {
    const data = sealed(text);
    this.objects.set(n, data);
    this.records = this.records.filter((r) => !drops.includes(r.n)).concat({ n, size: data.length, hash: createHash("sha256").update(data).digest("hex"), drops });
  }
  finish(): void {
    this.meta.whole = Math.max(...this.records.map((r) => r.n));
    this.meta.signature = sign(metaText(this.meta), this.key.secretKey);
  }
  fetch: Fetch = async (url, init) => {
    const path = new URL(url).pathname, body = init.body ? (JSON.parse(init.body) as Record<string, unknown>) : {};
    this.asked.push(`${init.method} ${path}`);
    const answer = (json: unknown, status = 200) => ({ status, json: async () => json });
    if (init.method === "GET") {
      const [, n] = path.split("/").slice(-3), data = this.objects.get(Number(n));
      return data ? answer({ data: data.toString("base64"), end: true }) : answer({ code: "no-copy" }, 404);
    }
    if (path.endsWith("/give")) return answer({ missing: (body.objects as HomeRecord[]).map((r) => r.n).filter((n) => !this.given.has(n)) });
    if (path.includes("/give/")) {
      this.given.set(Number(path.split("/").at(-2)), Buffer.from(String(body.data), "base64"));
      return answer({});
    }
    const known = body.log === this.meta.log ? Number(body.n) : 0;
    const payload = JSON.stringify(this.want ? { want: true } : { meta: this.meta, objects: this.records.filter((r) => r.n > known) });
    const text = canonical("standby", [["device", "nas"], ["nonce", String(body.nonce)], ["body", hashHex(payload)]]);
    return answer({ payload, signature: sign(text, this.signer.secretKey) });
  };
}

describe("home copy on a storage-only member", () => {
  let dir: string, head: Head, keeper: HomeCopyKeeper, agent: MemberAgent;
  const start = (address = "https://desk-a.example.ts.net") => {
    writeFileSync(join(dir, "membership.json"), JSON.stringify({ address, clusterId: "c", deviceId: "nas", roles: ["storage"], tier: "linux-member", epoch: 1, revoked: [], members: [], state: "ready", secrets: [], seen: {}, lastHeartbeat: 0, leader: { id: "desk-a", name: "desk-a", key: head.key.publicKey } }));
    agent = new MemberAgent(dir, "linux-member", (url, init) => head.fetch(url, init));
    keeper = new HomeCopyKeeper(agent);
  };
  beforeEach(async () => {
    await cryptoReady();
    dir = mkdtempSync(join(tmpdir(), "home-copy-"));
    head = new Head(generateDeviceKey(), "11111111-1111-4111-8111-111111111111");
    head.add(1, "a chat message");
    head.add(2, "a memory note");
    head.finish();
    start();
  });
  afterEach(() => rmSync(dir, { recursive: true, force: true }));

  it("keeps each object as it came, and has no key to it", async () => {
    expect(await keeper.poll()).toBe(true);
    expect(keeper.copy.all().map((r) => r.n)).toEqual([1, 2]);
    for (const [n, data] of head.objects) expect(readFileSync(join(dir, "home-copy/o", String(n)))).toEqual(data);
    const meta = JSON.parse(readFileSync(join(dir, "home-copy/meta.json"), "utf8")) as HomeMeta;
    expect(Object.keys(meta.keys)).toEqual(["desk-a"]);
    expect(openSealed(meta.keys["desk-a"]!, await agent.deviceKey())).toBeNull();
    expect(openSealed(meta.keys["desk-a"]!, head.key)).not.toBeNull(); // The control: the main device's own key opens it.
  });

  it("drops what a newer object replaces, also after a restart", async () => {
    await keeper.poll();
    head.add(3, "the note, changed", [2]);
    start();
    await keeper.poll();
    expect(readdirSync(join(dir, "home-copy/o")).sort()).toEqual(["1", "3"]);
  });

  it("takes nothing that another device signed, or that isn't what was announced", async () => {
    head.signer = generateDeviceKey();
    expect(await keeper.poll()).toBe(false);
    head.signer = head.key;
    head.meta.signature = sign(metaText(head.meta), generateDeviceKey().secretKey);
    await expect(keeper.poll()).rejects.toThrow("signed");
    head.finish();
    head.objects.set(2, sealed("something else"));
    await expect(keeper.poll()).rejects.toThrow("damaged");
    expect(keeper.copy.meta).toBeNull();
  });

  it("gives its copy to a new main device that has less", async () => {
    await keeper.poll();
    head.want = true;
    await keeper.poll();
    expect([...head.given]).toEqual([...head.objects]);
  });

  it("asks only on the owner's own network", async () => {
    start("https://cluster.example.com");
    expect(await keeper.poll()).toBe(false);
    expect(head.asked).toEqual([]);
    for (const h of ["127.0.0.1", [10, 0, 0, 4].join("."), [172, 20, 0, 1].join("."), [192, 168, 1, 2].join("."), [100, 64, 0, 9].join("."), "desk-a.example.ts.net", "[::1]"]) expect(isOwnNetwork(h), h).toBe(true);
    for (const h of ["8.8.8.8", [172, 32, 0, 1].join("."), [100, 128, 0, 1].join("."), "example.com", "10.example.com", "ts.net.example.com"]) expect(isOwnNetwork(h), h).toBe(false);
  });

  it("deletes the copy when the owner turns it off, and not when an older main device says nothing", async () => {
    await keeper.poll();
    keeper.follow(undefined);
    expect(keeper.copy.all()).toHaveLength(2);
    keeper.follow(false);
    expect(keeper.copy.meta).toBeNull();
    expect(readdirSync(dir)).not.toContain("home-copy");
  });
});
