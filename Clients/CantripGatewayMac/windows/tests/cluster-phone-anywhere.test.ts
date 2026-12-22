// The owner's iPhone on another network (design section 10.2, "Approving from anywhere"): what proves it, then
// real Windows hosts over loopback HTTP without the PC's own key. Mirrors AppAttestXCTests and ClusterPhoneFromAnywhereXCTests.
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { afterEach, beforeAll, describe, expect, it } from "vitest";
import { APP_ATTEST, checkAttestation, checkObject, codeAnswerText, phoneCodeText, phoneEnrollText, PhoneChallenges, sealCode, type AppAttest } from "../src/main/host/cluster/appAttest";
import { OFFERS_FOR_MS } from "../src/main/host/cluster/adoptionHost";
import { cryptoReady, fingerprint, generateDeviceKey, sign } from "../src/main/host/cluster/crypto";
import { askForCode, challenge, enrollFromAnywhere, openCode, TestApple } from "./attestations";
import { approval, ask, join2, lan, Phone, TestHost, until, type Json } from "./clusterHosts";

const fixture = JSON.parse(readFileSync(join(__dirname, "../../../../Tests/Fixtures/cluster/app-attest.json"), "utf8"));
const NOW = 1_800_000_000_000;
const outcome = (body: () => void): string => {
  try {
    body();
    return "accepted";
  } catch (e) {
    return (e as { code: string }).code;
  }
};

beforeAll(cryptoReady);

describe("what proves a phone", () => {
  it("Apple's sample is accepted under Apple's root", () => {
    const a = fixture.apple;
    const check = (rules: AppAttest, text = a.challenge, now = a.now) => outcome(() => checkObject(a.object, a.keyId, Buffer.from(text), now, rules));
    expect(check(APP_ATTEST)).toBe("attest-app");
    const own = { ...APP_ATTEST, appHash: createHash("sha256").update(a.appID).digest("hex") };
    expect(check(own)).toBe("attest-category");
    const good = { ...own, categories: [a.category] };
    expect(check(good)).toBe("accepted");
    expect(check(good, "another challenge")).toBe("attest-statement");
    expect(check(good, a.challenge, a.expired)).toBe("attest-chain");
    expect(check({ ...good, root: new TestApple().rules.root })).toBe("attest-chain");
  });

  it("one wrong part is enough to refuse", () => {
    const apple = new TestApple();
    const check = (change = {}, rules = apple.rules) => outcome(() => checkAttestation(apple.make("text", "n", change), "text", NOW, rules));
    expect(check({}, APP_ATTEST)).toBe("attest-chain");
    expect(check()).toBe("accepted");
    expect(check({ category: 4 })).toBe("accepted");
    expect(check({ category: 3 })).toBe("attest-category");
    expect(check({ category: 6 })).toBe("attest-category");
    expect(check({ category: null })).toBe("attest-category-missing");
    expect(check({ app: "9M3XNFG4J7.com.example.other" })).toBe("attest-app");
    expect(check({ environment: Buffer.from("appattestdevelop") })).toBe("attest-environment");
    expect(check({ system: "macosx" })).toBe("attest-system");
    expect(check({ system: null })).toBe("attest-system");
    expect(check({ counter: 1 })).toBe("attest-key");
    expect(check({ otherKeyId: true })).toBe("attest-key");
    expect(check({ text: "another text" })).toBe("attest-statement");
    expect(check({ end: 1_750_000_000_000 })).toBe("attest-chain");
    const good = apple.make("text", "n");
    for (const object of ["", "AAAA", good.object.slice(0, -8), "A".repeat(60_000)]) expect(outcome(() => checkAttestation({ ...good, object }, "text", NOW, apple.rules))).toBe("attest-format");
  });

  it("a challenge counts once and not for long", () => {
    const c = new PhoneChallenges(), a = c.issue(0), b = c.issue(0);
    const take = (nonce: string, now: number) => outcome(() => c.take(nonce, now));
    expect([take(a, 299_999), take(a, 299_999), take(b, 300_000), take("made up", 0)]).toEqual(["accepted", "attest-challenge", "attest-challenge", "attest-challenge"]);
    const first = c.issue(0);
    for (let i = 0; i < 16; i++) c.issue(0);
    expect(take(first, 0)).toBe("attest-challenge");
  });

  it("the texts and the seal are the same everywhere", () => {
    const { input: i, sealed, codeText, enrollText } = fixture, key = Buffer.from(sealed.phonePrivate, "base64"), host = generateDeviceKey();
    expect(phoneEnrollText(i.host, i.nonce, { id: i.id, name: i.name, publicKey: i.key })).toBe(enrollText);
    expect(phoneCodeText(i.host, i.nonce, i.name, i.key)).toBe(codeText);
    expect(codeAnswerText(codeText, sealed.key, sealed.box, sealed.expiresAt)).toBe(fixture.answerText);
    expect(openCode({ ...sealed, signature: sign(fixture.answerText, host.secretKey) }, codeText, key, host.publicKey)?.code).toBe(sealed.code);
    // This host's own answer: only for that key, that request and that expiry.
    const own = sealCode("135790", 7, codeText, i.key, (t) => sign(t, host.secretKey));
    expect(openCode(own, codeText, key, host.publicKey)).toEqual({ code: "135790", expiresAt: 7 });
    expect(openCode(own, enrollText, key, host.publicKey)).toBeNull();
    expect(openCode({ ...own, expiresAt: 8 }, codeText, key, host.publicKey)).toBeNull();
    expect(openCode(own, codeText, key, generateDeviceKey().publicKey)).toBeNull();
    expect(() => openCode(own, codeText, Buffer.alloc(32, 5), host.publicKey)).toThrow();
  });
});

describe.runIf(lan.length)("a phone on another network", () => {
  const hosts: TestHost[] = [];
  afterEach(async () => {
    while (hosts.length) await hosts.pop()!.stop();
  });

  async function host(name: string, apple: TestApple, over: TestHost["adoption"] = {}): Promise<TestHost & { notices: string[]; logged: string[] }> {
    const h = Object.assign(new TestHost(name), { notices: [] as string[], logged: [] as string[] });
    h.adoption = { announce: async () => ({ stop() {} }), interfaces: async () => lan, browseMs: 0, attest: (a, text, now) => checkAttestation(a, text, now, apple.rules), notify: (title, body) => void h.notices.push(`${title}: ${body}`), ...over };
    hosts.push(h);
    await h.start();
    h.config.update({ tailscaleURL: h.base });
    return h;
  }

  it("is set up, adopts and approves a join, with nobody at the PC", async () => {
    const apple = new TestApple(), phone = new Phone();
    const device = await host("desk-b", apple);
    const main = await host("desk-a", apple, { browse: async () => device.cluster?.settings.adoption.screen.places ?? [] });
    main.answer = "canceled";
    const { code } = await askForCode(device, apple);
    const set = await enrollFromAnywhere(main, phone, apple);
    expect([set.status, set.body.result]).toEqual([200, { message: "Phone can approve now.", approves: true }]);
    expect(main.kernel.approvers().map((a) => a.id)).toEqual([phone.id]);
    expect(main.notices).toHaveLength(1);

    expect((await main.request({ action: "cluster.find" })).body.result.message).toBe("Found 1 device.");
    const field = Object.values(await main.fields()).find((f) => String(f.key).startsWith("cluster.adopt."))!;
    const adopted = await main.request({ action: field.key, approval: approval(field.signed, phone, { code }) });
    expect(adopted.body.result?.message).toBe("desk-b joined.");
    await until(() => !!device.cluster.member.membership(), "adopted");

    const other = await host("desk-c", apple), join = await ask(other, main);
    const joined = await main.request({ action: join.action, approval: approval(join.field.signed, phone, { code: join.code }) });
    expect(joined.body.result?.message).toBe("desk-c joined.");
    expect(await join.done).toBe(0);
    expect(main.kernel.devices().map((d) => d.id).sort()).toEqual(["desk-a", "desk-b", "desk-c"]);
    expect([main.asked, device.asked]).toEqual([[], []]);
  });

  it("only one that proves itself skips the main device", async () => {
    const apple = new TestApple(), h = await host("desk-a", apple), phone = new Phone();
    const error = async (r: Promise<{ status: number; body: Json }>) => (await r).body.error;
    expect(await error(enrollFromAnywhere(h, phone, new TestApple()))).toMatch(/Apple didn't confirm/);
    expect(await error(enrollFromAnywhere(h, phone, apple, { change: { category: 3 } }))).toMatch(/Apple didn't confirm/);
    expect(await error(enrollFromAnywhere(h, phone, apple, { change: { category: null } }))).toMatch(/Update iOS/);
    expect(await error(enrollFromAnywhere(h, phone, apple, { signedBy: new Phone() }))).toMatch(/does not verify/);
    // The same challenge again, and a proof made for another device.
    const send = (attestation: unknown, signature = "") => error(h.request({ action: "cluster.enroll", attestation, approver: { id: phone.id, name: "Phone", publicKey: phone.publicKey, signature } }));
    const { nonce, host: key } = await challenge(h), who = { id: phone.id, name: "Phone", publicKey: phone.publicKey }, text = phoneEnrollText(key, nonce, who);
    expect(await send(new TestApple().make(text, nonce), phone.sign(text))).toMatch(/Apple didn't confirm/);
    expect(await send(apple.make(text, nonce), phone.sign(text))).toMatch(/too long/);
    const { nonce: second } = await challenge(h), other = phoneEnrollText(generateDeviceKey().publicKey, second, who);
    expect(await send(apple.make(other, second), phone.sign(other))).toMatch(/Apple didn't confirm/);
    expect(h.cluster.kernel()).toBeNull();

    await h.request({ action: "cluster.enroll", approver: who });
    expect(h.kernel.approvers()).toHaveLength(0);
    expect((await h.fields())[`cluster.waiting.${phone.id}`].value).toMatch(/^Unverified/);
    expect(await error(h.request({ action: `cluster.trust.${phone.id}` }))).toMatch(/Confirm this once/);
    expect((await enrollFromAnywhere(h, phone, apple)).body.result.approves).toBe(true);
  });

  it("only the first one ever skips the main device", async () => {
    const apple = new TestApple(), h = await host("desk-a", apple), phone = new Phone(), second = new Phone();
    await enrollFromAnywhere(h, phone, apple);
    expect((await enrollFromAnywhere(h, second, apple, { name: "Second" })).body.result).not.toHaveProperty("approves");
    expect((await h.fields())[`cluster.waiting.${second.id}`].value).toMatch(/^Asks to approve/);
    // Its ID is on that page; a client without the proof can't put its own key in its place.
    const thief = new Phone(), ask = (id: string, name: string, publicKey: string) => h.request({ action: "cluster.enroll", approver: { id, name, publicKey } });
    expect(await ask(second.id, "Second", thief.publicKey)).toMatchObject({ status: 409, body: { error: expect.stringMatching(/already waiting/) } });
    expect((await ask(second.id, "Second", second.publicKey)).status).toBe(200);
    expect((await h.fields())[`cluster.waiting.${second.id}`].value).toMatch(/^Asks to approve/);
    const revoke = (await h.fields())[`cluster.revoke.${phone.id}`];
    expect((await h.request({ action: revoke.key, approval: approval(revoke.signed, phone) })).status).toBe(200);
    expect((await enrollFromAnywhere(h, new Phone(), apple, { name: "Third" })).body.result).not.toHaveProperty("approves");
    expect(h.kernel.approvers()).toHaveLength(0);
    expect((await h.request({ action: `cluster.trust.${second.id}` }, { local: true })).status).toBe(200);
    expect(h.asked.at(-1)).toContain(fingerprint(second.publicKey));
    expect(h.asked.at(-1)).not.toContain("unverified");
    await ask(thief.id, "Other", thief.publicKey);
    expect((await h.request({ action: `cluster.trust.${thief.id}` }, { local: true })).status).toBe(200);
    expect(h.asked.at(-1)).toContain("the unverified device Other");
  });

  it("waits for the main device when there are already two devices", async () => {
    const apple = new TestApple(), a = await host("desk-a", apple), b = await host("desk-b", apple);
    await join2(b, a);
    expect((await enrollFromAnywhere(a, new Phone(), apple)).body.result).not.toHaveProperty("approves");
    expect(a.kernel.approvers()).toHaveLength(0);
  });

  it("gets the code away from the screen", async () => {
    const apple = new TestApple(), h = await host("desk-b", apple);
    h.answer = "canceled";
    expect((await h.fields())["cluster.adoptable.code"]).toMatchObject({ readOnly: true, signed: { kind: "code" } });
    expect((await h.request({ action: "cluster.adoptable.code", name: "Phone", key: new Phone().publicKey })).body.error).toMatch(/Use Cantrip on your iPhone/);
    expect((await askForCode(h, new TestApple())).status).toBe(403);
    expect((await askForCode(h, apple, { system: "macosx" })).status).toBe(403);
    const { screen } = h.cluster.settings.adoption;
    expect(screen.state.kind).toBe("off");

    const { code } = await askForCode(h, apple);
    expect(code).toMatch(/^\d{6}$/);
    expect(screen.state).toMatchObject({ kind: "ready", code });
    expect([h.asked, h.screen.kind]).toEqual([[], "off"]);
    expect(h.notices[0]).toMatch(/^Code sent to Phone/);
    expect((await h.fields())["cluster.adoptable.state"].value).toMatch(/^Ready to adopt · code sent to Phone/);
    expect((await enrollFromAnywhere(h, new Phone(), apple)).body.error).toMatch(/Stop that first/);
    // This PC's own window still asks before it shows the code.
    expect((await h.request({ action: "cluster.adoptable.show" }, { local: true })).status).toBe(403);
    expect(h.screen.kind).toBe("off");
    h.answer = "verified";
    expect((await h.request({ action: "cluster.adoptable.show" }, { local: true })).status).toBe(200);
    expect(h.screen).toMatchObject({ kind: "ready", code });
    await h.request({ action: "cluster.adoptable.off" }, { local: true });
    expect(await h.fields()).not.toHaveProperty(["cluster.adoptable.code"]);
    expect((await askForCode(h, apple)).body.error).toMatch(/turned off/);
  });

  it("the code never reaches the log, an agent or a capture", async () => {
    const apple = new TestApple(), h = await host("desk-b", apple);
    await challenge(h); // Loads the cluster side.
    const own = h.cluster.settings as unknown as { adoption: { d: { log?: (l: string) => void }; screen: { d: { log?: (l: string) => void } } } };
    own.adoption.d.log = own.adoption.screen.d.log = (l) => void h.logged.push(l);
    const { code, body } = await askForCode(h, apple);
    const holds = (text: string) => new RegExp(`(?<![0-9])${code}(?![0-9])`).test(text);
    expect(holds(`the code is ${code}.`)).toBe(true);
    expect(h.logged).toContain("cluster: sent the adoption code to Phone");
    expect(holds(h.logged.join("\n"))).toBe(false);
    for (const local of [true, false]) {
      const text = JSON.stringify((await h.request(null, { local })).body);
      expect(text).toContain("Ready to adopt");
      expect(holds(text)).toBe(false);
    }
    expect(holds(JSON.stringify(body))).toBe(false);
    expect(holds(h.notices.join("\n"))).toBe(false);
    // No window opened, and the one that can show the code is kept out of every capture.
    expect(h.screen.kind).toBe("off");
    const main = readFileSync(join(__dirname, "../src/main/main.ts"), "utf8");
    expect(main.slice(main.indexOf("function showAdoption"), main.indexOf("window.show();", main.indexOf("function showAdoption")))).toContain("window.setContentProtection(true)");
  });

  it("an offer stops from anywhere, and by itself after 15 minutes", async () => {
    const apple = new TestApple(), h = await host("desk-b", apple);
    await askForCode(h, apple);
    expect(await h.fields()).toHaveProperty(["cluster.adoptable.stop"]);
    expect((await h.request({ action: "cluster.adoptable.stop" })).status).toBe(200);
    const { screen } = h.cluster.settings.adoption;
    expect([screen.state.kind, screen.places]).toEqual(["off", []]);
    expect(await h.fields()).not.toHaveProperty(["cluster.adoptable.state"]);

    let later = 0;
    const deps = (screen as unknown as { d: { now(): number } }).d, now = deps.now;
    deps.now = () => now() + later;
    await askForCode(h, apple);
    later = OFFERS_FOR_MS - 60_000;
    screen.tick();
    expect(screen.state.kind).toBe("ready");
    later = OFFERS_FOR_MS;
    screen.tick();
    expect([screen.state.kind, screen.places, screen.publicKey]).toEqual(["off", [], null]);
  });
});
