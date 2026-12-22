import { readFileSync } from "node:fs";
import { join } from "node:path";
import { beforeAll, describe, expect, it } from "vitest";
import { cryptoReady } from "../src/main/host/cluster/crypto.js";
import { ClusterPake, generator, pakeContext, type PakeSession } from "../src/main/host/cluster/pake.js";

const hex = (s: string): Uint8Array => new Uint8Array(Buffer.from(s, "hex"));
const text = (s: string): Uint8Array => new Uint8Array(Buffer.from(s, "utf8"));
const v = JSON.parse(readFileSync(join(__dirname, "../../../../Tests/Fixtures/cluster/pake-vectors.json"), "utf8")) as Record<string, string>;

beforeAll(cryptoReady);

function pair(mine: string, theirs: string, c1 = ["x"], c2 = ["x"]): [PakeSession, PakeSession] {
  const sid = new Uint8Array(32).fill(7);
  const a = new ClusterPake("main", mine, pakeContext(c1), sid);
  const b = new ClusterPake("device", theirs, pakeContext(c2), sid);
  return [a.finish(b.message), b.finish(a.message)];
}

describe("CPace for local adoption", () => {
  it("matches the draft's vectors, as the Mac host does", () => {
    const context = hex(v.context), sid = hex(v.sid);
    expect(generator(text(v.password), context, sid)).toEqual(hex(v.generator));
    const a = new ClusterPake("main", v.password, context, sid, hex(v.ya));
    const b = new ClusterPake("device", v.password, context, sid, hex(v.yb));
    expect(a.message).toEqual(hex(v.Ya));
    expect(b.message).toEqual(hex(v.Yb));
    expect(a.rawKey(b.message, v.ADa, v.ADb)).toEqual(hex(v.key));
    expect(b.rawKey(a.message, v.ADa, v.ADb)).toEqual(hex(v.key));
    expect(b.rawKey(a.message, v.ADb, v.ADa)).not.toEqual(hex(v.key));
  });

  it("proves both sides with the right code and keys the messages", () => {
    const [a, b] = pair("482913", "482913");
    expect(() => a.seal(text("early"))).toThrow();
    a.check(b.proof);
    b.check(a.proof);
    expect(b.open(a.seal(text("one")))).toEqual(text("one"));
    const second = a.seal(text("two"));
    expect(() => a.open(second)).toThrow(/changed/);
    expect(b.open(second)).toEqual(text("two"));
    expect(() => b.open(second)).toThrow(/changed/);
  });

  it("proves nothing with a wrong code or another context", () => {
    for (const [a, b] of [pair("482913", "482914"), pair("482913", "482913", ["key-1"], ["key-2"])]) {
      expect(() => a.check(b.proof)).toThrow(/Wrong code/);
      expect(() => b.check(a.proof)).toThrow(/Wrong code/);
      expect(() => a.check(a.proof)).toThrow(/Wrong code/);
    }
  });

  it("refuses points of small order", () => {
    const a = new ClusterPake("main", "482913", new Uint8Array(), hex("01"));
    const high = new Uint8Array(32);
    high[31] = 128;
    for (const bad of [new Uint8Array(32), Uint8Array.from([1, ...new Array(31).fill(0)]), high, hex("010203"), new Uint8Array()]) expect(() => a.finish(bad)).toThrow();
    expect(() => a.finish(new ClusterPake("device", "482913", new Uint8Array(), hex("01")).message)).not.toThrow();
  });

  // The draft's vectors stop at the key; what we add after it has to match the Mac host too.
  it("derives the same proofs and messages as the Mac host", () => {
    const x = (JSON.parse(readFileSync(join(__dirname, "../../../../Tests/Fixtures/cluster/adoption.json"), "utf8")) as { exchange: Record<string, string> }).exchange;
    const run = (code: string) => {
      const context = pakeContext(["cantrip", x.context]);
      const main = new ClusterPake("main", code, context, hex(x.sid), hex(x.scalarMain));
      const device = new ClusterPake("device", code, context, hex(x.sid), hex(x.scalarDevice));
      const [a, b] = [main.finish(device.message), device.finish(main.message)];
      a.check(b.proof);
      b.check(a.proof);
      const out = { proofMain: a.proof, proofDevice: b.proof, fromMain: a.seal(text("one")), fromMainNext: a.seal(text("two")), fromDevice: b.seal(text("one")) };
      return Object.fromEntries(Object.entries(out).map(([k, bytes]) => [k, Buffer.from(bytes).toString("hex")]));
    };
    expect(x).toMatchObject(run(x.code));
    expect(run("482914").proofMain).not.toBe(x.proofMain);
  });
});
