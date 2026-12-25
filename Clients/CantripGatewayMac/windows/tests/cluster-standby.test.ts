// Changing the coordinator: signed grants, a promotion on the standby's copy, and who follows it. Writes
// Tests/Fixtures/cluster/standby.json with CANTRIP_WRITE_CLUSTER_FIXTURES=1; ClusterStandbyXCTests does the same steps
// with the macOS kernel and must end with the same rows.
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { beforeAll, describe, expect, it } from "vitest";
import { cryptoReady, generateDeviceKey, sign } from "../src/main/host/cluster/crypto";
import { ClusterKernel } from "../src/main/host/cluster/kernel";
import { applyCopy, contentDigest, copied, isLogging, kernelCopy, setLogging } from "../src/main/host/cluster/kernelLog";
import { approverText, settingText } from "../src/main/host/cluster/protocol";
import * as standby from "../src/main/host/cluster/standby";
import { ClusterTrust } from "../src/main/host/cluster/trust";

const FIXTURE = join(__dirname, "..", "..", "..", "..", "Tests", "Fixtures", "cluster", "standby.json");
const key = (n: number) => generateDeviceKey(Buffer.alloc(32, n));
const NOW = 1_000_000;

function add(k: ClusterKernel, id: string, n: number, tier = "member"): void {
  k.db
    .prepare("INSERT INTO devices (id, name, public_key, tier, roles, state, owner, capabilities, probe, signins, protocol, joined_at, last_seen) VALUES (?,?,?,?,'[\"executor\"]','ready',0,'[]','{}','{}',1,2,2)")
    .run(id, id, key(n).publicKey, tier);
}

function grant(k: ClusterKernel, id: string, by: number, signerId = "desk-a", roles: standby.RoleGrant["roles"] = ["coordinator", "runner"]): standby.RoleGrant {
  const g = standby.grantFor(k, id, roles, signerId);
  return { ...g, signature: sign(standby.roleGrantText(g, k.clusterId!), key(by).secretKey) };
}

/** desk-a (1) coordinates, desk-b (2) may, desk-c (3) runs things; an owner's phone may approve. */
function pair(): { a: ClusterKernel; b: ClusterKernel } {
  const a = ClusterKernel.open(":memory:");
  a.found({ clusterName: "f", device: { id: "desk-a", name: "Desk A", publicKey: key(1).publicKey, tier: "member", capabilities: ["macos"], probe: {}, signins: {} } }, 1);
  a.setMeta("cluster_id", "cluster-1");
  add(a, "desk-b", 2);
  add(a, "desk-c", 3);
  standby.grantRoles(a, grant(a, "desk-b", 1));
  const phone = { id: "client:phone-0001", name: "Phone", publicKey: key(9).publicKey, nonce: "n-1", signerId: "desk-a" };
  a.db.prepare("INSERT INTO approvers (id, name, public_key, nonce, signer, signature, created_at) VALUES (?,?,?,?,?,?,1)").run(phone.id, phone.name, phone.publicKey, phone.nonce, phone.signerId, sign(approverText(phone), key(1).secretKey));
  a.setClusterSetting("mcp.shared", "abc", 0, { signerId: "desk-a", signature: sign(settingText("mcp.shared", "abc", 1, "desk-a"), key(1).secretKey) });
  a.setClusterSetting("theme", "dark", 1);
  standby.setStandby(a, "desk-b");
  expect(isLogging(a)).toBe(false);
  setLogging(a, true);
  const b = ClusterKernel.open(":memory:");
  applyCopy(b, JSON.parse(JSON.stringify(kernelCopy(a, copied(b)))));
  return { a, b };
}

const me = () => ({ id: "desk-b", publicKey: key(2).publicKey });
const signAs = (n: number) => (text: string) => sign(text, key(n).secretKey);
function promotion(b: ClusterKernel, by = 2, signerId = "desk-b", knows?: Parameters<typeof standby.promotionFor>[4], change: Partial<standby.Promotion> = {}): standby.Promotion {
  const p = { ...standby.promotionFor(b, "desk-b", signerId, NOW, knows), ...change };
  return { ...p, signature: sign(standby.promotionText(p), key(by).secretKey) };
}
const asked = (b: ClusterKernel, extra: Partial<Parameters<typeof standby.claimRefusal>[1]> = {}) => ({
  clusterId: "cluster-1",
  nonce: "q",
  rank: { epoch: 1, holder: "desk-a" },
  trusted: { "desk-a": key(1).publicKey },
  revoked: [],
  ...extra,
});

describe("standby", () => {
  beforeAll(cryptoReady);

  it("ends with the same rows as the macOS host", () => {
    const { a, b } = pair();
    const copy = kernelCopy(a, null)!;
    copy.log = "log-1";
    const c = ClusterKernel.open(":memory:");
    applyCopy(c, copy);
    // The phone knows desk-c was removed; the copy missed it.
    const p = promotion(b, 9, "client:phone-0001", { epoch: 7, revoked: [{ deviceId: "desk-c", publicKey: key(3).publicKey }] }, { nonce: "fixed" });
    standby.promote(c, p, me(), NOW, signAs(2));
    const claim = standby.leaderClaim(c, "q", signAs(2));
    c.db.exec("DELETE FROM meta WHERE key IN ('chain', 'since')");
    const made = { copy, promotion: p, claim, now: NOW, digest: contentDigest(c) };
    if (process.env.CANTRIP_WRITE_CLUSTER_FIXTURES === "1") writeFileSync(FIXTURE, JSON.stringify(made, null, 1) + "\n");
    expect(JSON.parse(readFileSync(FIXTURE, "utf8"))).toEqual(JSON.parse(JSON.stringify(made)));
  });

  it("a promoted standby has everything signed again, and a missed removal", () => {
    const { b } = pair();
    const before = copied(b);
    standby.promote(b, promotion(b, 9, "client:phone-0001", { epoch: 7, revoked: [{ deviceId: "desk-c", publicKey: key(3).publicKey }] }), me(), NOW, signAs(2));
    expect([b.coordinatorId, standby.coordinatorEpoch(b), b.epoch, standby.standbyId(b)]).toEqual(["desk-b", 2, 8, "desk-a"]);
    expect(b.device("desk-c")?.state).toBe("removed");
    expect(b.isKeyRevoked(key(3).publicKey)).toBe(true);
    const claim = standby.leaderClaim(b, "q", signAs(2));
    expect(claim.since).toEqual(before);
    expect(standby.claimRefusal(claim, asked(b))).toBeNull();
    // A device that trusts only the new coordinator accepts the phone and the signed setting.
    const trust = new ClusterTrust("desk-b", key(2).publicKey, b.approvers(), b.revokedKeys());
    expect(b.settingRows().map((r) => trust.refusal(r, 0))).toEqual([null, null]);
    expect(b.approvers()).toHaveLength(1);
    // And back again: a device that slept through both follows the way there.
    setLogging(b, true);
    const a2 = ClusterKernel.open(":memory:");
    applyCopy(a2, kernelCopy(b, null)!);
    const p = standby.promotionFor(a2, "desk-a", "desk-a", NOW);
    standby.promote(a2, { ...p, signature: signAs(1)(standby.promotionText(p)) }, { id: "desk-a", publicKey: key(1).publicKey }, NOW, signAs(1));
    const again = standby.leaderClaim(a2, "q", signAs(1));
    expect(standby.claimRefusal(again, asked(b, { rank: { epoch: 2, holder: "desk-b" }, trusted: { "desk-b": key(2).publicKey } }))).toBeNull();
    expect(standby.claimRefusal(claim, asked(b, { rank: standby.rankOf(a2) }))).toBe("a newer coordinator is known");
  });

  it("refuses every other promotion and changes nothing", () => {
    const { b } = pair();
    const before = contentDigest(b);
    const no = (p: standby.Promotion, code: string, now = NOW) => {
      let got = "none";
      try {
        standby.promote(b, p, me(), now, signAs(2));
      } catch (e) {
        got = (e as { code: string }).code;
      }
      expect(got).toBe(code);
      expect(contentDigest(b)).toBe(before);
    };
    no(promotion(b, 3, "desk-c"), "bad-approver");
    no(promotion(b, 3), "bad-signature");
    no({ ...promotion(b), revoked: [{ deviceId: "x", publicKey: "y" }] }, "bad-signature");
    no(promotion(b, 2, "desk-b", undefined, { clusterId: "other" }), "mismatch");
    no(promotion(b, 2, "desk-b", undefined, { fromEpoch: 0, toEpoch: 1 }), "stale-promotion");
    no(promotion(b, 2, "desk-b", undefined, { toEpoch: 9 }), "stale-promotion");
    no(promotion(b), "expired", NOW + standby.PROMOTION_TTL_MS + 1);
    no(promotion(b, 9, "client:phone-0001", { epoch: 1, revoked: [{ deviceId: "client:phone-0001", publicKey: key(9).publicKey }] }), "bad-approver");
    const good = promotion(b);
    standby.promote(b, good, me(), NOW, signAs(2));
    expect(() => standby.promote(b, good, me(), NOW, signAs(2))).toThrow("no copy");
  });

  it("follows only a coordinator an owner let in", () => {
    const { a, b } = pair();
    standby.promote(b, promotion(b), me(), NOW, signAs(2));
    const good = standby.leaderClaim(b, "q", signAs(2));
    const resign = (c: standby.LeaderClaim, n: number) => ({ ...c, signature: signAs(n)(standby.leaderText(c)) });
    const said = (c: standby.LeaderClaim, extra = {}) => standby.claimRefusal(c, asked(b, extra));
    expect(said(good)).toBeNull();
    expect(said({ ...good, epoch: 3 })).toContain("signature");
    expect(said(good, { nonce: "another" })).toContain("signature");
    expect(said(good, { revoked: [key(2).publicKey] })).toContain("removed");
    expect(said(good, { rank: { epoch: 2, holder: "desk-z" } })).toContain("newer");
    expect(said(good, { rank: { epoch: 2, holder: "desk-a" } })).toBeNull();
    expect(said(resign({ ...good, chain: [] }, 2))).toContain("no owner");
    // desk-c can run things; it says it coordinates, with a grant it signed itself, or desk-b's.
    const c = { ...good, holder: "desk-c", publicKey: key(3).publicKey, epoch: 9 };
    expect(said(resign(c, 3))).toContain("no owner");
    const own = { ...good.chain[0].grant, deviceId: "desk-c", publicKey: key(3).publicKey, signerId: "desk-a" };
    expect(said(resign({ ...c, chain: [{ epoch: 9, grant: { ...own, signature: signAs(3)(standby.roleGrantText(own, "cluster-1")) } }] }, 3))).toContain("no owner");
    // An owner let it run, not coordinate.
    const runner = grant(a, "desk-c", 1, "desk-a", ["runner"]);
    expect(said(resign({ ...c, chain: [{ epoch: 9, grant: runner }] }, 3))).toContain("no owner");
  });

  it("widens a role only with an owner's fresh signature", () => {
    const { a } = pair();
    add(a, "pi", 5, "linux-member");
    const code = (g: standby.RoleGrant) => {
      try {
        standby.grantRoles(a, g);
        return "ok";
      } catch (e) {
        return (e as { code: string }).code;
      }
    };
    expect(code(grant(a, "desk-c", 3))).toBe("bad-signature");
    expect(code(grant(a, "desk-c", 3, "desk-c"))).toBe("bad-approver");
    expect(code(grant(a, "pi", 1))).toBe("widened");
    expect(() => standby.setStandby(a, "desk-c")).toThrow("may not coordinate");
    const good = grant(a, "desk-c", 1);
    expect(code(good)).toBe("ok");
    expect(code(good)).toBe("stale-grant");
    standby.setStandby(a, "desk-c");
    expect(() => standby.setStandby(a, "desk-a")).toThrow("already coordinates");
    expect([1, 3, 5].map(standby.votersRefusal)).toEqual([null, null, null]);
    expect(standby.votersRefusal(2)).toContain("a majority of two is two");
    expect(standby.votersRefusal(4)).toBeTruthy();
  });
});
