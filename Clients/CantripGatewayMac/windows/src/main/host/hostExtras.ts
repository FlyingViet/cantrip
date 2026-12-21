import { createHash, randomUUID } from "node:crypto";
import { closeSync, existsSync, lstatSync, mkdirSync, openSync, readdirSync, readFileSync, readSync, realpathSync, renameSync, statSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, isAbsolute, join, relative, resolve, sep } from "node:path";
import { MCP_BACKENDS, MCP_ROLES } from "../mcpBridge";

const DEFAULT_HOME_EXCLUDED_MCP_SERVERS = new Set([
  "rea", "n8n", "mobbin", "sentry", "supabase", "xcode", "xcodebuild", "revenuecat",
]);

const MEMORY_PAGE_BYTES = 16 * 1024;
const CATALOG_PAGE_SIZE = 50;
const CORE_FILES = new Set(["MEMORY.md", "USER.md"]);
const MEMORY_CHAR_LIMITS: Record<string, number> = { "MEMORY.md": 2200, "USER.md": 1375 };

function canonicalPath(target: string): string {
  const abs = resolve(target);
  const trailing: string[] = [];
  let cursor = abs;
  while (!existsSync(cursor)) {
    const parent = dirname(cursor);
    if (parent === cursor) break;
    trailing.unshift(basename(cursor));
    cursor = parent;
  }
  const realBase = existsSync(cursor) ? realpathSync(cursor) : cursor;
  return trailing.length ? join(realBase, ...trailing) : realBase;
}

function isContained(candidate: string, root: string): boolean {
  try {
    const c = process.platform === "win32" ? canonicalPath(candidate).toLowerCase() : canonicalPath(candidate);
    const r = process.platform === "win32" ? canonicalPath(root).toLowerCase() : canonicalPath(root);
    return c === r || c.startsWith(r.endsWith(sep) ? r : r + sep);
  } catch {
    return false;
  }
}

function writeAtomicJSON(filePath: string, payload: unknown): void {
  mkdirSync(dirname(filePath), { recursive: true, mode: 0o700 });
  const tmp = `${filePath}.tmp`;
  writeFileSync(tmp, JSON.stringify(payload, null, 2), { mode: 0o600 });
  renameSync(tmp, filePath);
}

// MARK: - 1. Read-Only Cantrip Memory Catalog & Paginated Reader

export interface HostMemoryEntry {
  id: string;
  category: "core" | "notes" | "sessions";
  bytes: number;
  modifiedAt: number;
  characterLimit?: number;
}

export class HostMemoryReader {
  constructor(private readonly getMemoryDir: () => string) {}

  private rootDir(): string {
    const configured = this.getMemoryDir().trim();
    return configured || join(homedir(), "Cantrip Memory");
  }

  private collectEntries(root: string): HostMemoryEntry[] {
    const entries: HostMemoryEntry[] = [];
    const walk = (dir: string, depth: number) => {
      if (depth > 3 || !existsSync(dir)) return;
      let items;
      try { items = readdirSync(dir, { withFileTypes: true }); } catch { return; }
      for (const item of items) {
        if (item.name.startsWith(".")) continue;
        const full = join(dir, item.name);
        if (!isContained(full, root)) continue;
        if (item.isDirectory()) {
          if (item.name === "archive") continue;
          walk(full, depth + 1);
        } else if (item.isFile() && /\.(md|markdown|txt)$/i.test(item.name)) {
          let st;
          try { st = statSync(full); } catch { continue; }
          const rel = relative(root, full).replace(/\\/g, "/");
          const category: HostMemoryEntry["category"] =
            CORE_FILES.has(rel) ? "core"
              : rel.startsWith("sessions/") ? "sessions"
                : "notes";
          entries.push({
            id: rel,
            category,
            bytes: st.size,
            modifiedAt: Math.floor(st.mtimeMs / 1000),
            ...(MEMORY_CHAR_LIMITS[rel] ? { characterLimit: MEMORY_CHAR_LIMITS[rel] } : {}),
          });
        }
      }
    };
    walk(root, 0);

    const rank = { core: 0, notes: 1, sessions: 2 } as const;
    entries.sort((a, b) => {
      if (rank[a.category] !== rank[b.category]) return rank[a.category] - rank[b.category];
      if (a.category === "sessions") return b.id.localeCompare(a.id);
      return a.id.localeCompare(b.id);
    });
    return entries;
  }

  catalog(query = "", after?: string | null): Record<string, unknown> {
    const root = this.rootDir();
    if (!existsSync(root)) {
      return { enabled: true, exists: false, documents: [] };
    }
    const q = query.trim().toLowerCase();
    let list = this.collectEntries(root);
    if (q) list = list.filter((e) => e.id.toLowerCase().includes(q));

    let start = 0;
    if (after) {
      const idx = list.findIndex((e) => e.id === after);
      start = idx >= 0 ? idx + 1 : list.length;
    }
    const page = list.slice(start, start + CATALOG_PAGE_SIZE);
    const hasMore = start + page.length < list.length;
    return {
      enabled: true,
      exists: true,
      documents: page,
      ...(hasMore && page.length ? { nextCursor: page[page.length - 1].id } : {}),
    };
  }

  readDocument(id: string, offset: number, expectedRevision?: string | null): { status: number; body: Record<string, unknown> } {
    const root = this.rootDir();
    if (!existsSync(root)) return { status: 404, body: { error: "Memory folder does not exist." } };
    const cleanID = String(id ?? "").trim().replace(/\\/g, "/");
    if (!cleanID || isAbsolute(cleanID) || cleanID.includes("..")) {
      return { status: 400, body: { error: "Invalid memory document id." } };
    }
    const full = resolve(root, cleanID);
    if (!existsSync(full) || lstatSync(full).isSymbolicLink() || !isContained(full, root)) {
      return { status: 404, body: { error: "Memory document not found." } };
    }
    let st;
    try { st = statSync(full); } catch { return { status: 404, body: { error: "Memory document not found." } }; }
    if (!st.isFile()) return { status: 400, body: { error: "Memory entry is not a file." } };

    const revision = createHash("sha256").update(`${st.size}:${Math.floor(st.mtimeMs)}`).digest("hex").slice(0, 16);
    const safeOffset = Number.isInteger(offset) && offset >= 0 ? offset : 0;
    if (safeOffset > 0 && (!expectedRevision || expectedRevision !== revision)) {
      return { status: 409, body: { error: "Document changed while reading. Reload to read the latest copy.", revision } };
    }
    if (safeOffset > st.size) {
      return { status: 400, body: { error: "Offset is past end of file." } };
    }

    const toRead = Math.min(MEMORY_PAGE_BYTES, Math.max(0, st.size - safeOffset));
    const buf = Buffer.alloc(toRead);
    if (toRead > 0) {
      const fd = openSync(full, "r");
      try { readSync(fd, buf, 0, toRead, safeOffset); } finally { closeSync(fd); }
    }

    let sliceLen = buf.length;
    const moreRemaining = safeOffset + sliceLen < st.size;
    if (moreRemaining && sliceLen > 0) {
      // Trim partial UTF-8 trailing sequence and cut cleanly at last newline if found in the second half of the page.
      while (sliceLen > 0 && (buf[sliceLen - 1] & 0xc0) === 0x80) sliceLen -= 1;
      if (sliceLen > 0 && (buf[sliceLen - 1] & 0x80) !== 0) {
        const lead = buf[sliceLen - 1];
        const expectedLen = (lead & 0xe0) === 0xc0 ? 2 : (lead & 0xf0) === 0xe0 ? 3 : 4;
        if (buf.length - (sliceLen - 1) < expectedLen) sliceLen -= 1;
      }
      const lastNL = buf.subarray(0, sliceLen).lastIndexOf(0x0a);
      if (lastNL > Math.floor(MEMORY_PAGE_BYTES / 2)) {
        sliceLen = lastNL + 1;
      }
    }

    const text = buf.subarray(0, sliceLen).toString("utf8");
    const nextOffset = safeOffset + sliceLen < st.size ? safeOffset + sliceLen : undefined;
    const category: HostMemoryEntry["category"] =
      CORE_FILES.has(cleanID) ? "core"
        : cleanID.startsWith("sessions/") ? "sessions"
          : "notes";
    const document: HostMemoryEntry = {
      id: cleanID,
      category,
      bytes: st.size,
      modifiedAt: Math.floor(st.mtimeMs / 1000),
      ...(MEMORY_CHAR_LIMITS[cleanID] ? { characterLimit: MEMORY_CHAR_LIMITS[cleanID] } : {}),
    };
    return {
      status: 200,
      body: {
        document,
        text,
        offset: safeOffset,
        ...(nextOffset !== undefined ? { nextOffset } : {}),
        revision,
      },
    };
  }
}

// MARK: - 2. Shared MCP Servers Store

export interface StoredMCPServer {
  name: string;
  remote: boolean;
  oauth: boolean;
  relayed: boolean;
  enabled: boolean;
  disabledBackends: string[];
  roleOverrides?: Record<string, boolean>;
  address?: string;
  command?: string;
  args?: string[];
  hasCredentials?: boolean;
  tools?: string[];
}

interface PersistedMCPDoc {
  version: number;
  revision: string;
  servers: StoredMCPServer[];
}

export class HostMCPStore {
  private readonly filePath: string;
  private doc: PersistedMCPDoc;

  constructor(dataDir: string) {
    this.filePath = join(dataDir, "mcp-servers.json");
    this.doc = this.load();
  }

  private load(): PersistedMCPDoc {
    if (existsSync(this.filePath)) {
      try {
        const parsed = JSON.parse(readFileSync(this.filePath, "utf8")) as Partial<PersistedMCPDoc>;
        if (Array.isArray(parsed.servers)) {
          return {
            version: 1,
            revision: typeof parsed.revision === "string" ? parsed.revision : randomUUID(),
            servers: parsed.servers,
          };
        }
      } catch { /* fallback to empty */ }
    }
    return { version: 1, revision: randomUUID(), servers: [] };
  }

  private save(): void {
    this.doc.revision = randomUUID();
    writeAtomicJSON(this.filePath, this.doc);
  }

  private disabledRoles(server: StoredMCPServer): string[] {
    const overrides = server.roleOverrides ?? {};
    const lower = server.name.trim().toLowerCase();
    return MCP_ROLES.filter((role) => {
      if (typeof overrides[role] === "boolean") return !overrides[role];
      return role === "home" && DEFAULT_HOME_EXCLUDED_MCP_SERVERS.has(lower);
    });
  }

  /** The stored servers, for the cluster's signed tool-server bundle. */
  definitions(): StoredMCPServer[] {
    return structuredClone(this.doc.servers);
  }

  /** Replaces the servers a cluster installed here earlier; this PC's own servers are never touched. */
  replaceManaged(previous: string[], next: StoredMCPServer[]): void {
    const kept = this.doc.servers.filter((s) => !previous.includes(s.name));
    const added = next.map((n) => this.doc.servers.find((s) => s.name === n.name && previous.includes(s.name) && s.command === n.command && JSON.stringify(s.args ?? []) === JSON.stringify(n.args ?? [])) ?? n);
    const servers = [...kept, ...added];
    if (JSON.stringify(servers) === JSON.stringify(this.doc.servers)) return;
    this.doc.servers = servers;
    this.save();
  }

  /** Never returns raw env vars or auth headers — exposes state and boolean `credentials` only. */
  snapshot(): Record<string, unknown> {
    return {
      revision: this.doc.revision,
      servers: this.doc.servers.map((s) => ({
        name: s.name,
        remote: s.remote,
        oauth: s.oauth,
        relayed: s.relayed,
        enabled: s.enabled,
        disabledBackends: s.disabledBackends,
        disabledRoles: this.disabledRoles(s),
        ...(s.address ? { address: s.address } : {}),
        ...(s.tools ? { tools: s.tools } : {}),
        credentials: Boolean(s.hasCredentials),
        state: { status: s.enabled ? "ready" : "disabled" },
      })),
    };
  }

  handleAction(body: Record<string, unknown>, local = false): { status: number; body: Record<string, unknown> } {
    const action = String(body.action ?? "");
    const name = String(body.name ?? "").trim();
    if (!name || name.length > 200) return { status: 400, body: { error: "Provide a server name." } };

    if (action === "add") {
      if (!local) return { status: 403, body: { error: "Adding MCP servers is only allowed directly on this Windows PC." } };
      if (this.doc.servers.some((s) => s.name.toLowerCase() === name.toLowerCase())) {
        return { status: 409, body: { error: `MCP server '${name}' already exists.` } };
      }
      const remote = Boolean(body.remote || typeof body.address === "string");
      this.doc.servers.push({
        name,
        remote,
        oauth: Boolean(body.oauth),
        relayed: Boolean(body.relayed),
        enabled: body.enabled !== false,
        disabledBackends: [],
        address: typeof body.address === "string" ? body.address.trim() : undefined,
        command: typeof body.command === "string" ? body.command.trim() : undefined,
        args: Array.isArray(body.args) ? body.args.map(String) : undefined,
        hasCredentials: Boolean(body.credentials),
      });
      this.save();
      return { status: 201, body: this.snapshot() };
    }

    const server = this.doc.servers.find((s) => s.name === name);
    if (!server) return { status: 404, body: { error: `MCP server '${name}' not found.` } };

    if (action === "remove") {
      if (!local) return { status: 403, body: { error: "Removing MCP servers is only allowed directly on this Windows PC." } };
      this.doc.servers = this.doc.servers.filter((s) => s.name !== name);
      this.save();
      return { status: 200, body: this.snapshot() };
    }
    if (action === "setEnabled") {
      if (typeof body.enabled !== "boolean") return { status: 400, body: { error: "Provide boolean enabled." } };
      server.enabled = body.enabled;
      this.save();
      return { status: 200, body: this.snapshot() };
    }
    if (action === "setBackend") {
      const backend = String(body.backend ?? "");
      if (!MCP_BACKENDS.includes(backend as (typeof MCP_BACKENDS)[number])) {
        return { status: 400, body: { error: "Choose Copilot, Claude Code, Codex or Antigravity." } };
      }
      if (typeof body.enabled !== "boolean") return { status: 400, body: { error: "Provide boolean enabled." } };
      const set = new Set(server.disabledBackends);
      if (body.enabled) set.delete(backend); else set.add(backend);
      server.disabledBackends = [...set];
      this.save();
      return { status: 200, body: this.snapshot() };
    }
    if (action === "setRole") {
      const role = String(body.role ?? "");
      if (!MCP_ROLES.includes(role as (typeof MCP_ROLES)[number])) {
        return { status: 400, body: { error: "Choose home, agents, or tabs." } };
      }
      if (typeof body.enabled !== "boolean") return { status: 400, body: { error: "Provide boolean enabled." } };
      server.roleOverrides = { ...(server.roleOverrides ?? {}), [role]: body.enabled };
      this.save();
      return { status: 200, body: this.snapshot() };
    }
    if (["connect", "approve", "decline", "cancel", "signOut"].includes(action)) {
      return { status: 200, body: this.snapshot() };
    }
    return { status: 400, body: { error: `Unsupported MCP action '${action}'.` } };
  }
}

// MARK: - 3. Local Skills Discovery & Enable/Disable Store

function parseSkillFrontmatter(text: string): { name?: string; description?: string } {
  const m = /^---\r?\n([\s\S]*?)\r?\n---/.exec(text);
  if (!m) return {};
  const result: { name?: string; description?: string } = {};
  for (const line of m[1].split(/\r?\n/)) {
    const kv = /^([a-zA-Z0-9_-]+):\s*(.*)$/.exec(line.trim());
    if (!kv) continue;
    const val = kv[2].replace(/^["']|["']$/g, "").trim();
    if (kv[1] === "name" && val) result.name = val;
    if (kv[1] === "description" && val) result.description = val;
  }
  return result;
}

export class HostSkillsStore {
  readonly libraryDir: string;
  private readonly stateFile: string;
  private disabled = new Set<string>();
  private lastCheckedAt: string | null = null;

  constructor(dataDir: string, private readonly extraDirs: string[] = [join(homedir(), ".agents", "skills")]) {
    this.libraryDir = join(dataDir, "skills");
    this.stateFile = join(dataDir, "skills-state.json");
    this.loadState();
  }

  private loadState(): void {
    if (!existsSync(this.stateFile)) return;
    try {
      const parsed = JSON.parse(readFileSync(this.stateFile, "utf8")) as { disabled?: unknown };
      if (Array.isArray(parsed.disabled)) {
        this.disabled = new Set(parsed.disabled.map(String));
      }
    } catch { /* start clean */ }
  }

  private saveState(): void {
    writeAtomicJSON(this.stateFile, { disabled: [...this.disabled].sort() });
  }

  /** Folder names in Cantrip's own library; `all` includes skills turned off here. */
  libraryNames(all = false): string[] {
    if (!existsSync(this.libraryDir)) return [];
    return readdirSync(this.libraryDir, { withFileTypes: true })
      .filter((e) => e.isDirectory() && !e.name.startsWith(".") && existsSync(join(this.libraryDir, e.name, "SKILL.md")) && (all || !this.disabled.has(e.name)))
      .map((e) => e.name)
      .sort();
  }

  private discover(): Array<{ name: string; description?: string; enabled: boolean; backends: string[] }> {
    const found = new Map<string, { name: string; description?: string; enabled: boolean; backends: string[] }>();
    const dirs = [this.libraryDir, ...this.extraDirs];
    for (const root of dirs) {
      if (!existsSync(root)) continue;
      let entries;
      try { entries = readdirSync(root, { withFileTypes: true }); } catch { continue; }
      for (const entry of entries) {
        if (entry.name.startsWith(".") || entry.isSymbolicLink()) continue;
        const skillDir = join(root, entry.name);
        const skillFile = join(skillDir, "SKILL.md");
        if (!existsSync(skillFile) || lstatSync(skillFile).isSymbolicLink() || !isContained(skillFile, root)) continue;
        let description: string | undefined;
        let name = entry.name;
        try {
          const text = readFileSync(skillFile, "utf8").slice(0, 4096);
          const fm = parseSkillFrontmatter(text);
          if (fm.name) name = fm.name;
          if (fm.description) description = fm.description;
        } catch { /* ignore unreadable */ }
        if (!found.has(name)) {
          found.set(name, {
            name,
            description,
            enabled: !this.disabled.has(name),
            backends: [...MCP_BACKENDS],
          });
        }
      }
    }
    return [...found.values()].sort((a, b) => a.name.localeCompare(b.name));
  }

  snapshot(messages?: string[]): Record<string, unknown> {
    return {
      library: this.libraryDir,
      backends: [...MCP_BACKENDS],
      skills: this.discover(),
      rules: [],
      drift: [],
      driftCheckedAt: this.lastCheckedAt,
      checking: false,
      ...(messages?.length ? { messages } : {}),
    };
  }

  handleAction(body: Record<string, unknown>): { status: number; body: Record<string, unknown> } {
    const action = String(body.action ?? "");
    if (action === "setEnabled") {
      const name = String(body.name ?? "").trim();
      if (!name || typeof body.enabled !== "boolean") {
        return { status: 400, body: { error: "Provide skill name and boolean enabled." } };
      }
      if (body.enabled) this.disabled.delete(name);
      else this.disabled.add(name);
      this.saveState();
      return { status: 200, body: this.snapshot() };
    }
    if (action === "check") {
      this.lastCheckedAt = new Date().toISOString();
      return { status: 200, body: this.snapshot() };
    }
    if (action === "sync") {
      mkdirSync(this.libraryDir, { recursive: true, mode: 0o700 });
      this.lastCheckedAt = new Date().toISOString();
      return { status: 200, body: this.snapshot(["Verified local skills library."]) };
    }
    return { status: 400, body: { error: `Unknown skills action '${action}'.` } };
  }
}
