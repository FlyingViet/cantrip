// Which device runs a tab, and which repositories the devices share (design sections 6.1, 7.3 and 9).
// Mirrors ClusterSessions.swift; both follow the `sessions` and `remotes` cases in parity.json. A row
// holds an opaque ID, a device and an epoch: never a title or any text. No row means the coordinator
// runs the tab, as before there was a cluster.
import type { ClusterKernel } from "./kernel";
import { ClusterError } from "./errors";
import { checkProtocol, CLUSTER_PROTOCOL_VERSION } from "./protocol";

export const SESSION_TABLES = `
  CREATE TABLE IF NOT EXISTS sessions (id TEXT PRIMARY KEY, device_id TEXT NOT NULL, epoch INTEGER NOT NULL, state TEXT NOT NULL);
  CREATE TABLE IF NOT EXISTS repositories (key TEXT PRIMARY KEY, remote TEXT NOT NULL);
  CREATE TABLE IF NOT EXISTS repository_paths (key TEXT NOT NULL, device_id TEXT NOT NULL, path TEXT NOT NULL, PRIMARY KEY (key, device_id));
`;

export interface SessionPlacement {
  id: string;
  deviceId: string;
  epoch: number;
  closed: boolean;
}

type Row = Record<string, unknown>;

const placement = (r: Row): SessionPlacement => ({ id: String(r.id), deviceId: String(r.device_id), epoch: Number(r.epoch), closed: r.state === "closed" });

/** `host/owner/name`, the same for every address of one repository, and an address without credentials. Null for a folder on one device. */
export function repositoryRemote(text: string): { key: string; remote: string } | null {
  const url = text.trim();
  // eslint-disable-next-line no-control-regex
  if (!url || /[\u0000-\u001f]/.test(url) || url.startsWith("-")) return null;
  let host: string;
  let path: string;
  let prefix: string;
  const scheme = /^([^:/]*):\/\//.exec(url);
  if (scheme) {
    const name = scheme[1].toLowerCase();
    if (!["https", "http", "ssh", "git"].includes(name)) return null;
    let rest = url.slice(scheme[0].length);
    let user = "";
    const slash0 = rest.indexOf("/");
    const at = rest.slice(0, slash0 < 0 ? rest.length : slash0).lastIndexOf("@");
    if (at >= 0) {
      user = rest.slice(0, at).split(":")[0];
      rest = rest.slice(at + 1);
    }
    const slash = rest.indexOf("/");
    if (slash < 0) return null;
    host = rest.slice(0, slash).toLowerCase();
    path = rest.slice(slash + 1);
    prefix = `${name}://${name === "ssh" && user ? `${user}@` : ""}${host}/`;
  } else {
    const colon = url.indexOf(":");
    if (colon < 0 || url.slice(0, colon).includes("/")) return null;
    const authority = url.slice(0, colon);
    const at = authority.lastIndexOf("@");
    host = authority.slice(at + 1).toLowerCase();
    path = url.slice(colon + 1);
    prefix = `${at >= 0 ? `${authority.slice(0, at)}@` : ""}${host}:`;
  }
  // `ext::command` and the like make git run something; one letter is a Windows drive.
  if (!/^([a-z]+:\/\/)?([A-Za-z0-9._-]+@)?[a-z0-9.-]{2,}(:[0-9]+)?[:/]$/.test(prefix) || path.startsWith(":") || /[?#\s\\]/.test(path)) return null;
  const name = path.replace(/^\/+/, "").replace(/\/+$/, "").replace(/\.git$/, "");
  if (!host || !name) return null;
  const plainHost = host.replace(/:[0-9]+$/, "");
  return { key: `${plainHost}/${plainHost === "github.com" ? name.toLowerCase() : name}`, remote: prefix + path };
}

export function session(k: ClusterKernel, id: string): SessionPlacement {
  const row = k.db.prepare("SELECT * FROM sessions WHERE id = ?").get(id) as Row | undefined;
  return row ? placement(row) : { id, deviceId: k.coordinatorId ?? "", epoch: 0, closed: false };
}

export function placedSessions(k: ClusterKernel): SessionPlacement[] {
  return (k.db.prepare("SELECT * FROM sessions WHERE state = 'open' AND device_id <> ? ORDER BY id").all(k.coordinatorId ?? "") as Row[]).map(placement);
}

/** Only from the device and epoch the caller saw, so of two moves one wins. */
export function moveSession(k: ClusterKernel, id: string, from: string, to: string, epoch: number): number {
  if (!/^[A-Za-z0-9-]{1,64}$/.test(id)) throw new ClusterError("bad-session", "Malformed tab ID.");
  k.db.exec("BEGIN IMMEDIATE");
  try {
    const target = k.device(to);
    if (!target || target.state === "removed") throw new ClusterError("unknown-device", `No current member named ${to}.`, 404);
    const current = session(k, id);
    if (current.deviceId !== from || current.epoch !== epoch || current.closed) throw new ClusterError("stale-session", "This tab was moved or closed in the meantime.", 409);
    if (to === from) throw new ClusterError("same-device", `This tab already runs on ${target.name}.`, 409);
    if (target.state !== "ready") throw new ClusterError("not-placeable", `${target.name} takes no new work (${target.state}).`, 409);
    if (!checkProtocol(CLUSTER_PROTOCOL_VERSION, target.protocol, target.name).ok) throw new ClusterError("not-placeable", `Update Cantrip on ${target.name} first.`, 409);
    k.db
      .prepare("INSERT INTO sessions (id, device_id, epoch, state) VALUES (?, ?, ?, 'open') ON CONFLICT(id) DO UPDATE SET device_id = excluded.device_id, epoch = excluded.epoch")
      .run(id, to, epoch + 1);
    k.db.exec("COMMIT");
    return epoch + 1;
  } catch (e) {
    k.db.exec("ROLLBACK");
    throw e;
  }
}

/** Whoever acts for a tab must be the device that runs it now, under the newest epoch. */
export function checkSession(k: ClusterKernel, id: string, deviceId: string, epoch: number): void {
  const current = session(k, id);
  if (current.deviceId !== deviceId || current.epoch !== epoch || current.closed) throw new ClusterError("stale-session", "This tab no longer runs on this device.", 409);
}

export function setSessionClosed(k: ClusterKernel, id: string, closed: boolean): void {
  k.db.prepare("UPDATE sessions SET state = ? WHERE id = ?").run(closed ? "closed" : "open", id);
}

/** A removed device's tabs go back to the coordinator, one epoch on. */
export function returnSessions(k: ClusterKernel, deviceId: string): void {
  k.db.prepare("UPDATE sessions SET device_id = ?, epoch = epoch + 1 WHERE device_id = ?").run(k.coordinatorId ?? "", deviceId);
  k.db.prepare("DELETE FROM repository_paths WHERE device_id = ?").run(deviceId);
}

export function recordRepository(k: ClusterKernel, key: string, remote: string | null, deviceId: string, path: string): void {
  const clean = remote ? repositoryRemote(remote)?.remote : undefined;
  if (clean) k.db.prepare("INSERT INTO repositories (key, remote) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET remote = excluded.remote").run(key, clean);
  k.db.prepare("INSERT INTO repository_paths (key, device_id, path) VALUES (?, ?, ?) ON CONFLICT(key, device_id) DO UPDATE SET path = excluded.path").run(key, deviceId, path);
}

export function repository(k: ClusterKernel, key: string): { remote: string | null; paths: Record<string, string> } {
  const row = k.db.prepare("SELECT remote FROM repositories WHERE key = ?").get(key) as Row | undefined;
  const rows = k.db.prepare("SELECT device_id, path FROM repository_paths WHERE key = ?").all(key) as Row[];
  return { remote: row ? String(row.remote) : null, paths: Object.fromEntries(rows.map((r) => [String(r.device_id), String(r.path)])) };
}
