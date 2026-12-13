// Calls to the paired Mac's API. The main process adds the pairing token and picks the route
// (encrypted direct, then HTTPS); this page only proves it is the Gateway window (bridge.key).
import { bridge } from "../bridge";
import type { BrowserFrame, ImageDataResponse, RemoteThread, ThreadResponse } from "./types";
import { browserFramePath } from "../ui/transcript/browserPreviewLogic";

export class APIError extends Error {
  /** `body`: the error's JSON when the Mac sent one (e.g. Settings' 409 `settings` and 422 `fields`). */
  constructor(message: string, readonly status: number, readonly body?: unknown) {
    super(message);
  }
  /** The Mac couldn't be reached (the main process answers 502/503 for route failures). */
  get isUnreachable(): boolean {
    return this.status === 0 || this.status === 502 || this.status === 503 || this.status === 504;
  }
}

export interface RequestOptions {
  method?: "GET" | "POST" | "PATCH" | "DELETE" | "PUT";
  body?: unknown;
  /** Raw body (chunk uploads); sent as application/octet-stream. */
  raw?: Uint8Array;
  /** Optional extra headers forwarded to the host (bypasses URL-keyed 304 cache to avoid variant collisions). */
  headers?: Record<string, string>;
  timeoutMs?: number;
  /** Adds recentExchanges=3 (session reads and session-returning writes). */
  recent?: boolean;
  signal?: AbortSignal;
  cache?: RequestCache;
}

/**
 * GET answers the Mac tagged (a weak `ETag` of the body), by URL: the next read of that URL sends the tag as
 * `If-None-Match`, and a 304 (no body) reuses the kept text. Polls of an unchanged tab list or Home cost a few
 * hundred bytes instead of the whole answer. Kept in memory only; forgotten when the pairing changes.
 */
const revalidated = new Map<string, { etag: string; text: string }>();
export const REVALIDATED_READS = 16;
/** Larger answers aren't kept (a long tab's history): they're refetched in full. */
export const REVALIDATED_MAX_CHARS = 4 * 1024 * 1024;

export function clearRevalidatedReads(): void {
  revalidated.clear();
}

let activeWrites = 0;
const writeListeners = new Set<(count: number) => void>();
export function onWritesChanged(listener: (count: number) => void): () => void {
  writeListeners.add(listener);
  return () => writeListeners.delete(listener);
}

/** Content reads get longer deadlines, like the Mac client (CantripRemote.swift:1332-1341). */
function defaultTimeout(path: string, method: string, bytes: number): number {
  if (method !== "GET") return bytes > 256 * 1024 ? 60000 : 30000;
  const bare = path.split("?")[0];
  if (/^\/api\/v1\/(maintenance|home|memory|link-previews\/image|map-tile)/.test(bare)) return 25000;
  if (/^\/api\/v1\/sessions\/[^/]+(\/messages\/[^/]+|\/threads\/[^/]+|\/apps\/[^/]+|\/attachments\/.+|\/previews\/.+)?$/.test(bare)) return 25000;
  return 15000;
}

export async function api<T>(path: string, options: RequestOptions = {}): Promise<T> {
  const method = options.method ?? "GET";
  // Long reasoning comes as step titles; its text loads when it's opened (remote.reasoningSteps).
  let url = path + (path.includes("?") ? "&" : "?") + "history=recent&reasoning=summary";
  if (options.recent) url += "&recentExchanges=3";
  const headers: Record<string, string> = { accept: "application/json", "x-cantrip-gateway": bridge.key, ...(options.headers ?? {}) };
  const useRevalidationCache = method === "GET" && (!options.headers || Object.keys(options.headers).length === 0);
  const kept = useRevalidationCache ? revalidated.get(url) : undefined;
  if (kept) headers["if-none-match"] = kept.etag;
  let body: BodyInit | undefined;
  if (options.raw) {
    headers["content-type"] = "application/octet-stream";
    body = options.raw as unknown as BodyInit;
  } else if (options.body !== undefined) {
    headers["content-type"] = "application/json";
    body = JSON.stringify(options.body);
  }
  const controller = new AbortController();
  const bytes = options.raw?.byteLength ?? (typeof body === "string" ? body.length : 0);
  const timer = setTimeout(() => controller.abort(), options.timeoutMs ?? defaultTimeout(path, method, bytes));
  const abort = () => controller.abort();
  if (options.signal?.aborted) abort();
  else options.signal?.addEventListener("abort", abort, { once: true });
  const write = method !== "GET";
  if (write) {
    activeWrites++;
    for (const listener of writeListeners) listener(activeWrites);
  }
  try {
    let response: Response;
    try {
      response = await fetch(url, { method, headers, body, signal: controller.signal, cache: options.cache });
    } catch (error) {
      if (controller.signal.aborted) {
        throw new APIError(write ? "The Mac didn't answer in time. Check before trying again; it may have gone through." : "The Mac didn't answer in time.", 0);
      }
      throw new APIError((error as Error).message || "Couldn't reach the Mac.", 0);
    }
    const notModified = response.status === 304 && kept !== undefined;
    const text = notModified ? kept.text : await response.text();
    if (useRevalidationCache) keepRead(url, response, text, notModified ? kept.etag : undefined);
    let data: unknown = null;
    if (text) {
      try { data = JSON.parse(text); } catch { data = null; }
    }
    if (!response.ok && !notModified) {
      const message = (data as { error?: string } | null)?.error ?? `The Mac answered with HTTP ${response.status}.`;
      throw new APIError(message, response.status, data ?? undefined);
    }
    return data as T;
  } finally {
    clearTimeout(timer);
    options.signal?.removeEventListener("abort", abort);
    if (write) {
      activeWrites--;
      for (const listener of writeListeners) listener(activeWrites);
    }
  }
}

/** `keptTag`: the tag a 304 confirmed (it may not repeat the header). */
function keepRead(url: string, response: Response, text: string, keptTag: string | undefined): void {
  const etag = response.headers?.get?.("etag") ?? keptTag;
  revalidated.delete(url);
  if (!etag || !(response.ok || keptTag) || !text || text.length > REVALIDATED_MAX_CHARS) return;
  revalidated.set(url, { etag, text });
  while (revalidated.size > REVALIDATED_READS) revalidated.delete(revalidated.keys().next().value!);
}

export function pathComponent(value: string): string {
  return encodeURIComponent(value);
}

// MARK: Threads (Cantrip Home thread tags)

export function threadPath(sessionID: string, threadID: string, before?: string): string {
  const path = `/api/v1/sessions/${pathComponent(sessionID)}/threads/${pathComponent(threadID)}`;
  return before ? `${path}?before=${encodeURIComponent(before)}` : path;
}

/** A thread: its prompt and the messages in it (only those before `before` when given); works while its prompt is in history not loaded yet. */
export async function thread(sessionID: string, threadID: string, before?: string): Promise<RemoteThread> {
  const data = await api<ThreadResponse>(threadPath(sessionID, threadID, before));
  const value = data?.thread;
  if (!value?.prompt || typeof value.prompt.text !== "string") throw new APIError("The Mac sent an incomplete thread.", 200);
  return { ...value, messages: Array.isArray(value.messages) ? value.messages : [], hasEarlier: value.hasEarlier === true };
}

/** A child tab's full conversation (messages + generated images), read without restoring a closed tab. */
export async function childConversation(parentID: string, childID: string): Promise<import("./types").RemoteChildConversation> {
  const path = `/api/v1/sessions/${pathComponent(parentID)}/children/${pathComponent(childID)}/conversation`;
  const data = await api<import("./types").ChildConversationResponse>(path);
  const value = data?.conversation;
  if (!value || !Array.isArray(value.messages)) throw new APIError("The Mac sent an incomplete child conversation.", 200);
  return value;
}

// MARK: Images (JSON with base64 JPEG), cached as data URLs so re-renders never refetch.

const imageCache = new Map<string, string>();
const imageLoads = new Map<string, Promise<string>>();

export function imagePath(sessionID: string, imageID: string, full: boolean): string {
  const prefix = imageID.startsWith("previews/") ? "" : "attachments/";
  return `/api/v1/sessions/${pathComponent(sessionID)}/${prefix}${imageID.split("/").map(pathComponent).join("/")}${full ? "" : "/thumbnail"}`;
}

export function cachedImage(key: string): string | undefined {
  return imageCache.get(key);
}

export function loadImage(sessionID: string, imageID: string, full = false): Promise<string> {
  const key = `${sessionID}:${imageID}:${full ? "full" : "thumb"}`;
  const cached = imageCache.get(key);
  if (cached) return Promise.resolve(cached);
  const pending = imageLoads.get(key);
  if (pending) return pending;
  const load = api<ImageDataResponse>(imagePath(sessionID, imageID, full))
    .then((data) => {
      const url = `data:${(data as { mimeType?: string }).mimeType ?? "image/jpeg"};base64,${data.data}`;
      imageCache.delete(key);
      imageCache.set(key, url);
      while (imageCache.size > 60) imageCache.delete(imageCache.keys().next().value!);
      return url;
    })
    .finally(() => imageLoads.delete(key));
  imageLoads.set(key, load);
  return load;
}

/**
 * A frame of the agent-only Chrome on the Mac (view only; never cached). With `after` the Mac holds the request until
 * the page changes (up to about 8 s), so it gets a longer timeout.
 */
export function browserFrame(width: number, after?: number): Promise<BrowserFrame> {
  return api<BrowserFrame>(browserFramePath(width, after), { timeoutMs: 20000 });
}

/** Loads a cached public link preview image (`GET /api/v1/link-previews/image?id=...`) as a data URL. */
export function loadLinkPreviewImage(imageID: string): Promise<string> {
  const key = `link-preview:${imageID}`;
  const cached = imageCache.get(key);
  if (cached) return Promise.resolve(cached);
  const pending = imageLoads.get(key);
  if (pending) return pending;
  const load = api<ImageDataResponse>(`/api/v1/link-previews/image?id=${encodeURIComponent(imageID)}`)
    .then((data) => {
      const url = `data:image/jpeg;base64,${data.data}`;
      imageCache.delete(key);
      imageCache.set(key, url);
      while (imageCache.size > 60) imageCache.delete(imageCache.keys().next().value!);
      return url;
    })
    .finally(() => imageLoads.delete(key));
  imageLoads.set(key, load);
  return load;
}

/** Loads a cached OpenStreetMap raster tile (`GET /api/v1/map-tile?z=...&x=...&y=...&format=json`) as a data URL. */
export function loadMapTile(z: number, x: number, y: number): Promise<string> {
  const key = `map-tile:${z}/${x}/${y}`;
  const cached = imageCache.get(key);
  if (cached) return Promise.resolve(cached);
  const pending = imageLoads.get(key);
  if (pending) return pending;
  const load = api<ImageDataResponse>(`/api/v1/map-tile?z=${z}&x=${x}&y=${y}&format=json`)
    .then((data) => {
      const url = `data:image/png;base64,${data.data}`;
      imageCache.delete(key);
      imageCache.set(key, url);
      while (imageCache.size > 80) imageCache.delete(imageCache.keys().next().value!);
      return url;
    })
    .finally(() => imageLoads.delete(key));
  imageLoads.set(key, load);
  return load;
}

export function base64ToBytes(value: string): Uint8Array {
  const binary = atob(value);
  const bytes = new Uint8Array(binary.length);
  for (let index = 0; index < binary.length; index++) bytes[index] = binary.charCodeAt(index);
  return bytes;
}

export function bytesToBase64(bytes: Uint8Array): string {
  let result = "";
  for (let index = 0; index < bytes.length; index += 0x8000) {
    result += String.fromCharCode(...bytes.subarray(index, index + 0x8000));
  }
  return btoa(result);
}

// MARK: Goal-Driven Autonomy (Goals, Decisions, Resource Leases)

function revPath(base: string, revision: string | null | undefined): string {
  return revision ? `${base}?revision=${encodeURIComponent(revision)}` : base;
}

export function homeGoals(revision?: string | null): Promise<import("./types").GoalsResponse> {
  return api<import("./types").GoalsResponse>(revPath("/api/v1/home/goals", revision));
}

export function goalAction(id: string, action: string, reason?: string): Promise<import("./types").GoalsResponse> {
  const path = `/api/v1/home/goals/${pathComponent(id)}/${pathComponent(action)}`;
  return api<import("./types").GoalsResponse>(path, { method: "POST", body: reason ? { reason } : undefined });
}

export function captureGoalTelemetry(id: string, milestoneID?: string): Promise<import("./types").GoalsResponse> {
  const path = `/api/v1/home/goals/${pathComponent(id)}/telemetry`;
  return api<import("./types").GoalsResponse>(path, { method: "POST", body: milestoneID ? { milestoneID } : undefined });
}

export function homeDecisions(revision?: string | null): Promise<import("./types").DecisionsResponse> {
  return api<import("./types").DecisionsResponse>(revPath("/api/v1/home/decisions", revision));
}

export function resolveDecision(id: string, optionID: string, source: string): Promise<import("./types").DecisionsResponse> {
  const path = `/api/v1/home/decisions/${pathComponent(id)}/resolve`;
  return api<import("./types").DecisionsResponse>(path, { method: "POST", body: { optionID, source } });
}

export function homeLeases(revision?: string | null): Promise<import("./types").LeasesResponse> {
  return api<import("./types").LeasesResponse>(revPath("/api/v1/home/leases", revision));
}

export function releaseLease(id: string): Promise<import("./types").LeasesResponse> {
  const path = `/api/v1/home/leases/${pathComponent(id)}/release`;
  return api<import("./types").LeasesResponse>(path, { method: "POST" });
}
