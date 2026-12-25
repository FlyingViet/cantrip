// The kernel's SQLite handle. Mirrors ClusterSQLite.swift. With voters each write also needs the replicated store:
// `begin` runs before the outermost transaction and `commit` before it counts, so no change can get past them.
import { DatabaseSync, type SQLInputValue, type StatementResultingChanges } from "node:sqlite";

export interface StoreHooks {
  begin(): void;
  commit(): void;
}

export interface Statement {
  all(...args: SQLInputValue[]): unknown[];
  get(...args: SQLInputValue[]): unknown;
  run(...args: SQLInputValue[]): StatementResultingChanges;
}

export class KernelDatabase {
  private readonly db: DatabaseSync;
  private depth = 0;
  hooks: StoreHooks | null = null;

  constructor(path: string) {
    this.db = new DatabaseSync(path);
  }

  prepare(sql: string): Statement {
    const s = this.db.prepare(sql);
    return {
      all: (...args) => s.all(...args),
      get: (...args) => s.get(...args),
      run: (...args) => (this.hooks && !this.depth ? this.transaction(() => s.run(...args)) : s.run(...args)),
    };
  }

  exec(sql: string): void {
    // A PRAGMA is no change of the records, and most don't work inside a transaction.
    if (this.hooks && !this.depth && !/^\s*PRAGMA\b/i.test(sql)) this.transaction(() => this.db.exec(sql));
    else this.db.exec(sql);
  }

  /** One step, also inside a larger one. */
  transaction<T>(body: () => T): T {
    const inner = this.depth > 0;
    if (!inner) this.hooks?.begin();
    this.db.exec(inner ? "SAVEPOINT step" : "BEGIN IMMEDIATE");
    this.depth += 1;
    try {
      const value = body();
      if (!inner) this.hooks?.commit();
      this.db.exec(inner ? "RELEASE step" : "COMMIT");
      return value;
    } catch (e) {
      this.db.exec(inner ? "ROLLBACK TO step; RELEASE step" : "ROLLBACK");
      throw e;
    } finally {
      this.depth -= 1;
    }
  }

  close(): void {
    this.db.close();
  }
}
