// Settings in a cluster on the Windows host (design sections 10.2-10.5 and 19), over real HTTP between
// two throwaway hosts: scopes, the one-tap approval here and from a paired phone with every refusal,
// signed settings, the migration, `?device=`, the bundles, Credential Manager and Windows Hello.
// ClusterSettingsXCTests is the macOS host's twin.
import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it, onTestFinished } from "vitest";
import { HostBundles, isSafePath, looksSecret, passesCredential, type Managed } from "../src/main/host/cluster/bundles";
import { cryptoReady, generateDeviceKey, sign } from "../src/main/host/cluster/crypto";
import { credentialKeyStore, encodedCommand, fileKeyStore, loadOrCreate, powershellPath, type CredentialHelper } from "../src/main/host/cluster/keyStore";
import { clusterPaths, hostKeyStore } from "../src/main/host/cluster/clusterCli";
import { isSignedSetting } from "../src/main/host/cluster/kernel";
import { joinUntilAnswered, waitForAnswer } from "../src/main/host/cluster/memberMain";
import { HELLO_SCRIPT, presenceFrom } from "../src/main/host/cluster/ownerPresence";
import { settingText } from "../src/main/host/cluster/protocol";
import { SCOPES, scopeOf } from "../src/main/host/cluster/scopes";
import { HostMCPStore, HostSkillsStore } from "../src/main/host/hostExtras";
import { AgentPolicyStore } from "../src/main/host/policyAndHooks";
import { approval, ask, enroll, fieldsOf, join2, Phone, synced, TestHost, until, type Json } from "./clusterHosts";

const hosts: TestHost[] = [];
const dirs: string[] = [];
let a: TestHost;
let b: TestHost;

function temp(): string {
  const dir = mkdtempSync(join(tmpdir(), "cantrip-cluster-files-"));
  dirs.push(dir);
  return dir;
}

beforeEach(async () => {
  await cryptoReady();
  a = new TestHost("desk-a");
  b = new TestHost("desk-b");
  hosts.push(a, b);
  await a.start();
  await b.start();
});
afterEach(async () => {
  await Promise.all(hosts.splice(0).map((h) => h.stop()));
  for (const d of dirs.splice(0)) rmSync(d, { recursive: true, force: true });
});

const post = (body: Json, local = false) => a.request(body, { local });
const revision = async () => (await a.request(null)).body.revision as string;

describe("scopes", () => {
  it("every manifest key has exactly one scope, and labels appear only in a cluster", async () => {
    const all = Object.values(SCOPES).flat();
    expect(new Set(all).size).toBe(all.length);
    // The buttons that add a device set nothing, so they have no scope (design 19.4). By name: a new one has to be added here.
    const buttons = ["cluster.find", "cluster.adoptable.show", "cluster.adoptable.off", "cluster.adoptable.code"];
    const missing = (fields: Record<string, Json>) => Object.keys(fields).filter((k) => !scopeOf(k) && !(buttons.includes(k) && fields[k].type === "action"));
    for (const local of [true, false]) expect(missing(await a.fields(local))).toEqual([]);
    expect(missing({ ...(await a.fields()), brandNewSetting: {}, "cluster.brandNew": { type: "action" } })).toEqual(["brandNewSetting", "cluster.brandNew"]); // control
    for (const key of SCOPES.clusterSigned) expect(isSignedSetting(key)).toBe(true);
    expect(JSON.stringify((await a.request(null)).body)).not.toContain("scope");
    await join2(b, a);
    const here = (await a.request(null)).body;
    expect(here.cluster).toMatchObject({ device: "desk-a", coordinator: "desk-a" });
    expect(here.pages.find((p: Json) => p.id === "macs").title).toBe("Devices");
    const fields = fieldsOf(here);
    expect(fields.backend.scope).toBe("cluster");
    expect(fields.memoryDir.scope).toBe("pinned");
    // The member shows cluster values and where they are changed.
    const there = await b.fields(true);
    expect(there.backend).toMatchObject({ readOnly: true, readOnlyReason: "Change this on desk-a. It applies to all devices." });
    expect(there.hostName.readOnly).toBeUndefined();
  });
});

describe("one-tap approval", () => {
  it("one command and one confirmation here join a full member", async () => {
    await join2(b, a);
    expect(a.asked).toEqual(["Let desk-b join your cluster"]);
    expect(a.kernel.devices().map((d) => [d.id, d.tier])).toEqual([["desk-a", "member"], ["desk-b", "member"]]);
    const io = b.cliIO();
    expect(await b.cli(["status"], io)).toBe(0);
    expect(io.lines.join("\n")).toContain("desk-a");
    // It can't join twice or coordinate another cluster.
    expect(await b.cli(["join", a.base], b.cliIO())).toBe(1);
  });

  it("without Windows Hello, or when it is cancelled, nothing is signed", async () => {
    const r = await ask(b, a);
    for (const answer of ["canceled", "unavailable"] as const) {
      a.answer = answer;
      expect((await post({ action: r.action, approval: { code: r.code } }, true)).status).toBe(403);
    }
    expect(a.kernel.devices()).toHaveLength(1);
    a.answer = "verified";
    expect((await post({ action: r.action, approval: { code: r.code } }, true)).status).toBe(200);
    expect(await r.done).toBe(0);
  });

  it("a paired phone approves with one signature; every refusal has this accepted twin", async () => {
    let r = await ask(b, a);
    expect(r.field).toMatchObject({ readOnly: true, signed: { kind: "join", needsCode: true } });
    const phone = await enroll(a);
    const send = (value: Json | undefined, action = r.action) => post({ action, ...(value ? { approval: value } : {}) });
    const { signed } = r.field;
    expect((await send(undefined)).status, "no approval").toBe(403);
    expect((await send(approval(signed, new Phone(), { code: r.code }))).status, "a phone nobody enrolled").toBe(403);
    expect((await send({ ...approval(signed, new Phone(), { code: r.code }), signerId: phone.id })).status, "forged").toBe(403);
    expect((await send(approval(signed, phone, { code: r.code, roles: ["coordinator", "runner"] }))).status, "widened").toBe(403);
    expect((await send(approval({ ...signed, publicKey: generateDeviceKey().publicKey }, phone, { code: r.code }))).status, "another key").toBe(403);
    expect((await send(approval(signed, phone, { code: r.code === "000000" ? "111111" : "000000" }))).status, "wrong code").toBe(403);
    expect(a.kernel.devices()).toHaveLength(1);

    const good = approval(signed, phone, { code: r.code });
    expect((await send(good)).status, "the accepted twin").toBe(200);
    expect(await r.done).toBe(0);
    expect(a.asked.filter((t) => t.includes("join"))).toEqual([]);
    expect((await send(good)).status, "replayed").toBe(410);

    // Removed from the phone: the key stops working and is erased.
    const removal = (await a.fields())["cluster.remove.desk-b"].signed;
    expect((await post({ action: "cluster.remove.desk-b" })).status).toBe(403);
    expect((await post({ action: "cluster.remove.desk-b", approval: approval(removal, phone) })).status).toBe(200);
    await until(async () => (await b.cluster.member.beat()) === "not-member", "the removal reaching the member");
    expect(b.keyStore.load()).toBeNull();
    expect((await b.request(null)).body.cluster).toBeUndefined();

    // A revoked phone approves nothing.
    r = await ask(b, a);
    expect((await post({ action: `cluster.revoke.${phone.id}` }, true)).status).toBe(200);
    expect((await send(approval(r.field.signed, phone, { code: r.code }), r.action)).status, "revoked").toBe(403);
    expect((await post({ action: r.action.replace("approve", "refuse") }, true)).status).toBe(200);
    expect(await r.done, "a refusal ends the wait").toBe(1);
  });

  it("only this PC's own window can let a phone approve", async () => {
    await ask(b, a);
    const phone = new Phone();
    await post({ action: "cluster.enroll", approver: { id: phone.id, name: "Phone", publicKey: phone.publicKey } });
    expect((await post({ action: `cluster.trust.${phone.id}` })).status).toBe(403);
    a.answer = "canceled";
    expect((await post({ action: `cluster.trust.${phone.id}` }, true)).status).toBe(403);
    expect(a.kernel.approvers()).toHaveLength(0);
    a.answer = "verified";
    expect((await post({ action: `cluster.trust.${phone.id}` }, true)).status).toBe(200);
    expect(a.kernel.approvers()).toHaveLength(1);
  });

  it("agents, hooks and a shell without a terminal can't join, leave or approve", async () => {
    for (const over of [{ env: { CANTRIP_TAB_ID: "x" } }, { env: { CLAUDECODE: "1" } }, { stdinIsTTY: false }]) {
      const io = b.cliIO(over);
      expect(await b.cli(["join", a.base], io)).toBe(2);
      expect(io.errors.join()).toContain("Refused");
    }
    expect(a.cluster?.kernel() ?? null).toBeNull();
    await join2(b, a);
    expect(await b.cli(["leave"], b.cliIO({ env: { CANTRIP_HOOK: "1" } }))).toBe(2);
    expect(b.cluster.member.membership()).not.toBeNull();
    expect(await b.cli(["leave"], b.cliIO())).toBe(0);
    expect(b.keyStore.load()).toBeNull();
    expect((await b.request(null)).body.cluster).toBeUndefined();
  });
});

describe("shared settings", () => {
  it("an ordinary change reaches the member; a stale revision gets 409; pinned and device values stay", async () => {
    await join2(b, a);
    const before = await revision();
    expect((await post({ revision: before, changes: { codexModel: "example-model" } })).status).toBe(200);
    await synced(b);
    expect(b.config.current.codexModel).toBe("example-model");
    const stale = await post({ revision: before, changes: { codexModel: "other" } });
    expect(stale.status).toBe(409);
    expect(stale.body.settings.revision).toBe(await revision());
    const rows = Object.keys(a.kernel.clusterSettings());
    for (const key of ["memoryDir", "claudePath", "localAPIKey", "hostName"]) expect(rows.filter((r) => r.includes(key))).toEqual([]);
    // On the member it is refused in Settings and in the CLI, and put back when changed around both.
    const own = (await b.request(null)).body.revision;
    expect((await b.request({ revision: own, changes: { codexModel: "mine" } }, { local: true })).status).toBe(422);
    expect((await b.pipe("config", "set", "codexModel", "mine")).ok).toBe(false);
    expect((await b.pipe("config", "set", "keepRunningInBackground", "false")).ok).toBe(true);
    b.config.update({ codexModel: "mine" });
    expect(b.config.current.codexModel).toBe("example-model");
  });

  it("a permission change needs an approval for exactly that value", async () => {
    await join2(b, a);
    const phone = await enroll(a);
    const signed = (await a.fields()).allowActions.signed;
    const change = async (value?: Json, at?: string) => (await post({ revision: at ?? (await revision()), changes: { allowActions: true }, ...(value ? { approvals: { allowActions: value } } : {}) })).status;
    expect(await change()).toBe(403);
    expect(await change(approval(signed, phone, { value: "b:false" }))).toBe(403);
    expect(await change(approval(signed, new Phone(), { value: "b:true" }))).toBe(403);
    expect(await change(approval(signed, phone, { value: "b:true" }), "old")).toBe(409);
    expect(a.config.current.allowActions).toBe(false);
    expect(await change(approval(signed, phone, { value: "b:true" }))).toBe(200);
    expect(a.config.current.allowActions).toBe(true);
    await synced(b);
    expect(b.config.current.allowActions).toBe(true);
    a.config.update({ allowActions: false });
    expect(a.config.current.allowActions, "changed around Settings: put back").toBe(true);
  });

  it("a member refuses unsigned, forged and replayed settings from a coordinator that lies", async () => {
    await join2(b, a);
    const member = b.cluster.member;
    member.stop();
    const at = member.state.settingsRevision;
    const real = (member as unknown as { http: typeof fetch }).http;
    const deliver = async (row: Json, approvers: Json[] = []) => {
      (member as unknown as { http: unknown }).http = async (url: string, init: RequestInit) => {
        const res = await real(url, init);
        const json = (await res.json()) as Json;
        return { status: res.status, json: async () => (url.endsWith("/heartbeat") ? { ...json, settings: [row], settingsRevision: at, approvers } : json) };
      };
      await until(async () => (await member.beat()) === "ok", "a heartbeat");
      return b.config.current.allowActions;
    };
    const row = (revisionNumber: number, signerId: string | null, signer?: (t: string) => string): Json => ({ key: "allowActions", value: "b:true", revision: revisionNumber, signerId, signature: signer?.(settingText("allowActions", "b:true", revisionNumber, signerId ?? "")) ?? null });
    const owner = a.keyStore.load()!;
    const phone = new Phone();
    expect(await deliver(row(at + 5, null)), "unsigned").toBe(false);
    expect(await deliver(row(at + 5, "desk-a", (t) => sign(t, generateDeviceKey().secretKey))), "forged").toBe(false);
    expect(await deliver(row(at + 5, phone.id, phone.sign), [{ id: phone.id, name: "Phone", publicKey: phone.publicKey, nonce: "n", signerId: "desk-a", signature: phone.sign("x") }]), "a phone nobody enrolled").toBe(false);
    expect(await deliver(row(0, "desk-a", (t) => sign(t, owner.secretKey))), "an old signed value").toBe(false);
    expect(member.state.steps.allowActions[0]).toContain("refused");
    expect(await deliver(row(at + 5, "desk-a", (t) => sign(t, owner.secretKey))), "the accepted twin").toBe(true);
  });
});

describe("another device's settings", () => {
  it("are read and changed through its heartbeat, and nothing is kept when it doesn't answer", async () => {
    await join2(b, a);
    const beats = setInterval(() => void b?.cluster.member.beat(), 10); // instead of one every 2 seconds
    onTestFinished(() => clearInterval(beats));
    const got = await a.request(null, { device: "desk-b" });
    expect(got.body).toMatchObject({ device: "desk-b", mac: "desk-b", local: false });
    const fields = fieldsOf(got.body);
    expect(fields.backend).toBeUndefined();
    expect(fields.memoryDir).toMatchObject({ type: "info", value: "On" });
    for (const key of ["remoteAccessEnabled", "claudePath"]) expect(fields[key].readOnly, key).toBe(true);
    expect((await a.request(null, { device: "nobody" })).status).toBe(404);
    expect((await a.request({ revision: "old", changes: { hostName: "x" } }, { device: "desk-b" })).status).toBe(409);
    const changed = await a.request({ revision: got.body.revision, changes: { hostName: "Desk B" } }, { device: "desk-b" });
    expect(changed.status).toBe(200);
    expect(b.config.current.hostName).toBe("Desk B");
    // A status line that moves by itself (Tailscale is looked up after the start) doesn't refuse an edit; a changed value does.
    const old = (await a.request(null, { device: "desk-b" })).body.revision;
    b.server.listenerStatus = ((real) => () => ({ ...real(), loopbackPort: 1 }))(b.server.listenerStatus.bind(b.server));
    await until(async () => (await a.request(null, { device: "desk-b" })).body.revision !== old, "the moved status line");
    expect((await a.request({ revision: old, changes: { hostName: "Desk B2" } }, { device: "desk-b" })).status).toBe(200);
    const stale = await a.request({ revision: old, changes: { hostName: "Desk B" } }, { device: "desk-b" });
    expect(stale.status, "a changed value").toBe(409);
    expect(stale.body.settings.device, "with that device's settings, not this one's").toBe("desk-b");
    const renamed = (await a.request(null, { device: "desk-b" })).body.revision;
    expect((await a.request({ revision: renamed, changes: { hostName: "Desk B" } }, { device: "desk-b" })).status).toBe(200);
    for (const changes of [{ allowActions: true }, { memoryDir: "C:\\x" }, { claudePath: "C:\\x.exe" }, { remoteAccessEnabled: true }]) {
      const at = (await a.request(null, { device: "desk-b" })).body.revision;
      expect((await a.request({ revision: at, changes }, { device: "desk-b" })).status, JSON.stringify(changes)).toBe(422);
    }
    clearInterval(beats);
    b.cluster.member.stop();
    (a.cluster.settings as unknown as { d: { commandMs: number } }).d.commandMs = 50;
    const at = (await a.request(null, { device: "desk-b" })).body.revision;
    const late = await a.request({ revision: at, changes: { hostName: "Late" } }, { device: "desk-b" });
    expect(late.status).toBe(504);
    expect(late.body.error).toContain("nothing changed");
    await synced(b);
    expect(b.config.current.hostName).toBe("Desk B");
  });
});

describe("what joining brings over", () => {
  it("keeps gate offload off and credentials, private names and private servers at home", async () => {
    const c = new TestHost("desk-c");
    hosts.push(c);
    const canary = "canary-4f1d9c2b7a";
    const workers = JSON.stringify({ version: 1, workers: [{ id: "one", transport: "ssh", sshTarget: "one", os: "macos", arch: "arm64", maxSlots: 2, capabilities: [], gateOffload: { enabled: false, protectedProcesses: ["bench"] } }] });
    const server = (name: string, over: Json = {}) => ({ name, remote: false, oauth: false, relayed: false, enabled: true, disabledBackends: [], command: process.execPath, args: ["--version"], ...over });
    c.seed({
      "workers.json": workers,
      "mcp-servers.json": { version: 1, revision: "r", servers: [server("notes"), server("missing", { command: "example-missing-tool" }), server("keyed", { hasCredentials: true }), server("inline", { args: ["--api-key", canary] }), server("personal")] },
      "skills/greeting/SKILL.md": "---\nname: greeting\ndescription: Says hello\n---\nHello",
      "skills/greeting/scripts/hi.txt": "hello\n",
      "skills/leaky/SKILL.md": `---\nname: leaky\n---\napi_key=${canary}`,
    });
    await c.start();
    await join2(b, c);
    expect(c.asked).toEqual(["Let desk-b join your cluster"]);
    expect((c.kernel.attachedWorkers()[0].deviceSettings as Json).gateOffload).toMatchObject({ enabled: false, protectedProcesses: ["bench"] });
    expect(readFileSync(c.workersFile, "utf8")).toBe(workers);
    const mcp = new HostMCPStore(b.dir).definitions().map((s) => s.name);
    expect(mcp).toEqual(["notes"]);
    const steps = b.cluster.member.state.steps["mcp.servers"].join("\n");
    expect(steps).toContain("missing isn't installed here");
    expect(steps).toContain("keyed needs its credential");
    expect(readFileSync(join(b.dir, "skills", "greeting", "scripts", "hi.txt"), "utf8")).toBe("hello\n");
    expect(existsSync(join(b.dir, "skills", "leaky"))).toBe(false);
    const holds = (folder: string) => readdirSync(folder, { withFileTypes: true }).filter((e) => e.isFile()).some((e) => readFileSync(join(folder, e.name)).includes(canary));
    expect(holds(join(c.dir, "cluster")) || holds(join(b.dir, "cluster"))).toBe(false);
    expect(holds(c.dir), "control: the scan finds it where it is").toBe(true);
  });

  it("never replaces this PC's own servers or skills, or writes outside a skill", () => {
    const dir = temp();
    mkdirSync(join(dir, "skills", "mine"), { recursive: true });
    writeFileSync(join(dir, "skills", "mine", "SKILL.md"), "own");
    writeFileSync(join(dir, "mcp-servers.json"), JSON.stringify({ servers: [{ name: "notes", command: "own", args: [], remote: false, oauth: false, relayed: false, enabled: true, disabledBackends: [] }] }));
    const policy = new AgentPolicyStore(join(dir, "policy.json"));
    const bundles = new HostBundles(policy, new HostMCPStore(dir), new HostSkillsStore(dir, []), () => true);
    const managed: Managed = { servers: [], skills: [] };
    bundles.apply("mcp.servers", JSON.stringify({ notes: { command: "theirs" }, extra: { command: "tool" } }), managed);
    expect(new HostMCPStore(dir).definitions().map((s) => [s.name, s.command])).toEqual([["notes", "own"], ["extra", "tool"]]);
    bundles.apply("mcp.servers", "{}", managed);
    expect(new HostMCPStore(dir).definitions().map((s) => s.name)).toEqual(["notes"]);
    bundles.apply("skills.library", JSON.stringify({ mine: { "SKILL.md": { text: "theirs" } } }), managed);
    expect(readFileSync(join(dir, "skills", "mine", "SKILL.md"), "utf8")).toBe("own");
    for (const path of ["../evil", "/etc/evil", "C:\\evil", "a/../../evil", ".git/hooks/x", "a//b", "con", "a:b", "x."]) {
      expect(isSafePath(path), path).toBe(false);
      expect(() => bundles.apply("skills.library", JSON.stringify({ bad: { "SKILL.md": { text: "x" }, [path]: { text: "x" } } }), managed), path).toThrow(/unsafe/);
    }
    expect(isSafePath("scripts/hi.txt")).toBe(true);
    // A Mac's policy can't be expressed here: this PC keeps its own rules and says so.
    const own = policy.current;
    expect(bundles.apply("agentPolicy", JSON.stringify({ enabled: false, rules: [] }), managed)[0]).toContain("keeps its own rules");
    expect(policy.current).toEqual(own);
    expect(passesCredential(["--token=x"]) && passesCredential(["--api-key", "x"]) && !passesCredential(["--key-path=x", "--fast"])).toBe(true);
    expect(looksSecret(`ghp_${"a".repeat(36)}`) && !looksSecret("npx example-server")).toBe(true);
  });
});

describe("this PC's key and its owner", () => {
  /** Credential Manager as a dictionary; what it was asked, without the values. */
  function manager(over: Partial<{ keeps: boolean }> = {}) {
    const items = new Map<string, string>();
    const helper: CredentialHelper = (r) => {
      if (r.op === "write" && over.keeps !== false) items.set(r.target, r.value!);
      if (r.op === "delete") items.delete(r.target);
      return r.op === "read" ? (items.get(r.target) ?? null) : "";
    };
    return { items, helper };
  }

  it("goes into Credential Manager; an older key file moves in and is deleted only after a read-back", () => {
    const file = join(temp(), "device-key.json");
    const key = generateDeviceKey();
    fileKeyStore(file).save(key);
    const broken = credentialKeyStore(file, manager({ keeps: false }).helper);
    expect(() => broken.load()).toThrow(/didn't keep/);
    expect(existsSync(file), "kept when the store loses it").toBe(true);
    const { items, helper } = manager();
    const store = credentialKeyStore(file, helper);
    expect(store.load()).toEqual(key);
    expect(existsSync(file)).toBe(false);
    expect(items.size).toBe(1);
    expect(loadOrCreate(store)).toEqual(key);
    store.delete();
    expect(items.size).toBe(0);
    expect(store.load()).toBeNull();
    loadOrCreate(store);
    expect(existsSync(file), "a new key never touches a file").toBe(false);
  });

  it("a real PC uses Credential Manager, one entry per data folder; other systems use a private file", () => {
    const paths = clusterPaths(temp(), "");
    const other = hostKeyStore(paths, "linux");
    other.save(generateDeviceKey());
    expect(existsSync(paths.key)).toBe(true);
    expect(hostKeyStore.toString()).toContain("credentialKeyStore");
  });

  it.runIf(process.platform === "win32")("keeps and erases a key in the real Credential Manager", () => {
    const store = credentialKeyStore(join(temp(), "none.json"), undefined, `Cantrip Cluster/test-${process.pid}`);
    try {
      const key = generateDeviceKey();
      store.save(key);
      expect(store.load()).toEqual(key);
    } finally {
      store.delete();
    }
    expect(store.load()).toBeNull();
  }, 120_000);

  // A CI runner has no face, fingerprint or PIN, so the script must run to its end and say so. Never on a
  // person's PC, where it would ask them.
  it.runIf(process.platform === "win32" && !!process.env.CI)("the Windows Hello script runs and reports that nobody can confirm", () => {
    const r = spawnSync(powershellPath(), ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-EncodedCommand", encodedCommand(HELLO_SCRIPT)], { input: "test", encoding: "utf8", timeout: 100_000 });
    expect([r.status, r.stdout.trim(), r.stderr.slice(0, 2000)]).toEqual([0, "unavailable", expect.any(String)]);
  }, 120_000);

  it("only an exact yes from Windows Hello counts", () => {
    expect(presenceFrom("verified\r\n", false)).toBe("verified");
    expect(presenceFrom("canceled", false)).toBe("canceled");
    for (const [output, failed] of [["verified", true], ["", false], ["Verified maybe", false], ["unavailable", false]] as const) expect(presenceFrom(output, failed)).toBe("unavailable");
  });
});

it("a Linux member asks again when a request expires or the coordinator is away, and stops at a refusal", async () => {
  const answers = ["expired", "throw", "throw", "admitted"];
  const waits: number[] = [];
  const next = async () => {
    const x = answers.shift()!;
    if (x === "throw") throw new Error("offline");
    return x;
  };
  expect(await joinUntilAnswered(next, async (ms) => void waits.push(ms), () => undefined)).toBe(true);
  expect(waits).toEqual([15_000, 15_000, 30_000]);
  answers.push("refused", "admitted");
  expect(await joinUntilAnswered(next, async () => undefined, () => undefined)).toBe(false);
});

it("a Linux member stops waiting on a request that is past its lifetime, though the coordinator still says pending", async () => {
  let now = 0;
  let polls = 0;
  const wait = async (ms: number) => void (now += ms);
  const pending = async () => {
    if (++polls > 1000) throw new Error("still waiting on a request nobody can see");
    return "pending";
  };
  const wedged = waitForAnswer(async () => pending().catch(() => "never stopped"), wait, () => now);
  expect(await wedged).toBe("expired");
  expect(now).toBeGreaterThan(5 * 60_000);
  expect(now).toBeLessThan(5 * 60_000 + 10_000);

  // An answer just before the end counts, and so does one given while the coordinator was out of reach at the end.
  for (const [until, answer] of [[4 * 60_000, "pending"], [7 * 60_000, "away"]] as const) {
    now = 0;
    const poll = async () => {
      if (now >= until) return "admitted";
      if (answer === "away") throw new Error("offline");
      return "pending";
    };
    expect(await waitForAnswer(poll, wait, () => now)).toBe("admitted");
  }
});
