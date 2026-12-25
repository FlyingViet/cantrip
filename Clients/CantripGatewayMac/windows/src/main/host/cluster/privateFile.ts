// A file only this user reads, replaced whole.
import { renameSync, writeFileSync } from "node:fs";

export function writePrivate(path: string, text: string): void {
  const tmp = `${path}.${process.pid}.tmp`;
  writeFileSync(tmp, text, { mode: 0o600 });
  renameSync(tmp, path);
}
