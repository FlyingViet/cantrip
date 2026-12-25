// The store's client: questions that wait for their answer without the event loop, and what counts as no answer.
import { spawn } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Worker } from "node:worker_threads";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { RqliteDatabase, Waiter } from "../src/main/host/cluster/rqlite";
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
      const [, text, times] = all[0];
      asked[text] = (asked[text] ?? 0) + 1;
      return asked[text] <= times ? say(200, { results: [], error: text }) : say(200, { results: [{ rows_affected: 1 }] });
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
    for (const [text, why] of [["bad", "syntax error"], ["broken", "200"], ["leaderless", "503"], ["short", "something else"], ["lost", "connection refused"]]) {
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
    // Each answer takes 200 ms here: the host stands still, so the time counts and not the number of tries.
    const from = Date.now();
    expect(() => db.execute([sql("slow", "not leader")])).toThrow("not leader");
    expect(Date.now() - from).toBeLessThan(4_000);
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
      const refused: string[] = [];
      for (let i = 0; i < 40; i++) {
        const moving = Promise.all(stores.map((s) => s.handOver(ids[i % 3]).catch(() => false)));
        await new Promise((r) => setTimeout(r, i % 8));
        const writes = stores.map((s) => s.lease.execute([add]).then(() => void taken++, (e: Error) => void refused.push(e.message)));
        try {
          stores[i % 3].execute([add]);
          taken++;
        } catch (e) {
          refused.push((e as Error).message);
        }
        await Promise.all(writes);
        moves += (await moving).filter(Boolean).length;
      }
      expect(refused).toEqual([]);
      expect(moves).toBeGreaterThan(20);
      expect(stores[0].query({ sql: "SELECT v FROM n", args: [] }, true)).toEqual([[taken]]);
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
