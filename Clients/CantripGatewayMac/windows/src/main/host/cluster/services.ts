// Services that follow health (design sections 5, 7 and 16, phase 4): what each one needs, where its
// data lives, and which device runs it. Mirrors ClusterServices.swift; both are checked against
// Tests/Fixtures/cluster/services.json. A row exists only for a service the owner registered.
// Services run on Macs: a Windows host keeps the registry, places and shows them, and runs none.
import { hashHex } from "./crypto";
import { ClusterError } from "./errors";
import type { ClusterKernel } from "./kernel";
import { eligible, place, type PlacementDevice, type WorkUnit } from "./placement";

export interface ServiceData {
  /** none: nothing to keep. shared: folders every host reads. folder: moves with the service. device: never leaves one device. */
  kind: "none" | "shared" | "folder" | "device";
  path?: string;
  paths?: string[];
  device?: string;
}

export interface ServiceDefinition {
  title: string;
  /** Where clients find it, on the coordinator's own loopback address. It never changes with a move. */
  port: number;
  command?: string;
  args: string[];
  cwd?: string;
  env: Record<string, string>;
  requires: string[];
  minFreeRamGB?: number;
  health: string;
  data: ServiceData;
}

export type ServiceState = "waiting" | "starting" | "running" | "moving" | "no-host" | "off";

export interface ServicePlacement {
  name: string;
  /** Empty while no device has it. */
  deviceId: string;
  epoch: number;
  state: ServiceState;
  detail: string;
  since: number;
  /** The device whose data folder is the newest; empty when that is the coordinator's copy. */
  holder: string;
  copiedAt: number;
}

/** The signed setting that carries the registry's digest. */
export const SERVICES_KEY = "services.registry";
export const MODEL_API = "model-api";

export const SERVICE_TABLES = `
  CREATE TABLE IF NOT EXISTS services (name TEXT PRIMARY KEY, device_id TEXT NOT NULL, epoch INTEGER NOT NULL, state TEXT NOT NULL,
    detail TEXT NOT NULL, since INTEGER NOT NULL, holder TEXT NOT NULL, copied_at INTEGER NOT NULL);
`;

const byBytes = (a: string, b: string): number => Buffer.compare(Buffer.from(a), Buffer.from(b));
const text = (v: unknown): v is string => typeof v === "string";
const texts = (v: unknown): v is string[] => Array.isArray(v) && v.every(text);

/** Why this registry can't be used, or null. */
export function servicesProblem(all: Record<string, ServiceDefinition>): string | null {
  const ports = new Map<number, string>();
  for (const name of Object.keys(all).sort(byBytes)) {
    const d = all[name];
    if (!/^[a-z0-9][a-z0-9-]{0,31}$/.test(name)) return "A service name is 1-32 small letters, digits and dashes.";
    if (name === MODEL_API) return `${name} is Cantrip's own service.`;
    // eslint-disable-next-line no-control-regex
    if (!d.title || [...d.title].length > 60 || /[\u0000-\u001f]/.test(d.title)) return `${name} needs a title of at most 60 characters.`;
    if (!(d.port >= 1024 && d.port <= 65535)) return `${name} needs a port from 1024 to 65535.`;
    const other = ports.get(d.port);
    if (other) return `${other} and ${name} have the same port.`;
    ports.set(d.port, name);
    if (!d.command) return `${name} names no program.`;
    if (!d.health.startsWith("/") || /\s/.test(d.health)) return `${name}'s health address must be a path.`;
    if (d.data.kind === "shared" && !d.data.paths?.length) return `${name} names no shared folder.`;
    if (d.data.kind === "folder" && (d.data.path ?? "").split("/").filter(Boolean).length < 2) return `${name} needs a data folder of its own.`;
    if (d.data.kind === "device" && !d.data.device) return `${name} doesn't say which device keeps its data.`;
  }
  return null;
}

function definition(v: unknown): ServiceDefinition | null {
  if (!v || typeof v !== "object" || Array.isArray(v)) return null;
  const o = v as Record<string, unknown>;
  const data = (o.data ?? { kind: "none" }) as Record<string, unknown>;
  const optional = (x: unknown, ok: (y: unknown) => boolean): boolean => x === undefined || x === null || ok(x);
  const env = (o.env ?? {}) as Record<string, unknown>;
  if (!text(o.title) || !Number.isInteger(o.port)) return null;
  if (!optional(o.command, text) || !optional(o.args, texts) || !optional(o.cwd, text) || !optional(o.requires, texts) || !optional(o.health, text)) return null;
  if (!optional(o.minFreeRamGB, (x) => typeof x === "number") || typeof env !== "object" || Array.isArray(env) || !Object.values(env).every(text)) return null;
  if (typeof data !== "object" || !["none", "shared", "folder", "device"].includes(String(data.kind))) return null;
  if (!optional(data.path, text) || !optional(data.paths, texts) || !optional(data.device, text)) return null;
  return {
    title: o.title, port: o.port as number, command: (o.command as string) ?? undefined, args: (o.args as string[]) ?? [], cwd: (o.cwd as string) ?? undefined,
    env: env as Record<string, string>, requires: (o.requires as string[]) ?? [], minFreeRamGB: (o.minFreeRamGB as number) ?? undefined,
    health: (o.health as string) ?? "/", data: data as unknown as ServiceData,
  };
}

export function parseServices(body: string): Record<string, ServiceDefinition> | null {
  let raw: unknown;
  try {
    raw = JSON.parse(body);
  } catch {
    return null;
  }
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return null;
  const all: Record<string, ServiceDefinition> = {};
  for (const [name, v] of Object.entries(raw)) {
    const d = definition(v);
    if (!d) return null;
    all[name] = d;
  }
  return servicesProblem(all) === null ? all : null;
}

/** What a device needs to run it; the device's own check says `service:<name>`. */
export function serviceWork(name: string, d: ServiceDefinition): WorkUnit {
  return { kind: "service", requires: [...d.requires, `service:${name}`], minFreeRamGB: d.minFreeRamGB };
}

export interface ServiceChoice {
  device: string | null;
  /** Why each device can't take it. */
  reasons: Record<string, string>;
}

export interface ChoiceOptions {
  offline?: Set<string>;
  exclusive?: Set<string>;
  not?: Record<string, string>;
  only?: string;
  prefer?: string;
}

function plain(reason: string, name: string): string {
  if (reason === `missing service:${name}`) return "doesn't have its program or folders";
  if (reason.startsWith("missing ")) return `has no ${reason.slice("missing ".length)}`;
  if (reason.startsWith("state ")) return `is ${reason.slice("state ".length)}`;
  if (reason === "exclusive lease held") return "is running a benchmark";
  if (reason === "no service role") return "doesn't host services";
  return reason === "not enough free memory" ? "has too little free memory" : reason;
}

/** The device to run it on. */
export function chooseServiceHost(devices: PlacementDevice[], name: string, d: ServiceDefinition, o: ChoiceOptions = {}): ServiceChoice {
  const work = serviceWork(name, d);
  const bound = d.data.kind === "device" ? d.data.device : o.only;
  const exclusive = o.exclusive ?? new Set<string>();
  const reasons: Record<string, string> = {};
  for (const device of devices) {
    if (bound !== undefined && device.id !== bound) reasons[device.id] = "doesn't have its data";
    else if (device.tier !== "member") reasons[device.id] = "is a Linux member";
    else if (o.offline?.has(device.id)) reasons[device.id] = "is offline";
    else if (o.not?.[device.id] !== undefined) reasons[device.id] = o.not[device.id];
    else {
      const reason = eligible(device, work, exclusive);
      if (reason) reasons[device.id] = plain(reason, name);
    }
  }
  const fit = devices.filter((x) => reasons[x.id] === undefined);
  if (o.prefer !== undefined && fit.some((x) => x.id === o.prefer)) return { device: o.prefer, reasons };
  return { device: place(fit, work, exclusive).deviceId, reasons };
}

/** "No eligible host: desk-b has no xcode; laptop is offline" */
export function noHost(choice: ServiceChoice, names: Record<string, string>): string {
  const why = Object.keys(choice.reasons).sort(byBytes).map((id) => `${names[id] ?? id} ${choice.reasons[id]}`);
  return `No eligible host${why.length ? `: ${why.join("; ")}` : ""}`;
}

// ---- the kernel's rows ----

type Row = Record<string, unknown>;

export function services(k: ClusterKernel): ServicePlacement[] {
  return (k.db.prepare("SELECT * FROM services ORDER BY name").all() as Row[]).map((r) => ({
    name: String(r.name), deviceId: String(r.device_id), epoch: Number(r.epoch), state: String(r.state) as ServiceState,
    detail: String(r.detail), since: Number(r.since), holder: String(r.holder), copiedAt: Number(r.copied_at),
  }));
}

/** The registry an owner signed, checked again here. */
export function serviceRegistry(k: ClusterKernel): Record<string, ServiceDefinition> {
  const row = k.settingRows().find((r) => r.key === SERVICES_KEY);
  if (!row || k.verifySignedSettings([row]).length) return {};
  const body = k.blob(row.value);
  return body !== null && hashHex(body) === row.value ? (parseServices(body) ?? {}) : {};
}

const usedEpoch = (k: ClusterKernel, name: string): number => Number((k.db.prepare("SELECT value FROM meta WHERE key = ?").get(`service_epoch.${name}`) as Row | undefined)?.value ?? 0);

/** One row per registered service. A name used before continues its numbers. */
export function syncServices(k: ClusterKernel, names: Set<string>, now: number): void {
  const known = new Map(services(k).map((s) => [s.name, s]));
  for (const name of names) {
    if (known.has(name)) continue;
    k.db.prepare("INSERT INTO services (name, device_id, epoch, state, detail, since, holder, copied_at) VALUES (?, '', ?, 'waiting', '', ?, ?, 0)").run(name, usedEpoch(k, name), now, k.coordinatorId ?? "");
  }
  for (const [name, s] of known) {
    if (names.has(name)) continue;
    k.db.prepare("INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value").run(`service_epoch.${name}`, String(s.epoch + 1));
    k.db.prepare("DELETE FROM services WHERE name = ?").run(name);
  }
}

/** Gives a service to a device, or to none: only from the epoch the caller saw, so of two moves one wins. */
export function assignService(k: ClusterKernel, name: string, epoch: number, to: string, state: ServiceState, now: number, detail = ""): number {
  k.db.exec("BEGIN IMMEDIATE");
  try {
    if (to) {
      const d = k.device(to);
      if (!d || d.state === "removed") throw new ClusterError("not-found", "No such device.", 404);
      if (d.tier !== "member" || !d.roles.includes("service") || d.state !== "ready") throw new ClusterError("not-placeable", `${d.name} takes no services (${d.state}).`, 409);
    }
    const r = k.db.prepare("UPDATE services SET device_id = ?, epoch = epoch + 1, state = ?, detail = ?, since = ?, holder = CASE WHEN ? = '' THEN holder ELSE ? END WHERE name = ? AND epoch = ?")
      .run(to, state, detail, now, to, to, name, epoch);
    if (Number(r.changes) !== 1) throw new ClusterError("stale-service", "This service moved in the meantime.", 409);
    k.db.exec("COMMIT");
    return epoch + 1;
  } catch (e) {
    k.db.exec("ROLLBACK");
    throw e;
  }
}

export function hasServices(k: ClusterKernel, deviceId: string): boolean {
  return services(k).some((s) => s.deviceId === deviceId && s.state !== "off");
}

/** Takes a device's services away at once: it was removed, or its drain ran out. */
export function releaseServices(k: ClusterKernel, deviceId: string, now: number): void {
  k.db.prepare("UPDATE services SET device_id = '', epoch = epoch + 1, state = CASE WHEN state = 'off' THEN 'off' ELSE 'waiting' END, detail = '', since = ? WHERE device_id = ?").run(now, deviceId);
}
