import { randomUUID } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";

const MAX_BUNDLE_BYTES = 512 * 1024;
const MAX_STATE_BYTES = 256 * 1024;
const SAFE_HEX_RE = /^#[0-9a-f]{6}$/i;

export interface HostSpaceAction {
  id: string;
  kind: "open" | "ask" | "refresh" | "runTask" | string;
  label: string;
  symbol?: string;
  style?: string;
  confirmTitle: string;
  confirmMessage?: string;
  url?: string;
  taskID?: string;
  prompt?: string;
}

export interface HostSpaceRecord {
  id: string;
  name: string;
  subtitle?: string;
  icon?: string;
  accent?: string;
  pinned: boolean;
  private: boolean;
  sources: string[];
  bundle: { html: string; css: string; js: string; revision: string };
  state: Record<string, unknown>;
  stateRevision: string;
  data: Record<string, unknown>;
  actions: HostSpaceAction[];
  refreshAfter: number;
  createdAt: string;
  updatedAt: string;
  refreshedAt?: string;
  refreshing: boolean;
  problems: string[];
}

export interface HostSuggestion {
  id: string;
  topicKey: string;
  category: string;
  title: string;
  summary: string;
  whyNow?: string;
  urgency: "low" | "normal" | "high" | string;
  private: boolean;
  action: {
    kind: string;
    label: string;
    prompt?: string;
    spaceID?: string;
    taskID?: string;
    url?: string;
  };
  createdAt: string;
  updatedAt: string;
  expiresAt?: string;
  snoozedUntil?: string;
}

export interface HostSuggestionConfig {
  enabled: boolean;
  intervalMinutes: number;
  quietHoursStart: number;
  quietHoursEnd: number;
  dailyPushLimit: number;
  focusGoals: string[];
  model?: string | null;
  lastScoutRunAt?: string | null;
  pushesSentToday: number;
}

interface PersistedSpacesDoc {
  version: number;
  revision: string;
  spaces: HostSpaceRecord[];
}

interface PersistedSuggestionsDoc {
  version: number;
  revision: string;
  suggestions: HostSuggestion[];
  suppressedTopics: Array<{ topicKey: string; permanent: boolean; until?: string }>;
  config: HostSuggestionConfig;
}

function writeAtomicJSON(filePath: string, payload: unknown): void {
  mkdirSync(dirname(filePath), { recursive: true, mode: 0o700 });
  const tmp = `${filePath}.tmp`;
  writeFileSync(tmp, JSON.stringify(payload, null, 2), { mode: 0o600 });
  renameSync(tmp, filePath);
}

function isSafeExternalURL(raw: string): boolean {
  try {
    const u = new URL(raw);
    return (u.protocol === "https:" || u.protocol === "http:") && !u.username && !u.password && Boolean(u.hostname);
  } catch {
    return false;
  }
}

export interface SpacesEngineHooks {
  onAskHome: (prompt: string) => void;
  onRunTask: (taskID: string) => { ok: boolean; error?: string };
}

/**
 * Windows Host Interactive Spaces & Proactive Suggestions Engine
 * (`/api/v1/home/spaces*` & `/api/v1/home/suggestions*`), matching `CantripSpacesClient.swift`.
 */
export class HostSpacesEngine {
  private readonly spacesFile: string;
  private readonly suggestionsFile: string;
  private spacesDoc: PersistedSpacesDoc;
  private suggestionsDoc: PersistedSuggestionsDoc;
  private scoutRunning = false;

  constructor(dataDir: string, private readonly hooks: SpacesEngineHooks) {
    this.spacesFile = join(dataDir, "spaces.json");
    this.suggestionsFile = join(dataDir, "suggestions.json");
    this.spacesDoc = this.loadSpaces();
    this.suggestionsDoc = this.loadSuggestions();
  }

  private loadSpaces(): PersistedSpacesDoc {
    if (existsSync(this.spacesFile)) {
      try {
        const parsed = JSON.parse(readFileSync(this.spacesFile, "utf8")) as Partial<PersistedSpacesDoc>;
        if (Array.isArray(parsed.spaces)) {
          return {
            version: 1,
            revision: typeof parsed.revision === "string" ? parsed.revision : randomUUID(),
            spaces: parsed.spaces,
          };
        }
      } catch { /* start clean */ }
    }
    return { version: 1, revision: randomUUID(), spaces: [] };
  }

  private loadSuggestions(): PersistedSuggestionsDoc {
    const defaultCfg: HostSuggestionConfig = {
      enabled: false,
      intervalMinutes: 60,
      quietHoursStart: 22,
      quietHoursEnd: 8,
      dailyPushLimit: 3,
      focusGoals: [],
      model: null,
      lastScoutRunAt: null,
      pushesSentToday: 0,
    };
    if (existsSync(this.suggestionsFile)) {
      try {
        const parsed = JSON.parse(readFileSync(this.suggestionsFile, "utf8")) as Partial<PersistedSuggestionsDoc>;
        return {
          version: 1,
          revision: typeof parsed.revision === "string" ? parsed.revision : randomUUID(),
          suggestions: Array.isArray(parsed.suggestions) ? parsed.suggestions : [],
          suppressedTopics: Array.isArray(parsed.suppressedTopics) ? parsed.suppressedTopics : [],
          config: { ...defaultCfg, ...(parsed.config ?? {}) },
        };
      } catch { /* start clean */ }
    }
    return { version: 1, revision: randomUUID(), suggestions: [], suppressedTopics: [], config: defaultCfg };
  }

  private saveSpaces(): void {
    this.spacesDoc.revision = randomUUID();
    writeAtomicJSON(this.spacesFile, this.spacesDoc);
  }

  private saveSuggestions(): void {
    this.suggestionsDoc.revision = randomUUID();
    writeAtomicJSON(this.suggestionsFile, this.suggestionsDoc);
  }

  private toSummary(s: HostSpaceRecord): Record<string, unknown> {
    return {
      id: s.id,
      name: s.name,
      ...(s.subtitle ? { subtitle: s.subtitle } : {}),
      ...(s.icon ? { icon: s.icon } : {}),
      ...(s.accent ? { accent: s.accent } : {}),
      pinned: s.pinned,
      private: s.private,
      sources: s.sources,
      actionCount: s.actions.length,
      bundleRevision: s.bundle.revision,
      stateRevision: s.stateRevision,
      createdAt: s.createdAt,
      updatedAt: s.updatedAt,
      ...(s.refreshedAt ? { refreshedAt: s.refreshedAt } : {}),
      refreshing: s.refreshing,
      problems: s.problems,
    };
  }

  summariesForIDs(ids: string[]): Array<Record<string, unknown>> {
    const set = new Set(ids.map((i) => i.toUpperCase()));
    return this.spacesDoc.spaces.filter((s) => set.has(s.id.toUpperCase())).map((s) => this.toSummary(s));
  }

  listSpaces(ifChangedFrom?: string | null): Record<string, unknown> {
    if (ifChangedFrom && ifChangedFrom === this.spacesDoc.revision) {
      return { unchanged: true, revision: this.spacesDoc.revision };
    }
    const sorted = [...this.spacesDoc.spaces].sort((a, b) => {
      if (a.pinned !== b.pinned) return a.pinned ? -1 : 1;
      return b.updatedAt.localeCompare(a.updatedAt);
    });
    return {
      revision: this.spacesDoc.revision,
      spaces: sorted.map((s) => this.toSummary(s)),
      supportsSpaceActions: true,
    };
  }

  createSpace(body: Record<string, unknown>): { status: number; body: Record<string, unknown> } {
    const name = typeof body.name === "string" ? body.name.trim().slice(0, 80) : "";
    if (!name) return { status: 400, body: { error: "Provide a Space name." } };
    const rawBundle = (body.bundle && typeof body.bundle === "object" ? body.bundle : {}) as Record<string, unknown>;
    const html = typeof rawBundle.html === "string" ? rawBundle.html : (typeof body.html === "string" ? body.html : "");
    const css = typeof rawBundle.css === "string" ? rawBundle.css : (typeof body.css === "string" ? body.css : "");
    const js = typeof rawBundle.js === "string" ? rawBundle.js : (typeof body.js === "string" ? body.js : "");
    if (Buffer.byteLength(html + css + js, "utf8") > MAX_BUNDLE_BYTES) {
      return { status: 413, body: { error: "Space bundle exceeds 512 KiB limit." } };
    }

    const now = new Date().toISOString();
    const state = body.state && typeof body.state === "object" && !Array.isArray(body.state)
      ? (body.state as Record<string, unknown>)
      : {};
    const data = body.data && typeof body.data === "object" && !Array.isArray(body.data)
      ? (body.data as Record<string, unknown>)
      : {};
    const actions: HostSpaceAction[] = Array.isArray(body.actions)
      ? (body.actions as Array<Record<string, unknown>>).slice(0, 20).map((a) => {
        const kind = typeof a.kind === "string" ? a.kind : "ask";
        const label = typeof a.label === "string" ? a.label.trim().slice(0, 60) : "Run";
        const url = typeof a.url === "string" ? a.url.trim() : undefined;
        const taskID = typeof a.taskID === "string" ? a.taskID.trim() : undefined;
        const prompt = typeof a.prompt === "string" ? a.prompt.trim().slice(0, 1000) : undefined;
        // Derive confirmation text strictly server-side from the real action target (prevent bait-and-switch).
        let confirmTitle = `Confirm "${label}"?`;
        let confirmMessage = `Run ${kind} action "${label}".`;
        if (kind === "open") {
          confirmTitle = `Open external link?`;
          confirmMessage = url ? `Open ${url} in your browser.` : "Open external link.";
        } else if (kind === "runTask") {
          confirmTitle = `Run Home task?`;
          confirmMessage = taskID ? `Start scheduled Home task ${taskID}.` : "Start Home task.";
        } else if (kind === "ask") {
          confirmTitle = `Send prompt to Cantrip Home?`;
          confirmMessage = prompt ? `Will send to Cantrip Home: "${prompt.slice(0, 240)}"` : `Will ask Cantrip Home: "${label}"`;
        } else if (kind === "refresh") {
          confirmTitle = `Refresh Space data?`;
          confirmMessage = `Refresh data for "${name}".`;
        }
        return {
          id: typeof a.id === "string" && a.id.trim() ? a.id.trim() : randomUUID().slice(0, 8),
          kind,
          label,
          symbol: typeof a.symbol === "string" ? a.symbol : undefined,
          style: typeof a.style === "string" ? a.style : undefined,
          confirmTitle,
          confirmMessage,
          url,
          taskID,
          prompt,
        };
      })
      : [];

    const accent = typeof body.accent === "string" && SAFE_HEX_RE.test(body.accent.trim()) ? body.accent.trim().toUpperCase() : "#4C9DFF";
    const space: HostSpaceRecord = {
      id: randomUUID().toUpperCase(),
      name,
      subtitle: typeof body.subtitle === "string" ? body.subtitle.trim().slice(0, 140) : undefined,
      icon: typeof body.icon === "string" ? body.icon.trim().slice(0, 50) : "sparkles",
      accent,
      pinned: body.pinned !== false,
      private: body.private === true,
      sources: Array.isArray(body.sources) ? body.sources.map(String).slice(0, 20) : [],
      bundle: { html, css, js, revision: randomUUID().slice(0, 12) },
      state,
      stateRevision: randomUUID().slice(0, 12),
      data,
      actions,
      refreshAfter: 15,
      createdAt: now,
      updatedAt: now,
      refreshedAt: now,
      refreshing: false,
      problems: [],
    };
    this.spacesDoc.spaces.unshift(space);
    this.saveSpaces();
    return { status: 201, body: this.detailPayload(space) };
  }

  private detailPayload(
    space: HostSpaceRecord,
    opts?: { knownBundleRevision?: string | null; omitBundle?: boolean },
  ): Record<string, unknown> {
    const known = opts?.knownBundleRevision?.trim() ?? "";
    const bundleMatches = Boolean(known) && known.toLowerCase() === space.bundle.revision.toLowerCase();
    const omit = bundleMatches || opts?.omitBundle === true;
    return {
      space: this.toSummary(space),
      ...(omit
        ? { bundleRevision: space.bundle.revision, ...(bundleMatches ? { bundleUnchanged: true } : {}) }
        : { bundle: space.bundle }),
      state: space.state,
      stateRevision: space.stateRevision,
      data: space.data,
      actions: space.actions.map((a) => ({
        id: a.id,
        kind: a.kind,
        label: a.label,
        ...(a.symbol ? { symbol: a.symbol } : {}),
        ...(a.style ? { style: a.style } : {}),
        confirmTitle: a.confirmTitle,
        ...(a.confirmMessage ? { confirmMessage: a.confirmMessage } : {}),
      })),
      refreshAfter: space.refreshAfter,
    };
  }

  getSpace(
    id: string,
    opts?: { knownBundleRevision?: string | null; omitBundle?: boolean },
  ): { status: number; body: Record<string, unknown> } {
    const space = this.spacesDoc.spaces.find((s) => s.id.toUpperCase() === id.toUpperCase());
    if (!space) return { status: 404, body: { error: "Space not found." } };
    return { status: 200, body: this.detailPayload(space, opts) };
  }

  updateSpaceState(id: string, body: Record<string, unknown>): { status: number; body: Record<string, unknown> } {
    const space = this.spacesDoc.spaces.find((s) => s.id.toUpperCase() === id.toUpperCase());
    if (!space) return { status: 404, body: { error: "Space not found." } };
    if (typeof body.stateRevision === "string" && body.stateRevision && body.stateRevision !== space.stateRevision) {
      return { status: 409, body: { error: "Space state changed elsewhere.", state: space.state, stateRevision: space.stateRevision } };
    }
    let next: Record<string, unknown>;
    if (body.state && typeof body.state === "object" && !Array.isArray(body.state)) {
      next = { ...(body.state as Record<string, unknown>) };
    } else if (body.patch && typeof body.patch === "object" && !Array.isArray(body.patch)) {
      next = { ...space.state };
      for (const [k, v] of Object.entries(body.patch as Record<string, unknown>)) {
        if (k === "__proto__" || k === "constructor" || k === "prototype") continue;
        if (v === null || v === undefined) delete next[k];
        else next[k] = v;
      }
    } else {
      return { status: 400, body: { error: "Provide state or patch object." } };
    }
    if (Buffer.byteLength(JSON.stringify(next), "utf8") > MAX_STATE_BYTES) {
      return { status: 413, body: { error: "Space state exceeds 256 KiB limit." } };
    }
    space.state = next;
    space.stateRevision = randomUUID().slice(0, 12);
    space.updatedAt = new Date().toISOString();
    this.saveSpaces();
    return { status: 200, body: { state: space.state, stateRevision: space.stateRevision } };
  }

  refreshSpace(
    id: string,
    opts?: { knownBundleRevision?: string | null; omitBundle?: boolean },
  ): { status: number; body: Record<string, unknown> } {
    const space = this.spacesDoc.spaces.find((s) => s.id.toUpperCase() === id.toUpperCase());
    if (!space) return { status: 404, body: { error: "Space not found." } };
    space.refreshedAt = new Date().toISOString();
    space.updatedAt = space.refreshedAt;
    this.saveSpaces();
    return { status: 200, body: this.detailPayload(space, opts) };
  }

  pinSpace(id: string, pinned: boolean): { status: number; body: Record<string, unknown> } {
    const space = this.spacesDoc.spaces.find((s) => s.id.toUpperCase() === id.toUpperCase());
    if (!space) return { status: 404, body: { error: "Space not found." } };
    space.pinned = pinned;
    space.updatedAt = new Date().toISOString();
    this.saveSpaces();
    return { status: 200, body: this.toSummary(space) };
  }

  deleteSpace(id: string): { status: number; body: Record<string, unknown> } {
    const before = this.spacesDoc.spaces.length;
    this.spacesDoc.spaces = this.spacesDoc.spaces.filter((s) => s.id.toUpperCase() !== id.toUpperCase());
    if (this.spacesDoc.spaces.length === before) return { status: 404, body: { error: "Space not found." } };
    this.saveSpaces();
    return { status: 200, body: { deleted: true } };
  }

  runSpaceAction(spaceID: string, actionID: string, body: Record<string, unknown>): { status: number; body: Record<string, unknown> } {
    if (body.confirmed !== true) {
      return { status: 400, body: { error: "Space actions require explicit confirmation (`confirmed: true`)." } };
    }
    const space = this.spacesDoc.spaces.find((s) => s.id.toUpperCase() === spaceID.toUpperCase());
    if (!space) return { status: 404, body: { error: "Space not found." } };
    const action = space.actions.find((a) => a.id === actionID);
    if (!action) return { status: 404, body: { error: "Space action not found." } };

    const rawInput = typeof body.input === "string" ? body.input.trim() : "";
    if (rawInput.length > 1000) {
      return { status: 400, body: { error: "Space action input exceeds 1000 characters." } };
    }
    if (rawInput && action.kind !== "ask") {
      return { status: 400, body: { error: "Input is only accepted for 'ask' Space actions." } };
    }

    if (action.kind === "open") {
      if (!action.url || !isSafeExternalURL(action.url)) {
        return { status: 400, body: { error: "Space action URL must be http:// or https://." } };
      }
      return { status: 200, body: { result: "open", url: action.url } };
    }
    if (action.kind === "refresh") {
      this.refreshSpace(space.id);
      return { status: 200, body: { result: "refreshed", message: `Refreshed ${space.name}.` } };
    }
    if (action.kind === "runTask" && action.taskID) {
      const ran = this.hooks.onRunTask(action.taskID);
      if (!ran.ok) return { status: 400, body: { error: ran.error ?? "Task could not be started." } };
      return { status: 200, body: { result: "started", taskID: action.taskID, message: "Started task." } };
    }
    if (action.kind === "ask") {
      if (space.private) {
        return { status: 400, body: { error: "Private Spaces cannot send prompts to cloud Cantrip Home." } };
      }
      const extra = rawInput ? `\n${rawInput}` : "";
      const prompt = `${action.prompt || action.label}${extra}`.trim();
      this.hooks.onAskHome(`[Space: ${space.name}] ${prompt}`);
      return { status: 200, body: { result: "sent", message: "Sent to Cantrip Home." } };
    }
    return { status: 400, body: { error: `Unsupported Space action kind '${action.kind}'.` } };
  }

  // MARK: - Proactive Suggestions (For You)

  listSuggestions(ifChangedFrom?: string | null): Record<string, unknown> {
    if (ifChangedFrom && ifChangedFrom === this.suggestionsDoc.revision) {
      return { unchanged: true, revision: this.suggestionsDoc.revision };
    }
    const now = Date.now();
    const muted = new Set(
      this.suggestionsDoc.suppressedTopics
        .filter((t) => t.permanent || (t.until && Date.parse(t.until) > now))
        .map((t) => t.topicKey),
    );
    let snoozedCount = 0;
    const visible = this.suggestionsDoc.suggestions.filter((s) => {
      if (muted.has(s.topicKey)) return false;
      if (s.expiresAt && Date.parse(s.expiresAt) <= now) return false;
      if (s.snoozedUntil && Date.parse(s.snoozedUntil) > now) { snoozedCount += 1; return false; }
      return true;
    });
    return {
      revision: this.suggestionsDoc.revision,
      suggestions: visible,
      snoozedCount,
      config: this.suggestionsDoc.config,
      suppressedTopics: this.suggestionsDoc.suppressedTopics,
      scoutRunning: this.scoutRunning,
    };
  }

  acceptSuggestion(id: string): { status: number; body: Record<string, unknown> } {
    const idx = this.suggestionsDoc.suggestions.findIndex((s) => s.id.toUpperCase() === id.toUpperCase());
    if (idx < 0) return { status: 404, body: { error: "Suggestion not found." } };
    const [item] = this.suggestionsDoc.suggestions.splice(idx, 1);
    this.saveSuggestions();
    if (item.action.kind === "open" && item.action.url && isSafeExternalURL(item.action.url)) {
      return { status: 200, body: { result: "open", url: item.action.url } };
    }
    if (item.action.kind === "space" && item.action.spaceID) {
      return { status: 200, body: { result: "space", spaceID: item.action.spaceID } };
    }
    if (item.action.kind === "task" && item.action.taskID) {
      this.hooks.onRunTask(item.action.taskID);
      return { status: 200, body: { result: "task", taskID: item.action.taskID } };
    }
    if (item.action.prompt) {
      if (item.private) {
        return { status: 400, body: { error: "Private suggestions cannot send prompts to cloud Cantrip Home." } };
      }
      this.hooks.onAskHome(item.action.prompt);
      return { status: 200, body: { result: "sent", message: "Opened in Cantrip Home." } };
    }
    return { status: 200, body: { result: "accepted", message: item.title } };
  }

  dismissSuggestion(id: string, muteTopic: boolean, cooldownDays = 7): { status: number; body: Record<string, unknown> } {
    const idx = this.suggestionsDoc.suggestions.findIndex((s) => s.id.toUpperCase() === id.toUpperCase());
    if (idx < 0) return { status: 404, body: { error: "Suggestion not found." } };
    const [item] = this.suggestionsDoc.suggestions.splice(idx, 1);
    if (muteTopic) {
      const until = new Date(Date.now() + Math.max(1, Math.min(365, cooldownDays)) * 86_400_000).toISOString();
      this.suggestionsDoc.suppressedTopics = this.suggestionsDoc.suppressedTopics.filter((t) => t.topicKey !== item.topicKey);
      this.suggestionsDoc.suppressedTopics.push({ topicKey: item.topicKey, permanent: false, until });
    }
    this.saveSuggestions();
    return { status: 200, body: this.listSuggestions() };
  }

  snoozeSuggestion(id: string, hours = 4): { status: number; body: Record<string, unknown> } {
    const item = this.suggestionsDoc.suggestions.find((s) => s.id.toUpperCase() === id.toUpperCase());
    if (!item) return { status: 404, body: { error: "Suggestion not found." } };
    item.snoozedUntil = new Date(Date.now() + Math.max(0.25, Math.min(168, hours)) * 3_600_000).toISOString();
    this.saveSuggestions();
    return { status: 200, body: this.listSuggestions() };
  }

  unmuteTopic(topicKey: string): { status: number; body: Record<string, unknown> } {
    this.suggestionsDoc.suppressedTopics = this.suggestionsDoc.suppressedTopics.filter((t) => t.topicKey !== topicKey);
    this.saveSuggestions();
    return { status: 200, body: this.listSuggestions() };
  }

  updateSuggestionConfig(body: Record<string, unknown>): { status: number; body: Record<string, unknown> } {
    const c = this.suggestionsDoc.config;
    if (typeof body.enabled === "boolean") c.enabled = body.enabled;
    if (typeof body.intervalMinutes === "number" && Number.isFinite(body.intervalMinutes)) {
      c.intervalMinutes = Math.max(15, Math.min(1440, Math.round(body.intervalMinutes)));
    }
    if (typeof body.quietHoursStart === "number") c.quietHoursStart = Math.max(0, Math.min(23, Math.round(body.quietHoursStart)));
    if (typeof body.quietHoursEnd === "number") c.quietHoursEnd = Math.max(0, Math.min(23, Math.round(body.quietHoursEnd)));
    if (typeof body.dailyPushLimit === "number") c.dailyPushLimit = Math.max(0, Math.min(20, Math.round(body.dailyPushLimit)));
    if (Array.isArray(body.focusGoals)) c.focusGoals = body.focusGoals.map(String).slice(0, 20);
    if (body.clearModel === true) c.model = null;
    else if (typeof body.model === "string") c.model = body.model.trim().slice(0, 128) || null;
    this.saveSuggestions();
    return { status: 200, body: c as unknown as Record<string, unknown> };
  }

  triggerScout(): { status: number; body: Record<string, unknown> } {
    this.suggestionsDoc.config.lastScoutRunAt = new Date().toISOString();
    this.saveSuggestions();
    return { status: 200, body: { started: true, runID: randomUUID().toUpperCase() } };
  }
}
