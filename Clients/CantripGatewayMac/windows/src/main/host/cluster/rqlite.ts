// This device's own voter, asked over loopback (design section 6.3). Mirrors RqliteDatabase.swift. A change of the
// kernel counts only with the store's answer and SQLite here is synchronous, so those questions wait for it: a small
// worker does the asking. The lease and the store's own state are asked for without waiting.
import { request } from "node:http";
import { MessageChannel, receiveMessageOnPort, Worker, type MessagePort } from "node:worker_threads";
import type { LeaseDatabase, StoreDatabase, StoreStatement, StoreValue } from "./store";

interface Ask {
  port: number;
  auth: string;
  method: string;
  path: string;
  body: string;
  ms: number;
}
interface Answer {
  status: number;
  text: string;
}

/** Runs in the worker too, so it uses nothing but its arguments. */
function ask(http: { request: typeof request }, a: Ask, done: (r: Answer) => void): void {
  let over = false;
  const end = (r: Answer) => {
    if (over) return;
    over = true;
    clearTimeout(timer);
    done(r);
  };
  const req = http.request({ host: "127.0.0.1", port: a.port, method: a.method, path: a.path, headers: { authorization: a.auth, "content-type": "application/json", "content-length": Buffer.byteLength(a.body) } }, (res) => {
    const parts: Buffer[] = [];
    res.on("data", (d: Buffer) => parts.push(d));
    res.on("end", () => end({ status: res.statusCode ?? 0, text: Buffer.concat(parts).toString("utf8") }));
    res.on("error", (e) => end({ status: 0, text: e.message }));
  });
  const timer = setTimeout(() => {
    end({ status: 0, text: "no answer" });
    req.destroy();
  }, a.ms);
  req.on("error", (e) => end({ status: 0, text: e.message }));
  req.end(a.body);
}

const WORKER = `const { parentPort, workerData } = require("node:worker_threads"), http = require("node:http");
const ask = ${"${ask}"};
workerData.port.on("message", ({ id, a, flag }) => ask(http, a, (r) => {
  workerData.port.postMessage({ id, r });
  Atomics.store(flag, 0, 1);
  Atomics.notify(flag, 0);
}));`;

/** One for the whole process; it starts with the first question, so only on a device that votes. */
export class Waiter {
  private static shared: Waiter | null = null;
  static ask(a: Ask): Answer {
    return (this.shared ??= new Waiter()).ask(a);
  }

  private readonly port: MessagePort;
  private count = 0;

  private constructor() {
    const { port1, port2 } = new MessageChannel();
    this.port = port1;
    const worker = new Worker(WORKER.replace("${ask}", () => ask.toString()), { eval: true, workerData: { port: port2 }, transferList: [port2] });
    worker.unref();
    port1.unref();
    const gone = () => {
      if (Waiter.shared === this) Waiter.shared = null;
    };
    worker.on("error", gone);
    worker.on("exit", gone);
  }

  private ask(a: Ask): Answer {
    const id = ++this.count, flag = new Int32Array(new SharedArrayBuffer(4));
    this.port.postMessage({ id, a, flag });
    Atomics.wait(flag, 0, 0, a.ms + 500);
    // An answer that came after its question was given up is still in the line.
    for (let m = receiveMessageOnPort(this.port); m; m = receiveMessageOnPort(this.port)) {
      const got = m.message as { id: number; r: Answer };
      if (got.id === id) return got.r;
    }
    return { status: 0, text: "no answer" };
  }
}

export class RqliteDatabase implements StoreDatabase {
  private readonly auth: string;
  /** The same questions without waiting for them. */
  readonly lease: LeaseDatabase;

  constructor(
    readonly port: number,
    password: string,
  ) {
    this.auth = `Basic ${Buffer.from(`cantrip:${password}`).toString("base64")}`;
    this.lease = {
      execute: async (s) => {
        for (const again = patience(); ; await new Promise((r) => setTimeout(r, AGAIN_MS))) {
          const a = await this.send(executing(s));
          if (!again(a)) return rowsChanged(s.length, a);
        }
      },
      query: async (s, agreed) => values(await this.send(querying(s, agreed))),
    };
  }

  execute(statements: StoreStatement[]): number[] {
    for (const again = patience(); ; Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, AGAIN_MS)) {
      const a = this.wait(executing(statements));
      if (!again(a)) return rowsChanged(statements.length, a);
    }
  }

  query(statement: StoreStatement, agreed: boolean): StoreValue[][] {
    return values(this.wait(querying(statement, agreed)));
  }

  /** Whether it has joined the others and knows a leader. */
  async isReady(): Promise<boolean> {
    return (await this.send({ method: "GET", path: "/readyz", body: "", ms: 1_500 })).status === 200;
  }

  /** The store's own name for itself and which voter leads the store; null when something else answers, or nothing. */
  private async who(): Promise<{ me: string; leader: string } | null> {
    const a = await this.send({ method: "GET", path: "/status", body: "", ms: 1_500 });
    try {
      const s = a.status === 200 ? (JSON.parse(a.text) as { store: { node_id: string; leader?: { node_id?: string } } }).store : null;
      return s && { me: String(s.node_id), leader: s.leader?.node_id ?? "" };
    } catch {
      return null;
    }
  }

  async nodeId(): Promise<string | null> {
    return (await this.who())?.me ?? null;
  }

  /** The voters elect any of themselves to order the writes, and losing that one stops them for some seconds. So it is
   *  best the coordinator, without which nothing is written anyway. Only the one that has the part can pass it on. */
  async handOver(to: string): Promise<boolean> {
    const now = await this.who();
    if (!now || now.leader !== now.me || now.me === to) return false;
    const a = await this.send({ method: "POST", path: "/leader?wait&timeout=1500ms", body: JSON.stringify({ id: to }), ms: 2_000 });
    if (a.status !== 200) throw new Error(`the store answered ${a.status} ${a.text.slice(0, 200)}`);
    return true;
  }

  /** The other voters forget this one. */
  async remove(id: string): Promise<void> {
    const a = await this.send({ method: "DELETE", path: "/remove", body: JSON.stringify({ id }), ms: 10_000 });
    if (a.status !== 200) throw new Error(`the store answered ${a.status}`);
  }

  private wait(a: Pick<Ask, "method" | "path" | "body" | "ms">): Answer {
    return Waiter.ask({ ...a, port: this.port, auth: this.auth });
  }

  private send(a: Pick<Ask, "method" | "path" | "body" | "ms">): Promise<Answer> {
    return new Promise((resolve) => ask({ request }, { ...a, port: this.port, auth: this.auth }, resolve));
  }
}

function posting(path: string, statements: StoreStatement[]): Pick<Ask, "method" | "path" | "body" | "ms"> {
  const body = JSON.stringify(statements.map((s) => [s.sql, ...s.args]));
  // A whole kernel takes longer than one entry.
  const ms = body.length > 262_144 ? 15_000 : 2_500;
  return { method: "POST", path: `${path}&timeout=${ms - 300}ms`, body, ms };
}
const executing = (s: StoreStatement[]) => posting("/db/execute?transaction", s);
const querying = (s: StoreStatement, agreed: boolean) => posting(`/db/query?level=${agreed ? "linearizable" : "none"}`, [s]);

/** While one voter hands the lead to another, the store refuses writes: for about 50 ms, or up to a second on a slow
 *  computer. These refusals come before a write is in its log, so asking again can't write twice. Any other error, such as
 *  "leadership lost while committing log", may have written. */
const REFUSED = new Set(["leadership transfer in progress", "not leader", "store not ready"]);
const AGAIN_MS = 50, REFUSED_MS = 1_500;
const isLeaderless = (a: Answer): boolean => a.status === 503 && a.text.trim() === "leader not found";
function isRefused(a: Answer): boolean {
  if (a.status !== 200 || a.text.length > 1_000) return false;
  try {
    return REFUSED.has((JSON.parse(a.text) as { error?: string }).error ?? "");
  } catch {
    return false;
  }
}
/** Whether to ask once more after this answer. Without a leader at all it is soon given up. The host stands still
 *  meanwhile, so the rest is limited by time: on a slow computer each question takes longer. */
function patience(): (a: Answer) => boolean {
  const until = performance.now() + REFUSED_MS;
  let leaderless = 5;
  return (a) => (isLeaderless(a) ? leaderless-- > 0 : isRefused(a) && performance.now() < until);
}

type Rows = Array<{ error?: string; rows_affected?: number; values?: StoreValue[][] }>;

/** One result for each statement. When the voter that leads is lost, the store says 200 with an error beside no results:
 *  that isn't an answer, least of all "no rows". */
function results(a: Answer, count: number): Rows {
  let list: Rows | undefined, error: string | undefined;
  try {
    if (a.status === 200) ({ results: list, error } = JSON.parse(a.text) as { results?: Rows; error?: string });
  } catch {
    /* below */
  }
  if (error) throw new Error(String(error).slice(0, 200));
  if (!Array.isArray(list)) throw new Error(a.status ? `the store answered ${a.status} ${a.text.slice(0, 100)}` : a.text);
  for (const r of list) if (r.error) throw new Error(r.error);
  if (list.length !== count) throw new Error("the store answered something else");
  return list;
}

function rowsChanged(count: number, a: Answer): number[] {
  return results(a, count).map((r) => r.rows_affected ?? 0);
}
const values = (a: Answer): StoreValue[][] => results(a, 1)[0].values ?? [];
