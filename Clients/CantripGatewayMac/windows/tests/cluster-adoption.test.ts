// Local adoption (design section 10.2): the protocol without a network, on the macOS host's fixture and with
// the macOS host's cases, then two Windows hosts over this computer's own network address. Every refusal has a control.
import { readFileSync, existsSync, writeFileSync, mkdirSync, utimesSync } from "node:fs";
import { connect, type Socket } from "node:net";
import { networkInterfaces } from "node:os";
import { join } from "node:path";
import { afterEach, beforeAll, describe, expect, it } from "vitest";
import { AdoptableDevice, AdoptionByMain, addressBytes, CODE_TTL_MS, frame, frameLength, isLocal, isPlausible, isRefusedAddress, MAXIMUM_FRAME, newOffer, offerContext, possession, readMessage, type AdoptionMessage, type AdoptionOffer } from "../src/main/host/cluster/adoption";
import { AdoptionLink, type LocalAddress } from "../src/main/host/cluster/adoptionNetwork";
import { adoptionSection } from "../src/main/host/cluster/adoptionPage";
import { adoptionHTML } from "../src/main/host/cluster/adoptionWindow";
import { b64, cryptoReady, generateDeviceKey, hashHex, sign, type DeviceKeyPair } from "../src/main/host/cluster/crypto";
import { ask, approval, enroll, join2, Phone, TestHost, until, type Json } from "./clusterHosts";

const fixture = JSON.parse(readFileSync(join(__dirname, "../../../../Tests/Fixtures/cluster/adoption.json"), "utf8"));
const NOW = 1_800_000_000_000;

describe("adoption protocol", () => {
  let mainKey: DeviceKeyPair, deviceKey: DeviceKeyPair;
  beforeAll(async () => {
    await cryptoReady();
    [mainKey, deviceKey] = [generateDeviceKey(), generateDeviceKey()];
  });
  const device = (key = deviceKey) => new AdoptableDevice(newOffer("desk-b", "Desk B", "Windows 11", deviceKey.publicKey), NOW, (t) => sign(t, key.secretKey));
  const wire = (m: AdoptionMessage) => {
    const data = frame(m);
    expect(frameLength(data.subarray(0, 4))).toBe(data.length - 4);
    return readMessage(data.subarray(4));
  };
  const wrong = (d: AdoptableDevice) => (d.code === "000000" ? "111111" : "000000");

  /** One adoption from hello to done: "accepted", or the code of the refusal. */
  function adopt(d: AdoptableDevice, code: string, o: { at?: number; seen?: (offer: AdoptionOffer) => AdoptionOffer; edit?: (m: AdoptionMessage) => void } = {}): string {
    const at = o.at ?? NOW, attempt = d.attempt();
    try {
      const hello = attempt.receive(wire({ type: "hello" }), at).reply!;
      if (!hello.offer) return hello.code!;
      const main = new AdoptionByMain(o.seen?.(hello.offer) ?? hello.offer, code, mainKey.publicKey);
      const invite = main.invite(wire(attempt.receive(wire(main.start()), at).reply!), "https://desk-a.example.ts.net", "r1");
      o.edit?.(invite);
      const refused = attempt.receive(wire(invite), at).reply;
      if (refused) return refused.code!;
      main.accepted(wire(attempt.accept()));
      expect(attempt.receive(wire(main.done()), at)).toEqual({ reply: null, close: true });
      expect(attempt.isDone && attempt.invitation).toEqual({ address: "https://desk-a.example.ts.net", requestId: "r1", mainKey: mainKey.publicKey });
      return "accepted";
    } catch (e) {
      return (e as { code: string }).code;
    } finally {
      attempt.end(at);
    }
  }

  it("the right code adopts and costs nothing; a wrong one ends the attempt", () => {
    const d = device(), { code, offer } = d;
    expect(adopt(d, wrong(d))).toBe("wrong-code");
    for (let i = 0; i < 12; i++) expect(adopt(d, code)).toBe("accepted");
    expect([d.code, d.offer.nonce, d.isOpen]).toEqual([code, offer.nonce, true]);
  });

  it("the third wrong code replaces it and the tenth closes the screen", () => {
    const d = device();
    for (let i = 1; i <= 10; i++) {
      expect(d.isOpen).toBe(true);
      const { nonce } = d.offer;
      expect(adopt(d, wrong(d))).toBe("wrong-code");
      expect(d.isOpen && d.offer.nonce !== nonce).toBe(i % 3 === 0);
    }
    expect([d.isOpen, d.code]).toEqual([false, ""]);
    expect(adopt(d, "123456")).toBe("closed");
  });

  it("hanging up after a guess counts, and guesses never run side by side", () => {
    const d = device(), first = d.offer.nonce;
    for (let i = 0; i < 3; i++) {
      const attempt = d.attempt(), main = new AdoptionByMain(d.offer, wrong(d), mainKey.publicKey);
      expect(attempt.receive(main.start(), NOW).reply?.type).toBe("answer");
      expect(d.attempt().receive(main.start(), NOW).reply?.code).toBe("busy");
      expect(attempt.receive(main.start(), NOW).reply?.type).toBe("refused");
      attempt.end(NOW);
    }
    expect(d.offer.nonce).not.toBe(first);
    expect(adopt(d, d.code)).toBe("accepted");
  });

  it("the code changes every five minutes", () => {
    const d = device(), old = d.offer;
    expect(adopt(d, d.code, { at: NOW + CODE_TTL_MS - 1 })).toBe("accepted");
    expect(adopt(d, d.code, { at: NOW + CODE_TTL_MS, seen: () => old })).toBe("stale");
  });

  it("a changed offer, invitation, proof or key fails", () => {
    const edits: Array<Partial<AdoptionOffer>> = [{ publicKey: generateDeviceKey().publicKey }, { name: "Desk C" }, { deviceId: "desk-c" }, { system: "x" }, { roles: ["runner"] }, { tier: "linux-member" }, { expiresAt: 1 }, { protocol: 9 }];
    for (const edit of edits) {
      const d = device();
      expect(adopt(d, d.code, { seen: (o) => ({ ...o, ...edit }) }), JSON.stringify(edit)).toBe("wrong-code");
    }
    const d = device();
    expect(adopt(d, d.code, { edit: (m) => { m.sealed = Buffer.alloc(80, 1).toString("base64"); } })).toBe("adoption");
    expect(adopt(d, d.code, { edit: (m) => { m.proof = Buffer.alloc(32, 1).toString("base64"); } })).toBe("wrong-code");
    const thief = device(generateDeviceKey());
    expect(adopt(thief, thief.code)).toBe("adoption");
    expect(adopt(d, d.code, { seen: (o) => ({ ...o }) })).toBe("accepted");
  });

  it("a found device comes with what unlocks it on a phone, also in a cluster", () => {
    const offer = { deviceId: "desk-b", name: "desk-b", system: "Windows", publicKey: "k", nonce: "n", expiresAt: 1, tier: "member", roles: [] } as never;
    const enroll = (local: boolean, clustered: boolean, found = true): Json | undefined =>
      (adoptionSection({ local, alone: false, allowed: true, clustered, host: "desk-a", also: [], found: found ? [{ id: "r1", offer }] : [] }).fields as Json[]).find((f) => f.key === "cluster.enroll");
    expect(enroll(false, true)).toMatchObject({ readOnly: true });
    expect(enroll(false, false)).toBeDefined();
    expect(enroll(false, false)).not.toHaveProperty("readOnly");
    expect(enroll(false, true, false)).toBeUndefined();
    expect(enroll(true, true)).toBeUndefined();
  });

  it("frames are bounded and an offer that asks for more isn't listed", () => {
    for (const bad of [[0, 0, 0, 0], [0, 0, 64, 1], [255, 255, 255, 255], [0, 0, 5]]) expect(frameLength(Buffer.from(bad))).toBeNull();
    expect(() => frame({ type: "x", error: "a".repeat(MAXIMUM_FRAME) })).toThrow();
    for (const bad of ["[]", "null", "x", "{}"]) expect(() => readMessage(Buffer.from(bad))).toThrow();
    const good = device().offer;
    expect(isPlausible(good)).toBe(true);
    for (const bad of [{ roles: ["coordinator"] }, { roles: [] }, { tier: "linux-member" }, { publicKey: "AA==" }, { name: "a\u202eb" }, { name: "a\nb" }, { name: "" }, { deviceId: "a b" }]) expect(isPlausible({ ...good, ...bad }), JSON.stringify(bad)).toBe(false);
  });

  it("both hosts call the same connections local and bind the same things", () => {
    const interfaces = Object.entries(fixture.interfaces as Record<string, number>).map(([a, prefix]) => ({ address: addressBytes(a)!, prefix }));
    for (const c of fixture.cases) expect(isLocal(c.own, c.peer, interfaces), c.why).toBe(c.local);
    expect(new Set(fixture.cases.map((c: Json) => c.local)).size).toBe(2);
    expect(hashHex(b64.enc(offerContext(fixture.offer, fixture.mainKey)))).toBe(fixture.context);
    expect(hashHex(possession("c2lk", fixture.mainKey, fixture.offer.publicKey, "r1"))).toBe(fixture.possession);
  });
});

const lan: LocalAddress[] = Object.values(networkInterfaces()).flatMap((l) => l ?? []).flatMap((i) => {
  const address = addressBytes(i.address);
  return !address || i.internal || !i.cidr || i.family !== "IPv4" || isRefusedAddress(address) || i.address.startsWith("169.254.") ? [] : [{ address, prefix: Number(i.cidr.split("/")[1]), text: i.address, family: 4 as const }];
}).slice(0, 1);

describe.runIf(lan.length)("adoption between Windows hosts", () => {
  const hosts: TestHost[] = [];
  let network = lan;
  afterEach(async () => {
    network = lan;
    while (hosts.length) await hosts.pop()!.stop();
  });

  async function host(name: string, over: TestHost["adoption"] = {}): Promise<TestHost> {
    const h = new TestHost(name);
    // The network rules are real; only the announcement is injected (mdns.test.ts and the Bonjour test below cover it).
    h.adoption = { interfaces: async () => network, announce: async () => ({ stop() {} }), browseMs: 0, ...over };
    hosts.push(h);
    await h.start();
    h.config.update({ tailscaleURL: h.base });
    return h;
  }

  async function pair(): Promise<{ main: TestHost; device: TestHost }> {
    const device = await host("desk-b");
    const main = await host("desk-a", { browse: async () => device.cluster?.settings.adoption.screen.places ?? [] });
    expect((await device.request({ action: "cluster.adoptable.show" }, { local: true })).status).toBe(200);
    return { main, device };
  }
  const code = (h: TestHost): string => (h.screen.kind === "ready" ? h.screen.code : "");
  const wrong = (h: TestHost): string => (code(h) === "000000" ? "111111" : "000000");
  async function found(main: TestHost, local = true): Promise<Json> {
    const r = await main.cluster?.settings.perform({ action: "cluster.find" }, local, async () => true) ?? (await main.request({ action: "cluster.find" }, { local: true })).body.result;
    expect(r.message).toMatch(/^Found/);
    return Object.entries(await main.fields(local)).find(([k]) => k.startsWith("cluster.adopt."))![1];
  }
  const adopt = (main: TestHost, field: Json, typed: string) => main.request({ action: field.key, approval: { code: typed } }, { local: true });
  /** As a paired phone on this network. */
  const fromPhone = (main: TestHost, action: string, given: Json = {}, direct = true) =>
    main.cluster.settings.perform({ action, approval: given }, false, async () => direct).then((r) => ({ status: 200, message: String(r?.message) }), (e) => ({ status: e.status as number, message: e.message as string }));

  it("a device is found locally, adopted with the right code and listed", async () => {
    const { main, device } = await pair();
    const field = await found(main);
    expect(field.label).toBe("Adopt desk-b…");
    expect(field.signed.roles).toEqual(["executor", "runner", "service", "storage"]);
    expect(main.cluster.kernel()).toBeNull();
    const reply = await adopt(main, field, code(device));
    expect([reply.status, reply.body.result?.message]).toEqual([200, "desk-b joined."]);
    expect(main.asked).toEqual(["Adopt desk-b into your cluster"]);
    await until(() => device.screen.kind === "joined", "joined");
    expect(main.kernel.devices().map((d) => d.id).sort()).toEqual(["desk-a", "desk-b"]);
    expect(device.cluster.member.membership()!.cluster!.coordinatorKey).toBe(main.kernel.device("desk-a")!.publicKey);
    expect(await main.fields(true)).toHaveProperty(["cluster.desk-b.state"]);
  });

  it.runIf(process.platform === "darwin" && !process.env.CI)("is found with real Bonjour, and not once the screen is closed", async () => {
    const device = await host("desk-b", { announce: undefined });
    const main = await host("desk-a", { browseMs: 2000 });
    // Other devices on this network may show their code too, so only this one counts.
    const offers = async (): Promise<Json[]> => Object.values(await main.fields(true)).filter((f) => String(f.key).startsWith("cluster.adopt."));
    await main.request({ action: "cluster.find" }, { local: true });
    const before = (await offers()).map((f) => f.signed.publicKey);
    await device.request({ action: "cluster.adoptable.show" }, { local: true });
    const key = device.cluster.settings.adoption.screen.publicKey;
    expect(key).toBeTruthy();
    expect(before).not.toContain(key);
    const listed = async () => (await offers()).find((f) => f.signed.publicKey === key);
    // The open page's own look answers at once and lists it with the next revision.
    expect((await main.request({ action: "cluster.look" }, { local: true })).body.result).toEqual({});
    await until(async () => !!(await listed()), "listed by the page's own look");
    await main.request({ action: "cluster.find" }, { local: true });
    const field = (await listed())!;
    expect((await adopt(main, field, code(device))).status).toBe(200);
    expect(device.cluster.settings.adoption.screen.places).toEqual([]);
  }, 20_000);

  it("a wrong code is refused", async () => {
    const { main, device } = await pair();
    const field = await found(main);
    const reply = await adopt(main, field, wrong(device));
    expect([reply.status, reply.body.error]).toEqual([403, "Wrong code. Check the code on the new device and try again."]);
    expect([main.cluster.kernel(), device.cluster.member.membership(), device.cluster.member.hasPendingJoin]).toEqual([null, null, false]);
    expect((await adopt(main, field, "12")).status).toBe(422);
    expect((await adopt(main, field, code(device))).status).toBe(200);
  });

  it("a request from outside the local network is refused, at both ends", async () => {
    const { main, device } = await pair();
    // Over loopback without this PC's own key, as Tailscale Serve and a relay arrive.
    for (const action of ["cluster.find", "cluster.look"]) expect((await main.request({ action })).body.error).toMatch(/same network/);
    const field = await found(main);
    expect((await main.request({ action: field.key, approval: { code: code(device) } })).status).toBe(403);
    network = [{ address: addressBytes("192.0.2.10")!, prefix: 24, text: "192.0.2.10", family: 4 }];
    expect((await adopt(main, field, code(device))).body.error).toMatch(/same network/);
    // The new device hangs up by itself, without a word.
    const hello = () => new Promise<string>((resolve) => {
      const { host: at, port } = device.cluster.settings.adoption.screen.places[0];
      const s = connect({ host: at, port });
      let text = "";
      s.on("data", (d) => { text += d.toString("latin1"); s.destroy(); });
      s.on("error", () => undefined);
      s.on("close", () => resolve(text));
      s.write(frame({ type: "hello" }));
    });
    expect(await hello()).toBe("");
    network = lan;
    const near = await hello();
    expect(near).toContain("offer");
    expect(near).not.toContain(`"${code(device)}"`);
    expect((await adopt(main, field, code(device))).status).toBe(200);
  });

  it("a device in a cluster isn't adoptable, and one that left only after its owner allows it", async () => {
    const [a, b] = [await host("desk-a"), await host("desk-b")];
    await join2(b, a);
    const show = async (h: TestHost) => (await h.request({ action: "cluster.adoptable.show" }, { local: true })).body.error;
    expect(await show(b)).toMatch(/Add devices on desk-a/);
    expect(b.cluster.settings.adoption.screen.refusal()).toMatch(/already in/);
    expect(await show(a)).toMatch(/already coordinates/);
    b.cluster.member.eraseClusterMaterial();
    expect(await show(b)).toMatch(/turned off/);
    writeFileSync(join(b.dir, "cluster", "adoption.json"), "broken");
    expect(await show(b)).toMatch(/turned off/);
    await b.request({ action: "cluster.adoptable.on" }, { local: true });
    expect(await show(b)).toBeUndefined();
    expect(b.screen.kind).toBe("ready");
    // The switch also closes the screen.
    await b.request({ action: "cluster.adoptable.off" }, { local: true });
    expect([b.screen.kind, b.cluster.settings.adoption.screen.places]).toEqual(["off", []]);
    expect(await show(b)).toMatch(/turned off/);
  });

  it("the owner confirms before the code is shown", async () => {
    const h = await host("desk-b");
    h.answer = "canceled";
    const act = async (verb: string) => (await h.request({ action: `cluster.adoptable.${verb}` }, { local: true })).status;
    expect(await act("show")).toBe(403);
    expect([h.screen.kind, h.cluster.settings.adoption.screen.places]).toEqual(["off", []]);
    expect(await act("off")).toBe(200);
    expect(await act("on")).toBe(403);
    expect(await act("show")).toBe(409);
    h.answer = "verified";
    expect([await act("on"), await act("show"), h.screen.kind]).toEqual([200, 200, "ready"]);
    expect(h.asked).toHaveLength(4);
  });

  it("silent and half-closed connections are counted, then cut off", async () => {
    const { main, device } = await pair();
    const { host: at, port } = device.cluster.settings.adoption.screen.places[0];
    const dial = () => new Promise<Socket>((resolve) => {
      const s = connect({ host: at, port, allowHalfOpen: true }, () => resolve(s));
      s.on("error", () => undefined).on("data", () => undefined);
    });
    // Each is refused and half closed by the device; none closes its own half.
    const held = await Promise.all([1, 2, 3, 4].map(dial));
    for (const s of held) s.write(frame({ type: "nonsense" }));
    await Promise.all(held.map((s) => new Promise((r) => s.once("end", r))));
    const look = async () => (await main.cluster.settings.perform({ action: "cluster.find" }, true, async () => true))!.message;
    await main.request({ action: "cluster.find" }, { local: true });
    expect(await look()).toMatch(/^No device/);
    await until(() => held.every((s) => s.destroyed || s.closed) || (held.forEach((s) => s.write("x")), false), "cut off");
    expect(await look()).toBe("Found 1 device.");
    const link = await AdoptionLink.open(at, port, async () => network);
    const start = Date.now();
    await expect(link.receive(0.1)).rejects.toThrow();
    expect(Date.now() - start).toBeLessThan(3000);
  }, 20_000);

  it("a join Cantrip quit in the middle of stops counting", async () => {
    const h = await host("desk-b"), file = join(h.dir, "cluster", "pending-join.json");
    mkdirSync(join(h.dir, "cluster"), { recursive: true });
    writeFileSync(file, "{}");
    const show = async () => (await h.request({ action: "cluster.adoptable.show" }, { local: true })).status;
    expect(await show()).toBe(409);
    utimesSync(file, new Date(), new Date(Date.now() - 601_000));
    expect(await show()).toBe(200);
  });

  it("a device that asked to join some other way stops answering", async () => {
    const { main, device } = await pair();
    const field = await found(main);
    mkdirSync(join(device.dir, "cluster"), { recursive: true });
    writeFileSync(join(device.dir, "cluster", "pending-join.json"), "{}");
    expect((await adopt(main, field, code(device))).status).toBe(410);
    device.cluster.member.forgetPendingJoin();
    expect((await adopt(main, field, code(device))).status).toBe(200);
  });

  it("an agent can't adopt or open the screen; the owner's phone can", async () => {
    const { main, device } = await pair();
    const other = await host("desk-c");
    await join2(other, main);
    const phone = await enroll(main);
    const field = await found(main, false), typed = code(device);
    // Four tries: one more than a code survives, so a spent guess would show as a new code.
    for (let i = 0; i < 2; i++) {
      expect((await fromPhone(main, field.key, { code: typed })).message).toMatch(/Approve on/);
      expect((await fromPhone(main, field.key, approval(field.signed, new Phone(), { code: typed }))).message).toMatch(/not from a current owner/);
    }
    expect((await fromPhone(main, field.key, { ...approval(field.signed, phone, { code: typed }), code: wrong(device) })).message).toMatch(/does not verify/);
    main.answer = "canceled";
    expect((await adopt(main, field, typed)).body.error).toMatch(/Not confirmed/);
    for (const verb of ["show", "on", "off"]) expect((await fromPhone(main, `cluster.adoptable.${verb}`)).message).toMatch(/Do this on/);
    expect(code(device)).toBe(typed);
    expect(main.kernel.devices()).toHaveLength(2);
    const io = main.cliIO({ env: { CLAUDECODE: "1" } });
    expect(await main.cli(["approve", "x"], io)).not.toBe(0);
    const asked = main.asked.length;
    expect((await fromPhone(main, field.key, approval(field.signed, phone, { code: typed }), false)).message).toMatch(/same network/);
    expect((await fromPhone(main, field.key, approval(field.signed, phone, { code: typed }))).message).toBe("desk-b joined.");
    expect(main.asked.length).toBe(asked);
    await until(() => device.screen.kind === "joined", "joined");
  });

  it("a phone can be set up for the first adoption, only on this network", async () => {
    const { main } = await pair();
    await found(main, false);
    const phone = new Phone(), body = { action: "cluster.enroll", approver: { id: phone.id, name: "Phone", publicKey: phone.publicKey } };
    expect(await main.fields()).toHaveProperty(["cluster.enroll"]);
    expect((await main.request(body)).status).toBe(403);
    expect(main.cluster.kernel()).toBeNull();
    await main.cluster.settings.perform(body, false, async () => true);
    expect(main.kernel.approvers()).toHaveLength(0);
    expect((await main.request({ action: `cluster.trust.${phone.id}` }, { local: true })).status).toBe(200);
    expect(await main.fields()).toHaveProperty([`cluster.approver.${phone.id}`]);
  });

  it("a main device that can't be reached, or has no address, adds nothing", async () => {
    const { main, device } = await pair();
    const field = await found(main);
    main.config.update({ tailscaleURL: "http://127.0.0.1:9" });
    expect((await adopt(main, field, code(device))).body.error).toMatch(/can't reach this one over Tailscale/);
    expect([main.cluster.kernel(), device.cluster.member.hasPendingJoin, device.screen.kind]).toEqual([null, false, "failed"]);
  });

  it("only the key that proved the code can admit", async () => {
    const { main, device } = await pair();
    const { reply } = { reply: await adopt(main, await found(main), code(device)) };
    expect(reply.status).toBe(200);
    await until(() => device.screen.kind === "joined", "joined");
    const m = device.cluster.member, json = { address: main.base, deviceId: "desk-b", requestId: String(main.kernel.devices().length && (await lastRequest(main))) };
    m.eraseClusterMaterial();
    const file = join(device.dir, "cluster", "pending-join.json");
    writeFileSync(file, JSON.stringify({ ...json, coordinatorKey: generateDeviceKey().publicKey }));
    await m.pollJoin(true);
    expect([m.membership(), existsSync(file)]).toEqual([null, false]);
    writeFileSync(file, JSON.stringify({ ...json, coordinatorKey: main.kernel.device("desk-a")!.publicKey }));
    await m.pollJoin(true);
    expect(m.membership()?.deviceId).toBe("desk-b");
  });

  const lastRequest = async (main: TestHost): Promise<string> => {
    const { db } = main.kernel as unknown as { db: { prepare(sql: string): { get(): { id: string } } } };
    return db.prepare("SELECT id FROM join_requests ORDER BY rowid DESC LIMIT 1").get().id;
  };

  it("the code stays out of settings, and a join from a terminal still works", async () => {
    const { main, device } = await pair();
    await found(main);
    for (const h of [main, device]) for (const local of [true, false]) {
      let text = JSON.stringify((await h.request(null, { local })).body);
      for (const f of Object.values(await h.fields(local))) for (const part of [f.signed?.publicKey, f.signed?.nonce, f.signed?.requestId, f.signed && String(f.signed.expiresAt)]) if (part) text = text.replaceAll(part, "");
      expect(text).not.toMatch(new RegExp(`(?<![0-9a-f])${code(device)}(?![0-9a-f])`));
    }
    const other = await host("desk-c");
    const r = await ask(other, main);
    expect((await main.request({ action: r.action, approval: { code: r.code } }, { local: true })).status).toBe(200);
    expect(await r.done).toBe(0);
  });
});

describe("the window with the code", () => {
  it("shows the code, runs no script and never trusts a name", () => {
    const ready = adoptionHTML({ kind: "ready", code: "042917", expiresAt: NOW });
    expect(ready).toContain("042 917");
    expect(ready).toContain("Code 0 4 2 9 1 7");
    expect(ready).toContain("default-src 'none'");
    const joined = adoptionHTML({ kind: "joined", name: "<img src=x onerror=1>" });
    expect(joined).not.toContain("<img");
    for (const html of [ready, joined, adoptionHTML({ kind: "failed", reason: "x" }), adoptionHTML({ kind: "joining" })]) expect(html).not.toMatch(/<script/i);
    expect(joined).not.toContain("042");
  });
});
