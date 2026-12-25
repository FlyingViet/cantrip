// The kernel's change log and the copies made from it (design sections 4.3, 6.1 and 6.4). Mirrors
// ClusterKernelLog.swift: the same triggers, so a copy made by either host reads the same on the other.
import { randomUUID } from "node:crypto";
import { hashHex } from "./crypto";
import { ClusterError } from "./errors";
import type { ClusterKernel } from "./kernel";

/** What a copy is of: one coordinator's log, up to one change in it. */
export interface KernelPosition {
  log: string;
  seq: number;
}

type Cell = string | number | null;
type Row = Record<string, Cell>;
export interface KernelCopy extends KernelPosition {
  changes?: Array<{ t: string; o: string; r: Row }>;
  tables?: Record<string, Row[]>;
}

/** Tables another device gets. Not here: join codes and requests, commands on their way, and what each device last said about itself. */
export const COPIED_TABLES = ["meta", "devices", "revoked_keys", "used_nonces", "recovery_keys", "leases", "lease_generations", "holds", "jobs", "drains", "secrets", "seen_versions", "audit", "settings", "blobs", "approvers", "attached_workers", "sessions", "session_homes", "repositories", "repository_paths", "intents", "services", "role_grants", "clients"];
const localMeta = (key: string) => `(${key} = 'schema' OR ${key} LIKE 'local.%' OR ${key} LIKE 'probe:%')`;
const own = (table: string) => (table === "meta" ? ` WHERE NOT ${localMeta("key")}` : "");
/** A copy further behind than this gets everything again. */
export const LOG_KEPT = 5_000;

function all(k: ClusterKernel, sql: string, ...args: Cell[]): Row[] {
  return k.db.prepare(sql).all(...args) as Row[];
}

function tables(k: ClusterKernel): Map<string, Array<{ name: string; key: boolean }>> {
  const out = new Map<string, Array<{ name: string; key: boolean }>>();
  for (const t of COPIED_TABLES) {
    const columns = all(k, `PRAGMA table_info(${t})`).map((c) => ({ name: String(c.name), key: Number(c.pk) > 0 }));
    if (columns.length) out.set(t, columns);
  }
  return out;
}

/** One step, also inside a larger one. */
export const step = <T>(k: ClusterKernel, body: () => T): T => k.db.transaction(body);

export function isLogging(k: ClusterKernel): boolean {
  return k.meta("local.log") !== null;
}

/** Starts the log when the first copy is wanted, stops it with the last. */
export function setLogging(k: ClusterKernel, on: boolean): void {
  if (on === isLogging(k)) return;
  step(k, () => {
    if (on) k.db.exec("CREATE TABLE IF NOT EXISTS kernel_log (seq INTEGER PRIMARY KEY AUTOINCREMENT, tbl TEXT NOT NULL, op TEXT NOT NULL, row TEXT NOT NULL)");
    for (const [table, columns] of tables(k)) {
      for (const op of ["ins", "upd", "del"]) k.db.exec(`DROP TRIGGER IF EXISTS log_${table}_${op}`);
      if (!on) continue;
      const object = (row: string, only: typeof columns) => `json_object(${only.map((c) => `'${c.name}', ${row}.${c.name}`).join(", ")})`;
      const shared = (row: string) => (table === "meta" ? `NOT ${localMeta(`${row}.key`)}` : "1");
      // A heartbeat alone is no change.
      const changed = columns.filter((c) => !(table === "devices" && c.name === "last_seen")).map((c) => `OLD.${c.name} IS NOT NEW.${c.name}`).join(" OR ");
      const write = (op: string, row: string) => `BEGIN INSERT INTO kernel_log (tbl, op, row) VALUES ('${table}', '${op}', ${row}); END;`;
      k.db.exec(`
        CREATE TRIGGER log_${table}_ins AFTER INSERT ON ${table} WHEN ${shared("NEW")} ${write("put", object("NEW", columns))}
        CREATE TRIGGER log_${table}_upd AFTER UPDATE ON ${table} WHEN ${shared("NEW")} AND (${changed}) ${write("put", object("NEW", columns))}
        CREATE TRIGGER log_${table}_del AFTER DELETE ON ${table} WHEN ${shared("OLD")} ${write("del", object("OLD", columns.filter((c) => c.key)))}
      `);
    }
    if (on) return k.setMeta("local.log", randomUUID());
    k.db.exec("DROP TABLE IF EXISTS kernel_log; DELETE FROM meta WHERE key = 'local.log'");
  });
}

/** Where the log is now; null while nobody keeps a copy. */
export function logHead(k: ClusterKernel): KernelPosition | null {
  const log = k.meta("local.log");
  if (!log) return null;
  // From SQLite's own counter: the rows themselves are pruned.
  return { log, seq: Number(all(k, "SELECT seq FROM sqlite_sequence WHERE name = 'kernel_log'")[0]?.seq ?? 0) };
}

const oldest = (k: ClusterKernel) => Number(all(k, "SELECT MIN(seq) AS n FROM kernel_log")[0]?.n ?? 0);

/** Also while the other device is away: it gets everything again when it comes back. */
export function pruneLog(k: ClusterKernel): void {
  const head = logHead(k);
  if (head && head.seq - oldest(k) > 2 * LOG_KEPT) k.db.prepare("DELETE FROM kernel_log WHERE seq <= ?").run(head.seq - LOG_KEPT);
}

/** Everything after `position`; the whole kernel when that can't be told. Null without a log. */
export function kernelCopy(k: ClusterKernel, position: KernelPosition | null): KernelCopy | null {
  pruneLog(k);
  return step(k, () => {
    const head = logHead(k);
    if (!head) return null;
    if (position && position.log === head.log && position.seq <= head.seq && (position.seq === head.seq || position.seq >= oldest(k) - 1)) {
      const rows = all(k, "SELECT tbl, op, row FROM kernel_log WHERE seq > ? ORDER BY seq", position.seq);
      return { ...head, changes: rows.map((r) => ({ t: String(r.tbl), o: String(r.op), r: JSON.parse(String(r.row)) as Row })) };
    }
    return { ...head, tables: everything(k) };
  });
}

/** Every row another device may have, by table. */
export function everything(k: ClusterKernel): Record<string, Row[]> {
  const out: Record<string, Row[]> = {};
  for (const table of tables(k).keys()) out[table] = all(k, `SELECT * FROM ${table}${own(table)}`).map((r) => ({ ...r }));
  return out;
}

/** What this copy has. Null before the first one arrived. */
export function copied(k: ClusterKernel): KernelPosition | null {
  const log = k.meta("local.copy.log");
  return log ? { log, seq: Number(k.meta("local.copy.seq") ?? 0) } : null;
}

/** Takes over what `kernelCopy` gave, as one step: whole transactions of the coordinator's, never a part. */
export function applyCopy(k: ClusterKernel, body: KernelCopy): KernelPosition {
  const bad = () => new ClusterError("bad-copy", "Malformed copy.");
  if (typeof body.log !== "string" || !Number.isInteger(body.seq)) throw bad();
  // A kernel that a device coordinates with is never written over, whatever still arrives for the copy it was made from.
  if (!copied(k) && k.clusterId) throw new ClusterError("not-a-copy", "This is no copy of another device's records.", 409);
  return step(k, () => {
    if (body.tables) {
      for (const [table, columns] of tables(k)) {
        k.db.exec(`DELETE FROM ${table}${own(table)}`);
        for (const row of body.tables[table] ?? []) put(k, table, row, columns);
      }
    } else {
      const have = copied(k);
      if (!have || have.log !== body.log || have.seq > body.seq) throw bad();
      applyChanges(k, body.changes);
    }
    k.setMeta("local.copy.log", body.log);
    k.setMeta("local.copy.seq", String(body.seq));
    return { log: body.log, seq: body.seq };
  });
}

function put(k: ClusterKernel, table: string, row: Row, all: Array<{ name: string }>): void {
  // A newer coordinator may have more tables or columns than this version.
  const columns = all.filter((c) => row[c.name] !== undefined);
  if (!columns.length) return;
  k.db.prepare(`INSERT OR REPLACE INTO ${table} (${columns.map((c) => c.name).join(", ")}) VALUES (${columns.map(() => "?").join(", ")})`).run(...columns.map((c) => row[c.name]));
}

/** Another kernel's changes, in order. */
export function applyChanges(k: ClusterKernel, changes: unknown): void {
  const bad = () => new ClusterError("bad-copy", "Malformed copy.");
  if (!Array.isArray(changes)) throw bad();
  const known = tables(k);
  for (const c of changes as NonNullable<KernelCopy["changes"]>) {
    if (typeof c?.t !== "string" || typeof c.o !== "string" || !c.r) throw bad();
    const columns = known.get(c.t) ?? [], keys = columns.filter((x) => x.key);
    if (c.o === "put") put(k, c.t, c.r, columns);
    else if (keys.length) k.db.prepare(`DELETE FROM ${c.t} WHERE ${keys.map((x) => `${x.name} = ?`).join(" AND ")}`).run(...keys.map((x) => c.r[x.name] ?? null));
  }
}

/** A digest of everything a copy should have; equal on both devices once it has caught up. */
export function contentDigest(k: ClusterKernel): string {
  const lines: string[] = [];
  const bytes = (a: string, b: string) => Buffer.compare(Buffer.from(a), Buffer.from(b));
  for (const [table, columns] of tables(k)) {
    const names = columns.map((c) => c.name).filter((n) => !(table === "devices" && n === "last_seen"));
    const rows = all(k, `SELECT ${names.join(", ")} FROM ${table}${own(table)}`);
    lines.push(...rows.map((r) => `${table}|${names.map((n) => (r[n] === null ? "~" : String(r[n]))).join("|")}`).sort(bytes));
  }
  return hashHex(lines.join("\n"));
}
