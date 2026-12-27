// The store's client: questions that wait for their answer without the event loop, and what counts as no answer.
import { spawn } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Worker } from "node:worker_threads";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { Patience, RqliteDatabase, Waiter } from "../src/main/host/cluster/rqlite";
import { VoterStore } from "../src/main/host/cluster/voterStore";

// In a thread of its own: this one stands still while it waits.
const SERVER = `const { parentPort } = require("node:worker_threads");
let handing = 0, leader = "desk-b";
const asked = {};
const server = require("node:http").createServer((req, res) => {
  let body = "";
  req.on("data", (d) => (body += d)).on("end", () => {
    const say = (status, json, ms = 0) => setTimeout(() => (res.writeHead(status), res.end(typeof json === "string" ? json : JSON.stringify(json))), ms);
    if (req.headers.authorization !== "Basic " + Buffer.from("cantrip:pw").toString("base64")) return say(401, "");
    if (req.url === "/readyz") return say(200, "ok");
    if (req.url === "/status") return say(200, { store: { node_id: "desk-a", leader: { node_id: leader } } });
    if (req.method === "DELETE") return say(JSON.parse(body).id === "desk-b" ? 200 : 500, "");
    if (req.url.startsWith("/leader")) return (leader = JSON.parse(body).id) === "desk-z" ? say(500, { error: "gone" }) : say(200, "");
    const all = JSON.parse(body), sql = all[0][0];
    if (sql === "lead") return (leader = all[0][1]), say(200, { results: [{ rows_affected: 0 }] });
    if (sql === "handing" && handing++ % 3 < 2) return say(503, "leader not found\\n");
    if (sql === "asked") return say(200, { results: [{ rows_affected: asked[all[0][1]] ?? 0 }] });
    if (sql === "refused") {
      const [, text, times, name = text] = all[0];
      asked[name] = (asked[name] ?? 0) + 1;
      if (asked[name] > times) return say(200, { results: [{ rows_affected: 1, values: [[1]] }] });
      return text === "leader not found" ? say(503, text + "\\n") : say(200, { results: [], error: text });
    }
    if (sql === "slow") return say(200, { results: [], error: all[0][1] }, 200);
    if (sql === "lost") return say(200, { results: [], error: "dial tcp: connection refused" });
    if (sql === "late") return say(200, { results: [{ rows_affected: 99 }] }, 3200);
    if (sql === "bad") return say(200, { results: [{ error: "near bad: syntax error" }] });
    if (sql === "broken") return say(200, "not json");
    if (sql === "leaderless") return say(503, "leader not found");
    if (sql === "short") return say(200, { results: [] });
    if (req.url.startsWith("/db/query")) return say(200, { results: [{ columns: ["a"], values: [[req.url, all[0][1], null, 7]] }] });
    say(200, { results: all.map((s) => (s[0] === "ddl" ? {} : { rows_affected: s.length })) });
  });
});
server.listen(0, "127.0.0.1", () => parentPort.postMessage(server.address().port));`;

describe("the store's client", () => {
  let server: Worker, db: RqliteDatabase;
  beforeAll(async () => {
    server = new Worker(SERVER, { eval: true });
    db = new RqliteDatabase(await new Promise<number>((r) => server.once("message", r)), "pw");
  });
  afterAll(() => server.terminate());
  const sql = (text: string, ...args: Array<string | number | null>) => ({ sql: text, args });

  it("waits for each answer, in order, also next to questions that don't wait", async () => {
    expect(db.execute([sql("ddl"), sql("x", 1), sql("x", 1, null)])).toEqual([0, 2, 3]);
    const later = Promise.all([db.lease.execute([sql("x")]), db.lease.query(sql("q", "é"), false), db.isReady(), db.nodeId()]);
    expect(db.query(sql("q", "line\nbreak"), true)).toEqual([["/db/query?level=linearizable&timeout=2200ms", "line\nbreak", null, 7]]);
    expect(await later).toEqual([[1], [["/db/query?level=none&timeout=2200ms", "é", null, 7]], true, "desk-a"]);
    await db.remove("desk-b");
    await expect(db.remove("desk-c")).rejects.toThrow("500");
  });

  it("gives a whole kernel more time than one entry", () => {
    expect(db.query(sql("q", "x".repeat(300_000)), false)[0][0]).toContain("timeout=14700ms");
  });

  it("takes nothing but a full answer for one", async () => {
    for (const [text, why] of [["bad", "syntax error"], ["broken", "200"], ["short", "something else"], ["lost", "connection refused"]]) {
      expect(() => db.execute([sql(text)]), text).toThrow(why);
      await expect(db.lease.execute([sql(text)]), text).rejects.toThrow(why);
    }
    // Least of all "no rows": a coordinator would take its records for complete.
    for (const [text, why] of [["short", "something else"], ["lost", "connection refused"]]) {
      expect(() => db.query(sql(text), true), text).toThrow(why);
      await expect(db.lease.query(sql(text), true), text).rejects.toThrow(why);
    }
    expect(() => new RqliteDatabase(db.port, "guess").execute([sql("x")])).toThrow("401");
    expect(await new RqliteDatabase(db.port, "guess").nodeId()).toBeNull();
  });

  it("writes though one voter is just handing the lead to another", async () => {
    expect(db.execute([sql("handing")])).toEqual([1]);
    expect(await db.lease.execute([sql("handing")])).toEqual([1]);
  });

  it("asks again after each refusal of a hand-over that wrote nothing, and never after one that may have", async () => {
    const asked = (text: string) => db.execute([sql("asked", text)])[0];
    for (const text of ["leadership transfer in progress", "not leader", "store not ready"]) {
      expect(db.execute([sql("refused", text, 3)]), text).toEqual([1]);
      expect(await db.lease.execute([sql("refused", text, 6)]), text).toEqual([1]);
      expect(asked(text)).toBe(7);
    }
    const unsure = "leadership lost while committing log";
    expect(() => db.execute([sql("refused", unsure, 9)])).toThrow(unsure);
    await expect(db.lease.execute([sql("refused", unsure, 9)])).rejects.toThrow(unsure);
    expect(asked(unsure)).toBe(2);
  });

  it("waits for the next leader as long as for a hand-over", async () => {
    // A slow computer without a leader for half a second: more than five tries.
    expect(db.execute([sql("refused", "leader not found", 10, "sync")])).toEqual([1]);
    expect(await db.lease.execute([sql("refused", "leader not found", 10, "lease")])).toEqual([1]);
  });

  it("stands still once in an outage and not for each question", async () => {
    // Each answer takes 200 ms here, so the time counts and not the number of tries.
    let from = Date.now();
    expect(() => db.execute([sql("slow", "not leader")])).toThrow("not leader");
    expect(Date.now() - from).toBeGreaterThan(2_500);
    expect(Date.now() - from).toBeLessThan(4_500);
    from = Date.now();
    db.query(sql("q", 1), false); // Its own copy has no part in it.
    for (let i = 0; i < 3; i++) expect(() => db.execute([sql("leaderless")])).toThrow("503");
    await expect(db.lease.execute([sql("leaderless")])).rejects.toThrow("503");
    expect(Date.now() - from).toBeLessThan(1_000);
    // It answered again, so the next hand-over is waited for.
    expect(db.execute([sql("x")])).toEqual([1]);
    expect(db.execute([sql("refused", "not leader", 3, "after the outage")])).toEqual([1]);
  });

  it("has its patience back after an answer, or ten seconds after an outage began", () => {
    let now = 0;
    const p = new Patience(() => now), no = { status: 503, text: "leader not found" };
    const at = (ms: number, a = no) => ((now = ms), p.write(a));
    expect([100, 3_000, 3_100, 10_000, 10_100, 13_000, 13_100].map((ms) => at(ms))).toEqual([true, true, false, false, true, true, false]);
    expect(at(14_000, { status: 0, text: "no answer" })).toBe(false);
    expect(at(14_100)).toBe(false);
    expect(at(15_000, { status: 200, text: '{"results":[{}]}' })).toBe(false);
    expect(at(15_100)).toBe(true);
  });

  it("asks an agreed read again too, also where a write may have counted", async () => {
    for (const text of ["leader not found", "leadership transfer in progress", "not leader", "store not ready", "leadership lost while committing log"]) {
      expect(db.query(sql("refused", text, 2, `read ${text}`), true), text).toEqual([[1]]);
      expect(await db.lease.query(sql("refused", text, 5, `read ${text}`), true), text).toEqual([[1]]);
    }
  });

  it("hands the lead over only when it has it", async () => {
    expect(await db.handOver("desk-c")).toBe(false); // desk-b leads.
    db.execute([sql("lead", "desk-a")]);
    expect(await db.handOver("desk-a")).toBe(false);
    expect([await db.handOver("desk-c"), await db.handOver("desk-c")]).toEqual([true, false]);
    db.execute([sql("lead", "desk-a")]);
    await expect(db.handOver("desk-z")).rejects.toThrow("500");
    expect(await new RqliteDatabase(1, "pw").handOver("desk-c")).toBe(false);
  });

  it("drops an answer whose question was given up", async () => {
    const to = { port: db.port, auth: `Basic ${Buffer.from("cantrip:pw").toString("base64")}`, method: "GET", body: "" };
    // No time at all: the thread's answer to it is in the line when the next question comes.
    expect(Waiter.ask({ ...to, path: "/status", ms: -500 }).status).toBe(0);
    await new Promise((r) => setTimeout(r, 300));
    expect(Waiter.ask({ ...to, path: "/readyz", ms: 2_000 })).toEqual({ status: 200, text: "ok" });
  });

  it("gives up in time, and an answer that comes later isn't taken for the next one's", async () => {
    await expect(db.lease.execute([sql("late")])).rejects.toThrow("no answer");
    const from = Date.now();
    expect(() => db.execute([sql("late")])).toThrow("no answer");
    expect(Date.now() - from).toBeLessThan(3_300);
    await new Promise((r) => setTimeout(r, 1_000));
    expect(db.execute([sql("x")])).toEqual([1]);
    const gone = new RqliteDatabase(1, "pw"), asked = Date.now();
    expect(() => gone.query(sql("q"), false)).toThrow();
    expect(await gone.isReady()).toBe(false);
    expect(Date.now() - asked).toBeLessThan(1_000);
  }, 20_000);
});

const STORE = process.env.CANTRIP_STORE_BINARY;
describe.skipIf(!STORE)("three real stores", () => {
  it("take every change once while the lead goes from one to the next", async () => {
    const ports = await Promise.all(Array.from({ length: 6 }, () => new Promise<number>((r) => {
      const s = createServer().listen(0, "127.0.0.1", () => {
        const { port } = s.address() as { port: number };
        s.close(() => r(port));
      });
    })));
    const folder = mkdtempSync(join(tmpdir(), "cantrip-stores-")), ids = ["desk-a", "desk-b", "desk-c"];
    const children = ids.map((id, i) =>
      spawn(STORE!, ["-node-id", id, "-http-addr", `127.0.0.1:${ports[i]}`, "-raft-addr", `127.0.0.1:${ports[i + 3]}`, "-bootstrap-expect", "3", "-join", ports.slice(3).map((p) => `127.0.0.1:${p}`).join(","), join(folder, id)], { stdio: "ignore" }));
    try {
      const stores = ids.map((_, i) => new RqliteDatabase(ports[i], "pw")), add = { sql: "UPDATE n SET v = v + 1", args: [] };
      for (const from = Date.now(); !(await Promise.all(stores.map((s) => s.isReady()))).every(Boolean); await new Promise((r) => setTimeout(r, 200))) expect(Date.now() - from).toBeLessThan(30_000);
      stores[0].execute([{ sql: "CREATE TABLE n (v INTEGER)", args: [] }, { sql: "INSERT INTO n VALUES (0)", args: [] }]);
      let taken = 0, moves = 0;
      const answers = (s: RqliteDatabase) => {
        try {
          return s.query({ sql: "SELECT v FROM n", args: [] }, true).length === 1;
        } catch {
          return false;
        }
      };
      const refused: string[] = [], unknown: string[] = [];
      // On a computer that stands still for seconds a change may get no answer. It isn't refused: it may count. And
      // where the next leader takes longer than the client's three seconds, it is right to give up; never before.
      let began = 0, failures = 0;
      const failed = (e: unknown, to: string[]) => {
        const text = (e as Error).message;
        failures++;
        if (/no answer|timeout|leadership lost/.test(text)) to.push(text);
        else if (Date.now() - began < 2_900) refused.push(`${text.trim()} after ${Date.now() - began} ms`);
      };
      for (let i = 0; i < 40; i++) {
        began = Date.now();
        const earlier = failures;
        const moving = Promise.all(stores.map((s) => s.handOver(ids[i % 3]).catch(() => false)));
        await new Promise((r) => setTimeout(r, i % 8));
        const writes = stores.map((s) => s.lease.execute([add]).then(() => void taken++, (e) => failed(e, unknown)));
        try {
          stores[i % 3].execute([add]);
          taken++;
        } catch (e) {
          failed(e, unknown);
        }
        // What a coordinator that takes over asks first. It can't miss a write that was already confirmed.
        const before = taken;
        let read = Infinity;
        try {
          read = Number(stores[i % 3].query({ sql: "SELECT v FROM n", args: [] }, true)[0][0]);
        } catch (e) {
          failed(e, []);
        }
        expect(read).toBeGreaterThanOrEqual(before);
        await Promise.all(writes);
        moves += (await moving).filter(Boolean).length;
        // The next round begins with a leader, and not in the rest of this one's outage.
        for (const from = Date.now(); failures > earlier; await new Promise((r) => setTimeout(r, 100))) {
          expect(Date.now() - from).toBeLessThan(30_000);
          if (stores.every((s) => answers(s))) break;
        }
      }
      expect(refused).toEqual([]);
      expect(moves).toBeGreaterThan(20);
      expect(taken).toBeGreaterThan(120);
      const counted = Number(stores[0].query({ sql: "SELECT v FROM n", args: [] }, true)[0][0]);
      expect(counted).toBeGreaterThanOrEqual(taken);
      expect(counted).toBeLessThanOrEqual(taken + unknown.length);
    } finally {
      await Promise.all(children.map((c) => new Promise((r) => (c.once("exit", r), c.kill("SIGKILL")))));
      rmSync(folder, { recursive: true, force: true, maxRetries: 5 });
    }
  }, 90_000);
});

describe("a store that an earlier run left behind", () => {
  /** Runs, holds its files, and answers nobody: a store that is ending, or on a busy computer. */
  async function left(binary: string): Promise<boolean> {
    const folder = mkdtempSync(join(tmpdir(), "cantrip-voter-"));
    const child = spawn(process.execPath, ["-e", "setInterval(() => undefined, 1000); console.log(1)"], { stdio: ["ignore", "pipe", "ignore"] });
    try {
      await new Promise((r) => child.stdout.once("data", r));
      writeFileSync(join(folder, "running.json"), JSON.stringify({ pid: child.pid, port: 1, password: "pw", generation: 1 }));
      await new VoterStore(folder, { binary }).stop();
      await new Promise((r) => setTimeout(r, 200));
      return child.exitCode === null && child.signalCode === null;
    } finally {
      child.kill("SIGKILL");
      rmSync(folder, { recursive: true, force: true });
    }
  }

  it("is ended though it doesn't answer, and another program with its number isn't", async () => {
    expect(await left(process.execPath)).toBe(false);
    expect(await left("/somewhere/cantrip-store")).toBe(true);
  }, 30_000);
});
