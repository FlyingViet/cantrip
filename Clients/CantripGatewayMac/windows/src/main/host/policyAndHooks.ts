import { spawn } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, realpathSync, renameSync, statSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, isAbsolute, join, relative, resolve, sep } from "node:path";
import { redactSecrets } from "./runJournal";

// MARK: - Normalized Tool Action

export type ActionKind = "shell" | "write" | "read" | "url" | "mcp" | "other";

export interface NormalizedToolAction {
  kind: ActionKind;
  toolName: string;
  command: string;
  cwd?: string;
  paths: string[];
  url?: string;
  server?: string;
  tool?: string;
  argsSummary?: string;
  readOnly: boolean;
}

export interface AgentRuntimePolicy {
  agentID: string;
  canAccessCodingProjects: boolean;
  allowedMCPServers: string[];
  guardrailPresets: string[];
  codingWorkdirs: string[];
}

export interface PolicyContext {
  tabID: string;
  workdir: string;
  backend: string;
  tabKind: "regular" | "home" | "child";
  allowActions: boolean;
  agentPolicy?: AgentRuntimePolicy | null;
}

export type PolicyOutcome =
  | { kind: "allow"; by: string; additionalContext?: string }
  | { kind: "deny"; reason: string; by: string; additionalContext?: string }
  | { kind: "ask"; title: string; detail: string; scope: string; source: string; askEveryTime?: boolean; additionalContext?: string };

// MARK: - Agent Policy Document (policy.json)

export type PolicyRuleAction = "allow" | "ask" | "deny";

export interface AgentPolicyRule {
  id: string;
  name: string;
  enabled: boolean;
  action: PolicyRuleAction;
  toolKinds?: ActionKind[];
  commandPatterns?: string[];
  pathPatterns?: string[];
  mcpPatterns?: string[];
  askEveryTime?: boolean;
  reason?: string;
}

export interface AgentPolicyDocument {
  version: 1;
  revision: number;
  enabled: boolean;
  rules: AgentPolicyRule[];
}

export function defaultAgentPolicy(): AgentPolicyDocument {
  return {
    version: 1,
    revision: 1,
    enabled: true,
    rules: [
      {
        id: "no-elevation",
        name: "Block administrator elevation",
        enabled: true,
        action: "deny",
        toolKinds: ["shell"],
        commandPatterns: [
          "\\bsudo\\b",
          "\\brunas\\b",
          "Start-Process\\b[^\\n]*-Verb\\s+RunAs",
        ],
        reason: "Cantrip never runs commands as administrator.",
      },
      {
        id: "no-destructive-root-delete",
        name: "Block destructive root or home deletes",
        enabled: true,
        action: "deny",
        toolKinds: ["shell"],
        commandPatterns: [
          "\\brm\\s+-[a-zA-Z]*r[a-zA-Z]*f[a-zA-Z]*\\s+(/|~|\\$HOME|%USERPROFILE%)(\\s|$)",
          "Remove-Item\\b[^\\n]*-Recurse[^\\n]*(\\sC:\\\\|\\s~|\\$HOME|\\$env:USERPROFILE)(\\s|$)",
          "\\b(rd|rmdir)\\s+/s\\s+/q\\s+([A-Za-z]:\\\\|%USERPROFILE%)(\\s|$)",
          "\\bformat\\s+[A-Za-z]:",
        ],
        reason: "Blocked destructive delete targeting a system or home root.",
      },
      {
        id: "no-pipe-to-shell",
        name: "Block piping remote downloads into a shell",
        enabled: true,
        action: "deny",
        toolKinds: ["shell"],
        commandPatterns: [
          "\\b(curl|wget)\\b[^|\\n]*\\|\\s*(sh|bash|zsh|pwsh|powershell)\\b",
          "\\b(iwr|Invoke-WebRequest|irm|Invoke-RestMethod)\\b[^|\\n]*\\|\\s*(iex|Invoke-Expression)\\b",
        ],
        reason: "Blocked piping remote content directly into a shell.",
      },
      {
        id: "outbound-messages",
        name: "Confirm outbound messages",
        enabled: true,
        action: "ask",
        askEveryTime: true,
        toolKinds: ["mcp", "shell"],
        mcpPatterns: ["*send*", "*post*message*", "*reply*", "*tweet*", "*dm*"],
        commandPatterns: ["\\b(sendmail|msmtp|mailx)\\b"],
        reason: "Confirm before sending an outbound message.",
      },
    ],
  };
}

function globMatch(pattern: string, text: string): boolean {
  const p = pattern.trim().toLowerCase();
  const t = text.trim().toLowerCase();
  if (p === "*" || p === t) return true;
  const escaped = p.replace(/[.+?^${}()|[\]\\]/g, "\\$&").replace(/\*/g, ".*");
  return new RegExp(`^${escaped}$`, "i").test(t);
}

function matchesRegexList(patterns: string[] | undefined, value: string): boolean {
  if (!patterns?.length) return false;
  if (!value) return false;
  return patterns.some((raw) => {
    try {
      return new RegExp(raw, "i").test(value);
    } catch {
      return value.toLowerCase().includes(raw.toLowerCase());
    }
  });
}

/** Resolves symlinks even when the leaf path does not yet exist by walking up to the nearest existing ancestor. */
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

function normalizeKeyPath(target: string): string {
  const c = canonicalPath(target);
  return process.platform === "win32" ? c.toLowerCase() : c;
}

function isInsideDir(candidate: string, parent: string): boolean {
  try {
    const c = normalizeKeyPath(candidate);
    const p = normalizeKeyPath(parent);
    return c === p || c.startsWith(p.endsWith(sep) ? p : p + sep);
  } catch {
    return false;
  }
}

function shellTouchesProtectedPaths(command: string, protectedDirs: string[]): boolean {
  if (!command) return false;
  const lower = command.toLowerCase();
  // Always guard Antigravity/Cantrip hook, policy, and CLI endpoint filenames when accessed from shell.
  if (/(^|[\s"'/\\])(\.gemini[/\\]config[/\\]hooks\.json|cantrip-policy\.json|hooks-trust\.json|gate-trust\.json|host-config\.json|policy\.json|cli-endpoint\.json)([\s"'|><;&]|$)/i.test(command)) {
    return true;
  }
  // Never let agents shell out to the local cantrip CLI to disable hooks, steal pairing tokens, or elevate config.
  if (/(^|[\s"'/\\;&|])(cantrip(?:\.(?:cmd|exe|bat))?)(?:\s+--cli)?\s+(pair\b|hooks\s+disable\b|config\s+set\b)/i.test(command)) {
    return true;
  }
  for (const dir of protectedDirs) {
    const norm = dir.toLowerCase();
    const slashNorm = norm.replace(/\\/g, "/");
    if (lower.includes(norm) || lower.replace(/\\/g, "/").includes(slashNorm)) {
      return true;
    }
  }
  return false;
}

export class AgentPolicyStore {
  private doc: AgentPolicyDocument;

  constructor(readonly filePath: string) {
    this.doc = defaultAgentPolicy();
    this.load();
  }

  get current(): AgentPolicyDocument {
    return JSON.parse(JSON.stringify(this.doc)) as AgentPolicyDocument;
  }

  private load(): void {
    if (!existsSync(this.filePath)) {
      this.save();
      return;
    }
    try {
      const parsed = JSON.parse(readFileSync(this.filePath, "utf8")) as Partial<AgentPolicyDocument>;
      if (parsed && parsed.version === 1 && Array.isArray(parsed.rules)) {
        this.doc = {
          version: 1,
          revision: typeof parsed.revision === "number" ? parsed.revision : 1,
          enabled: typeof parsed.enabled === "boolean" ? parsed.enabled : true,
          rules: parsed.rules,
        };
      }
    } catch {
      // Keep default safe policy if corrupted.
    }
  }

  save(): void {
    mkdirSync(dirname(this.filePath), { recursive: true, mode: 0o700 });
    const tmp = `${this.filePath}.tmp`;
    writeFileSync(tmp, JSON.stringify(this.doc, null, 2), { mode: 0o600 });
    renameSync(tmp, this.filePath);
  }

  update(patch: { enabled?: boolean; rules?: AgentPolicyRule[] }): AgentPolicyDocument {
    if (typeof patch.enabled === "boolean") this.doc.enabled = patch.enabled;
    if (Array.isArray(patch.rules)) this.doc.rules = patch.rules;
    this.doc.revision += 1;
    this.save();
    return this.current;
  }

  evaluateCore(action: NormalizedToolAction, context: PolicyContext): PolicyOutcome {
    // Hard invariant: never allow reading sensitive host secrets/CLI endpoint files,
    // and never allow writing/modifying Cantrip's own policy/hooks/host state or agy's global hooks
    // (exempting concrete child-tab worktree directories under <hostStateDir>/worktrees/<uuid>).
    const hostStateDir = dirname(this.filePath);
    const worktreesDir = join(hostStateDir, "worktrees");
    const agyHooksDir = join(homedir(), ".gemini", "config");
    const protectedDirs = [hostStateDir, agyHooksDir];
    const sensitiveHostFiles = new Set([
      "cli-endpoint.json",
      "host-config.json",
      "policy.json",
      "hooks.json",
      "hooks-trust.json",
      "gate-trust.json",
      "mcp-servers.json",
    ]);
    const isInAllowedChildWorktree = (candidate: string): boolean => {
      if (!isInsideDir(candidate, worktreesDir)) return false;
      const rel = candidate.slice(canonicalPath(worktreesDir).length).replace(/^[/\\]+/, "");
      const firstSeg = rel.split(/[/\\]/)[0] ?? "";
      return /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(firstSeg)
        && isInsideDir(candidate, context.workdir);
    };
    if (action.paths.length > 0) {
      for (const p of action.paths) {
        const resolvedPath = isAbsolute(p) ? p : resolve(context.workdir, p);
        const canon = canonicalPath(resolvedPath);
        if (isInsideDir(canon, hostStateDir) && !isInAllowedChildWorktree(canon)) {
          const base = basename(canon).toLowerCase();
          if (sensitiveHostFiles.has(base) || !action.readOnly) {
            return {
              kind: "deny",
              by: "Cantrip safety",
              reason: "Agents cannot access or modify Cantrip's host configuration, secrets, CLI endpoint, policy, or hook files.",
            };
          }
        }
        if (!action.readOnly && isInsideDir(canon, agyHooksDir)) {
          return {
            kind: "deny",
            by: "Cantrip safety",
            reason: "Agents cannot directly modify Cantrip's host configuration, policy, or hook files.",
          };
        }
      }
    }
    if (action.kind === "shell" && shellTouchesProtectedPaths(action.command, protectedDirs)) {
      return {
        kind: "deny",
        by: "Cantrip safety",
        reason: "Shell commands cannot access or modify Cantrip's host configuration, policy, or hook files.",
      };
    }

    // Specialist Agent runtime firewall, MCP allowlist, and deterministic guardrail presets.
    const ap = context.agentPolicy;
    if (ap) {
      if (!ap.canAccessCodingProjects) {
        if (action.kind === "shell") {
          return {
            kind: "deny",
            by: "Agent coding firewall",
            reason: "This Specialist Agent does not have shell or coding project access.",
          };
        }
        for (const p of action.paths) {
          const resolvedPath = isAbsolute(p) ? p : resolve(context.workdir, p);
          const canon = canonicalPath(resolvedPath);
          if (!isInsideDir(canon, context.workdir) || ap.codingWorkdirs.some((dir) => dir && isInsideDir(canon, dir))) {
            return {
              kind: "deny",
              by: "Agent coding firewall",
              reason: "This Specialist Agent cannot access coding project files outside its isolated workspace.",
            };
          }
        }
      }
      if (action.kind === "mcp") {
        const srv = (action.server ?? "").trim().toLowerCase();
        const allowed = new Set(ap.allowedMCPServers.map((s) => s.trim().toLowerCase()));
        if (srv && !allowed.has(srv)) {
          return {
            kind: "deny",
            by: "Agent MCP policy",
            reason: `This Specialist Agent is not permitted to use MCP server '${action.server}'.`,
          };
        }
        if (ap.guardrailPresets.includes("readOnlyMCP") && !action.readOnly) {
          return {
            kind: "deny",
            by: "Agent guardrail (readOnlyMCP)",
            reason: "This Specialist Agent is restricted to read-only MCP tools.",
          };
        }
      }
      if (action.kind === "shell" && ap.guardrailPresets.includes("noShell")) {
        return {
          kind: "deny",
          by: "Agent guardrail (noShell)",
          reason: "Shell commands are blocked by this Specialist Agent's noShell guardrail.",
        };
      }
      const sig = `${action.toolName} ${action.tool ?? ""} ${action.command} ${action.argsSummary ?? ""}`.toLowerCase();
      if (ap.guardrailPresets.includes("approvalBeforeSpending") && /\b(spend|pay|payment|purchase|buy|charge|transfer|checkout|order|place_order)\b/.test(sig)) {
        return {
          kind: "ask",
          source: "Agent guardrail",
          title: "Confirm spending action?",
          detail: `${action.toolName}: ${action.argsSummary || action.command || "Financial action"}`,
          scope: `agent:${ap.agentID}:spend`,
          askEveryTime: true,
        };
      }
      if (ap.guardrailPresets.includes("approvalBeforeBooking") && /\b(book|booking|reserve|reservation|flight|hotel|ticket)\b/.test(sig)) {
        return {
          kind: "ask",
          source: "Agent guardrail",
          title: "Confirm booking action?",
          detail: `${action.toolName}: ${action.argsSummary || action.command || "Booking action"}`,
          scope: `agent:${ap.agentID}:book`,
          askEveryTime: true,
        };
      }
      if (ap.guardrailPresets.includes("approvalBeforeMessaging") && /\b(send|email|mail|sms|message|post|reply|dm|tweet)\b/.test(sig)) {
        return {
          kind: "ask",
          source: "Agent guardrail",
          title: "Confirm outbound message?",
          detail: `${action.toolName}: ${action.argsSummary || action.command || "Outbound message"}`,
          scope: `agent:${ap.agentID}:msg`,
          askEveryTime: true,
        };
      }
    }

    if (this.doc.enabled) {
      let matchedAsk: AgentPolicyRule | null = null;
      let matchedAllow: AgentPolicyRule | null = null;

      for (const rule of this.doc.rules) {
        if (!rule.enabled) continue;
        if (rule.toolKinds?.length && !rule.toolKinds.includes(action.kind)) continue;
        let matched = false;
        if (rule.commandPatterns?.length && matchesRegexList(rule.commandPatterns, action.command)) matched = true;
        if (rule.pathPatterns?.length && action.paths.some((p) => rule.pathPatterns!.some((pat) => globMatch(pat, p)))) matched = true;
        if (rule.mcpPatterns?.length && action.kind === "mcp") {
          const target = `${action.server ?? ""}/${action.tool ?? action.toolName}`;
          if (rule.mcpPatterns.some((pat) => globMatch(pat, target) || globMatch(pat, action.tool ?? action.toolName))) {
            matched = true;
          }
        }
        if (!matched) continue;
        if (rule.action === "deny") {
          return {
            kind: "deny",
            by: `Cantrip policy (${rule.id})`,
            reason: rule.reason || `Blocked by Cantrip policy rule '${rule.name}'.`,
          };
        }
        if (rule.action === "ask" && !matchedAsk) matchedAsk = rule;
        if (rule.action === "allow" && !matchedAllow) matchedAllow = rule;
      }

      if (matchedAsk) {
        return {
          kind: "ask",
          title: matchedAsk.name,
          detail: action.command || action.paths.join(", ") || action.argsSummary || action.toolName,
          scope: matchedAsk.askEveryTime ? `policy:${matchedAsk.id}:${randomUUID()}` : `policy:${matchedAsk.id}`,
          source: "Cantrip Policy",
          askEveryTime: matchedAsk.askEveryTime,
        };
      }
      if (matchedAllow) {
        return { kind: "allow", by: `Cantrip policy (${matchedAllow.id})` };
      }
    }

    if (action.readOnly) {
      return { kind: "allow", by: "Read-only tool" };
    }

    // Outside-workspace mutations require confirmation even when allowActions is on.
    // Fail closed if a write/delete tool provided no inspectable target paths.
    if (action.kind === "write" && action.paths.length === 0) {
      return {
        kind: "ask",
        title: `Allow ${action.toolName} with unspecified target path?`,
        detail: action.argsSummary || action.toolName,
        scope: `unknown-write:${action.toolName}:${randomUUID()}`,
        source: "Cantrip Policy",
        askEveryTime: true,
      };
    }
    if (!action.readOnly && action.paths.length > 0) {
      const outside = action.paths.filter((p) => {
        const abs = isAbsolute(p) ? p : resolve(context.workdir, p);
        return !isInsideDir(abs, context.workdir);
      });
      if (outside.length > 0) {
        return {
          kind: "ask",
          title: `Allow ${action.toolName} outside the tab folder?`,
          detail: outside.join("\n"),
          scope: `outside-write:${outside[0]}`,
          source: "Cantrip Policy",
        };
      }
    }

    if (context.allowActions) {
      return { kind: "allow", by: "Act on my behalf" };
    }

    return {
      kind: "ask",
      title: `Allow ${context.backend} to run ${action.toolName}?`,
      detail: action.command || action.paths.join(", ") || action.argsSummary || action.toolName,
      scope: `tool:${action.toolName}:${action.command || action.paths[0] || ""}`,
      source: context.backend,
    };
  }
}

// MARK: - Cantrip Hooks (Host-Owned, Backend-Agnostic)

export type CantripHookEvent =
  | "TurnStart"
  | "PreToolUse"
  | "PostToolUse"
  | "Stop"
  | "PreMerge"
  | "OnApproval"
  | "OnDone"
  | "OnFailure";

export type CantripHookActionKind = "command" | "inject" | "notify";
export type CantripHookErrorPolicy = "failClosed" | "failOpen";

export interface CantripHookMatcher {
  backends?: string[];
  tabKinds?: string[];
  tools?: string[];
  commandPatterns?: string[];
  projects?: string[];
}

export interface CantripHookDefinition {
  id: string;
  name: string;
  description?: string;
  enabled: boolean;
  events: CantripHookEvent[];
  action: CantripHookActionKind;
  matcher?: CantripHookMatcher;
  command?: string;
  arguments?: string[];
  text?: string;
  url?: string;
  timeoutSeconds?: number;
  onError?: CantripHookErrorPolicy;
  async?: boolean;
  category?: string;
}

export interface CantripHooksDocument {
  version: 1;
  revision: number;
  enabled: boolean;
  hooks: CantripHookDefinition[];
}

export interface TrustedRepoRecord {
  repoPath: string;
  approvedSHA256: string;
  hookCount: number;
  approvedAt: string;
  approvedBy: string;
}

export interface PendingRepoTrust {
  repoPath: string;
  repoName: string;
  currentSHA256: string;
  previousSHA256?: string | null;
  hookIDs: string[];
  hookSummaries: string[];
  reason: string;
  discoveredAt: string;
}

export interface HookLogEntry {
  id: string;
  timestamp: string;
  hookID: string;
  hookName: string;
  scope: "global" | "repo";
  event: CantripHookEvent;
  backend: string;
  project: string;
  tool?: string | null;
  outcome: string;
  reason?: string | null;
  durationMs: number;
}

export interface HookPayload {
  tabID: string;
  project: string;
  workdir: string;
  backend: string;
  tabKind: string;
  event: CantripHookEvent;
  tool?: string;
  toolKind?: string;
  command?: string;
  files?: string[];
  promptPreview?: string;
}

interface TrustFile {
  version: 1;
  repos: Record<string, TrustedRepoRecord>;
}

const ASYNC_EVENTS = new Set<CantripHookEvent>(["OnApproval", "OnDone", "OnFailure"]);
const FAIL_CLOSED_EVENTS = new Set<CantripHookEvent>(["PreToolUse", "Stop", "PreMerge"]);

function hookSummary(hook: CantripHookDefinition): string {
  const target = hook.command ?? hook.url ?? (hook.text ? "static inject" : hook.action);
  return `${hook.events.join(", ")} · ${hook.action} (${target})`;
}

function matcherMatches(matcher: CantripHookMatcher | undefined, payload: HookPayload): boolean {
  if (!matcher) return true;
  if (matcher.backends?.length) {
    const b = payload.backend.toLowerCase();
    if (!matcher.backends.some((p) => p.trim() === "*" || b === p.trim().toLowerCase() || b.includes(p.trim().toLowerCase()))) {
      return false;
    }
  }
  if (matcher.tabKinds?.length) {
    const k = payload.tabKind.toLowerCase();
    if (!matcher.tabKinds.some((p) => p.trim() === "*" || k === p.trim().toLowerCase())) return false;
  }
  if (matcher.tools?.length) {
    const candidates = [payload.tool, payload.toolKind].filter((v): v is string => Boolean(v));
    if (!matcher.tools.some((pat) => pat.trim() === "*" || candidates.some((c) => globMatch(pat, c)))) {
      return false;
    }
  }
  if (matcher.commandPatterns?.length) {
    if (!matchesRegexList(matcher.commandPatterns, payload.command ?? "")) return false;
  }
  if (matcher.projects?.length) {
    const p = payload.project.toLowerCase();
    if (!matcher.projects.some((pat) => pat.trim() === "*" || p === pat.trim().toLowerCase() || isInsideDir(payload.workdir, pat))) {
      return false;
    }
  }
  return true;
}

function scrubbedHookEnv(): NodeJS.ProcessEnv {
  const keep = [
    "PATH", "Path", "HOME", "USERPROFILE", "HOMEDRIVE", "HOMEPATH", "TEMP", "TMP",
    "SystemRoot", "SYSTEMROOT", "COMSPEC", "ComSpec", "PATHEXT", "WINDIR", "LANG", "LC_ALL",
  ];
  const env: NodeJS.ProcessEnv = { NO_COLOR: "1", CANTRIP_HOOK: "1" };
  for (const key of keep) {
    if (process.env[key] !== undefined) env[key] = process.env[key];
  }
  return env;
}

function runHookProcess(
  command: string,
  args: string[],
  workdir: string,
  stdinJSON: string,
  timeoutMs: number,
): Promise<{ code: number | null; stdout: string; stderr: string; timedOut: boolean; error?: string }> {
  return new Promise((resolvePromise) => {
    let settled = false;
    let timedOut = false;
    const chunks: Buffer[] = [];
    const errChunks: Buffer[] = [];
    let bytes = 0;
    const maxBytes = 65_536;

    let child;
    try {
      const lowerCmd = command.toLowerCase();
      const isNodeScript = lowerCmd.endsWith(".cjs") || lowerCmd.endsWith(".js") || lowerCmd.endsWith(".mjs");
      const execBin = isNodeScript ? process.execPath : command;
      const execArgs = isNodeScript ? [command, ...args] : args;
      const env = isNodeScript ? { ...scrubbedHookEnv(), ELECTRON_RUN_AS_NODE: "1" } : scrubbedHookEnv();
      child = spawn(execBin, execArgs, {
        cwd: existsSync(workdir) ? workdir : homedir(),
        env,
        windowsHide: true,
        stdio: ["pipe", "pipe", "pipe"],
      });
    } catch (error) {
      resolvePromise({ code: null, stdout: "", stderr: "", timedOut: false, error: error instanceof Error ? error.message : String(error) });
      return;
    }

    const done = (result: { code: number | null; stdout: string; stderr: string; timedOut: boolean; error?: string }) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolvePromise(result);
    };

    const timer = setTimeout(() => {
      timedOut = true;
      child.kill("SIGKILL");
      done({ code: null, stdout: Buffer.concat(chunks).toString("utf8"), stderr: Buffer.concat(errChunks).toString("utf8"), timedOut: true });
    }, timeoutMs);

    child.stdout.on("data", (chunk: Buffer) => {
      if (bytes < maxBytes) {
        chunks.push(chunk.subarray(0, maxBytes - bytes));
        bytes += chunk.length;
      }
    });
    child.stderr.on("data", (chunk: Buffer) => {
      if (errChunks.reduce((n, b) => n + b.length, 0) < maxBytes) errChunks.push(chunk);
    });
    child.on("error", (error) => done({ code: null, stdout: "", stderr: "", timedOut: false, error: error.message }));
    child.on("close", (code) => {
      done({
        code,
        stdout: Buffer.concat(chunks).toString("utf8"),
        stderr: Buffer.concat(errChunks).toString("utf8"),
        timedOut,
      });
    });

    child.stdin.on("error", () => { /* child may exit before reading stdin */ });
    child.stdin.end(stdinJSON, "utf8");
  });
}

export class CantripHookEngine {
  readonly globalFile: string;
  readonly trustFile: string;
  readonly logFile: string;
  private globalDoc: CantripHooksDocument;
  private trust: TrustFile = { version: 1, repos: {} };
  private logs: HookLogEntry[] = [];
  private loadError: string | null = null;
  private pendingTrusts = new Map<string, PendingRepoTrust>();
  private revisionCounter = 1;

  constructor(hostDataDir: string) {
    mkdirSync(hostDataDir, { recursive: true, mode: 0o700 });
    this.globalFile = join(hostDataDir, "hooks.json");
    this.trustFile = join(hostDataDir, "hooks-trust.json");
    this.logFile = join(hostDataDir, "hooks-log.json");
    this.globalDoc = { version: 1, revision: 1, enabled: true, hooks: [] };
    this.reload();
  }

  reload(): void {
    this.loadError = null;
    if (existsSync(this.globalFile)) {
      try {
        const parsed = JSON.parse(readFileSync(this.globalFile, "utf8")) as Partial<CantripHooksDocument>;
        if (!parsed || !Array.isArray(parsed.hooks)) throw new Error("hooks.json must contain a hooks array.");
        this.globalDoc = {
          version: 1,
          revision: typeof parsed.revision === "number" ? parsed.revision : 1,
          enabled: typeof parsed.enabled === "boolean" ? parsed.enabled : true,
          hooks: parsed.hooks,
        };
      } catch (error) {
        this.loadError = error instanceof Error ? error.message : String(error);
      }
    } else {
      this.saveGlobal();
    }

    if (existsSync(this.trustFile)) {
      try {
        const parsed = JSON.parse(readFileSync(this.trustFile, "utf8")) as Partial<TrustFile>;
        if (parsed?.repos && typeof parsed.repos === "object") {
          this.trust = { version: 1, repos: parsed.repos };
        }
      } catch {
        this.trust = { version: 1, repos: {} };
      }
    }

    if (existsSync(this.logFile)) {
      try {
        const parsed = JSON.parse(readFileSync(this.logFile, "utf8"));
        if (Array.isArray(parsed)) this.logs = parsed.slice(-200);
      } catch {
        this.logs = [];
      }
    }
    this.revisionCounter += 1;
  }

  private saveGlobal(): void {
    const tmp = `${this.globalFile}.tmp`;
    writeFileSync(tmp, JSON.stringify(this.globalDoc, null, 2), { mode: 0o600 });
    renameSync(tmp, this.globalFile);
    this.revisionCounter += 1;
  }

  private saveTrust(): void {
    const tmp = `${this.trustFile}.tmp`;
    writeFileSync(tmp, JSON.stringify(this.trust, null, 2), { mode: 0o600 });
    renameSync(tmp, this.trustFile);
    this.revisionCounter += 1;
  }

  private recordLog(entry: HookLogEntry): void {
    this.logs.push(entry);
    if (this.logs.length > 200) this.logs = this.logs.slice(-200);
    try {
      const tmp = `${this.logFile}.tmp`;
      writeFileSync(tmp, JSON.stringify(this.logs, null, 2), { mode: 0o600 });
      renameSync(tmp, this.logFile);
    } catch { /* best effort */ }
  }

  private resolveRepoRoot(workdir: string): string {
    let dir = resolve(workdir);
    for (let depth = 0; depth < 12; depth++) {
      if (existsSync(join(dir, ".git")) || existsSync(join(dir, ".cantrip", "hooks.json"))) {
        return dir;
      }
      const parent = dirname(dir);
      if (parent === dir) break;
      dir = parent;
    }
    return resolve(workdir);
  }

  /**
   * Computes a composite SHA-256 over `.cantrip/hooks.json` AND every referenced repo-local script,
   * rejecting symlink escapes, oversized files, and absolute command paths so post-approval script
   * tampering immediately invalidates the pin.
   */
  private inspectRepoHooks(repoRootInput: string): {
    canonicalRoot: string;
    trustKey: string;
    parsed?: CantripHooksDocument;
    sha256?: string;
    error?: string;
  } {
    const canonicalRoot = canonicalPath(repoRootInput);
    const trustKey = normalizeKeyPath(canonicalRoot);
    const repoHooksFile = join(canonicalRoot, ".cantrip", "hooks.json");
    if (!existsSync(repoHooksFile)) return { canonicalRoot, trustKey };
    if (!isInsideDir(repoHooksFile, canonicalRoot)) {
      return { canonicalRoot, trustKey, error: "Repo .cantrip/hooks.json escapes the repository via symlink; blocking." };
    }
    let raw: Buffer;
    try {
      const st = statSync(repoHooksFile);
      if (st.size > 256 * 1024) {
        return { canonicalRoot, trustKey, error: "Repo .cantrip/hooks.json exceeds 256 KiB limit; blocking." };
      }
      raw = readFileSync(repoHooksFile);
    } catch {
      return { canonicalRoot, trustKey, error: `Unreadable ${repoHooksFile}; blocking until fixed.` };
    }
    let parsed: CantripHooksDocument;
    try {
      const obj = JSON.parse(raw.toString("utf8")) as Partial<CantripHooksDocument>;
      if (!obj || !Array.isArray(obj.hooks)) {
        return { canonicalRoot, trustKey, error: `Malformed ${repoHooksFile}; blocking until fixed.` };
      }
      parsed = { version: 1, revision: obj.revision ?? 1, enabled: obj.enabled ?? true, hooks: obj.hooks };
    } catch {
      return { canonicalRoot, trustKey, error: `Unreadable ${repoHooksFile}; blocking until fixed.` };
    }

    const digest = createHash("sha256");
    digest.update("hooks.json\0");
    digest.update(raw);

    // Validate and hash every repo-local executable referenced by enabled or disabled hooks.
    const scripts: Array<{ rel: string; abs: string }> = [];
    for (const h of parsed.hooks) {
      if (!h.command) continue;
      if (isAbsolute(h.command)) {
        return {
          canonicalRoot,
          trustKey,
          error: `Repo hook '${h.id}' uses an absolute executable path; repo hooks must reference a repository-relative script.`,
        };
      }
      const abs = resolve(canonicalRoot, h.command);
      if (!isInsideDir(abs, canonicalRoot)) {
        return { canonicalRoot, trustKey, error: `Repo hook '${h.id}' escapes the repository; blocking.` };
      }
      const rel = relative(canonicalRoot, canonicalPath(abs)).replace(/\\/g, "/");
      scripts.push({ rel, abs: canonicalPath(abs) });
    }
    scripts.sort((a, b) => a.rel.localeCompare(b.rel));
    const seen = new Set<string>();
    for (const script of scripts) {
      if (seen.has(script.rel)) continue;
      seen.add(script.rel);
      if (!existsSync(script.abs)) {
        return { canonicalRoot, trustKey, error: `Repo hook script '${script.rel}' does not exist; blocking.` };
      }
      const st = statSync(script.abs);
      if (st.size > 2 * 1024 * 1024) {
        return { canonicalRoot, trustKey, error: `Repo hook script '${script.rel}' exceeds 2 MiB limit; blocking.` };
      }
      digest.update(`\0script:${script.rel}\0`);
      digest.update(readFileSync(script.abs));
    }

    return { canonicalRoot, trustKey, parsed, sha256: digest.digest("hex") };
  }

  /** Resolves repo-local `.cantrip/hooks.json`, failing closed if untrusted or hash changed. */
  private loadRepoHooks(workdir: string): { hooks: CantripHookDefinition[]; repoRoot?: string; failClosedReason?: string } {
    const repoRoot = this.resolveRepoRoot(workdir);
    const inspected = this.inspectRepoHooks(repoRoot);
    if (inspected.error) {
      return { hooks: [], repoRoot: inspected.canonicalRoot, failClosedReason: inspected.error };
    }
    if (!inspected.parsed || !inspected.sha256 || !inspected.parsed.enabled || inspected.parsed.hooks.length === 0) {
      return { hooks: [], repoRoot: inspected.canonicalRoot };
    }

    const pinned = this.trust.repos[inspected.trustKey];
    if (!pinned || pinned.approvedSHA256 !== inspected.sha256) {
      const reason = pinned
        ? `Repo hooks or scripts changed in ${basename(inspected.canonicalRoot)} (SHA-256 mismatch); re-approve in Settings → Tools & sign-ins.`
        : `Untrusted repo hooks found in ${basename(inspected.canonicalRoot)}/.cantrip/hooks.json; approve in Settings → Tools & sign-ins.`;
      this.pendingTrusts.set(inspected.trustKey, {
        repoPath: inspected.canonicalRoot,
        repoName: basename(inspected.canonicalRoot) || inspected.canonicalRoot,
        currentSHA256: inspected.sha256,
        previousSHA256: pinned?.approvedSHA256 ?? null,
        hookIDs: inspected.parsed.hooks.map((h) => h.id),
        hookSummaries: inspected.parsed.hooks.map(hookSummary),
        reason,
        discoveredAt: new Date().toISOString(),
      });
      this.revisionCounter += 1;
      return { hooks: [], repoRoot: inspected.canonicalRoot, failClosedReason: reason };
    }
    this.pendingTrusts.delete(inspected.trustKey);
    return { hooks: inspected.parsed.hooks.filter((h) => h.enabled), repoRoot: inspected.canonicalRoot };
  }

  async evaluatePreToolUse(
    action: NormalizedToolAction,
    context: PolicyContext,
    policyStore: AgentPolicyStore,
  ): Promise<PolicyOutcome> {
    // HARD INVARIANT: AgentPolicyGate hard deny/ask ALWAYS runs first.
    const core = policyStore.evaluateCore(action, context);
    if (core.kind === "deny" || core.kind === "ask") return core;
    if (this.loadError !== null) {
      return {
        kind: "deny",
        by: "Cantrip hook (config)",
        reason: `Cantrip hooks.json could not be loaded (${this.loadError}); fix or disable hooks before running tools.`,
      };
    }
    if (!this.globalDoc.enabled) return core;

    const payload: HookPayload = {
      tabID: context.tabID,
      project: basename(context.workdir) || context.workdir,
      workdir: context.workdir,
      backend: context.backend,
      tabKind: context.tabKind,
      event: "PreToolUse",
      tool: action.kind === "shell" ? "shell" : action.kind === "mcp" ? `mcp__${action.server ?? "mcp"}__${action.tool ?? action.toolName}` : action.toolName,
      toolKind: action.kind,
      command: action.command ? redactSecrets(action.command) : undefined,
      files: action.paths.length ? action.paths : undefined,
    };

    const repo = this.loadRepoHooks(context.workdir);
    if (repo.failClosedReason) {
      return { kind: "deny", by: "Cantrip hook (repo-trust)", reason: repo.failClosedReason };
    }

    const entries: Array<{ scope: "global" | "repo"; repoRoot?: string; hook: CantripHookDefinition }> = [
      ...this.globalDoc.hooks.filter((h) => h.enabled && h.events.includes("PreToolUse")).map((hook) => ({ scope: "global" as const, hook })),
      ...repo.hooks.filter((h) => h.events.includes("PreToolUse")).map((hook) => ({ scope: "repo" as const, repoRoot: repo.repoRoot, hook })),
    ].filter((e) => matcherMatches(e.hook.matcher, payload));

    const snippets: string[] = [];
    for (const entry of entries) {
      const outcome = await this.executeHook(entry.hook, entry.scope, entry.repoRoot, "PreToolUse", payload);
      if (outcome.additionalContext) snippets.push(`[${entry.hook.name}] ${outcome.additionalContext}`);
      if (outcome.decision === "block") {
        return {
          kind: "deny",
          by: `Cantrip hook (${entry.hook.id})`,
          reason: outcome.reason || `Blocked by Cantrip hook '${entry.hook.name}'.`,
          additionalContext: snippets.length ? snippets.join("\n") : undefined,
        };
      }
      if (outcome.decision === "ask") {
        return {
          kind: "ask",
          title: entry.hook.name,
          detail: outcome.reason || `Cantrip hook '${entry.hook.name}' requires approval.`,
          scope: `hook:${entry.hook.id}:${randomUUID()}`,
          source: "Cantrip hook",
          askEveryTime: true,
          additionalContext: snippets.length ? snippets.join("\n") : undefined,
        };
      }
    }
    return { ...core, additionalContext: snippets.length ? snippets.join("\n") : undefined };
  }

  /** Evaluates PreMerge hooks for a child worktree before merging back to the parent branch. */
  async evaluatePreMerge(context: PolicyContext, detail: string): Promise<{ allow: boolean; reason?: string; by?: string }> {
    if (this.loadError !== null) {
      return { allow: false, by: "Cantrip hooks", reason: `Cantrip hooks.json could not be loaded (${this.loadError}).` };
    }
    if (!this.globalDoc.enabled) return { allow: true };
    const payload: HookPayload = {
      tabID: context.tabID,
      project: basename(context.workdir) || context.workdir,
      workdir: context.workdir,
      backend: context.backend,
      tabKind: context.tabKind,
      event: "PreMerge",
      promptPreview: redactSecrets(detail.slice(0, 400)),
    };
    const hooks = this.globalDoc.hooks.filter((h) => h.enabled && h.events.includes("PreMerge"));
    for (const hook of hooks) {
      const res = await this.executeHook(hook, "global", undefined, "PreMerge", payload);
      if (res.decision !== "allow") {
        return { allow: false, by: `Cantrip hook (${hook.id})`, reason: res.reason || `Blocked by PreMerge hook '${hook.name}'.` };
      }
    }
    return { allow: true };
  }

  fireAsyncEvent(event: "OnDone" | "OnFailure" | "OnApproval", context: PolicyContext, detail?: string): void {
    if (!this.globalDoc.enabled) return;
    const payload: HookPayload = {
      tabID: context.tabID,
      project: basename(context.workdir) || context.workdir,
      workdir: context.workdir,
      backend: context.backend,
      tabKind: context.tabKind,
      event,
      promptPreview: detail ? redactSecrets(detail.slice(0, 400)) : undefined,
    };
    const matching = this.globalDoc.hooks.filter(
      (h) => h.enabled && h.events.includes(event) && matcherMatches(h.matcher, payload),
    );
    for (const hook of matching) {
      void this.executeHook(hook, "global", undefined, event, payload);
    }
  }

  private async executeHook(
    hook: CantripHookDefinition,
    scope: "global" | "repo",
    repoRoot: string | undefined,
    event: CantripHookEvent,
    payload: HookPayload,
  ): Promise<{ decision: "allow" | "block" | "ask"; reason?: string; additionalContext?: string; durationMs: number; outcome: string }> {
    const started = Date.now();
    const onError: CantripHookErrorPolicy =
      hook.action === "notify" || ASYNC_EVENTS.has(event)
        ? "failOpen"
        : hook.action === "inject"
          ? (hook.onError ?? "failOpen")
          : (hook.onError ?? (FAIL_CLOSED_EVENTS.has(event) ? "failClosed" : "failOpen"));

    if (hook.action === "inject" && !hook.command) {
      const durationMs = Date.now() - started;
      this.recordLog({
        id: randomUUID().toUpperCase(),
        timestamp: new Date().toISOString(),
        hookID: hook.id,
        hookName: hook.name,
        scope,
        event,
        backend: payload.backend,
        project: payload.project,
        tool: payload.tool ?? null,
        outcome: "inject",
        durationMs,
      });
      return { decision: "allow", additionalContext: hook.text, durationMs, outcome: "inject" };
    }

    const failDecision: "allow" | "block" = onError === "failClosed" ? "block" : "allow";

    if (!hook.command) {
      if (hook.action === "command") {
        const reason = `Command hook '${hook.name}' is missing a command path.`;
        return { decision: failDecision, reason, durationMs: Date.now() - started, outcome: "error" };
      }
      return { decision: "allow", durationMs: Date.now() - started, outcome: "pass" };
    }

    let execPath = hook.command;
    if (scope === "repo") {
      if (!repoRoot || isAbsolute(execPath)) {
        const reason = `Repo hook '${hook.id}' must use a repository-relative command path.`;
        return { decision: "block", reason, durationMs: Date.now() - started, outcome: "error" };
      }
      execPath = canonicalPath(resolve(repoRoot, execPath));
      if (!isInsideDir(execPath, repoRoot)) {
        const reason = `Repo hook '${hook.id}' points outside its repository.`;
        return { decision: "block", reason, durationMs: Date.now() - started, outcome: "error" };
      }
    }

    const timeoutSeconds = Math.min(60, Math.max(1, hook.timeoutSeconds ?? 10));
    const res = await runHookProcess(execPath, hook.arguments ?? [], payload.workdir, JSON.stringify(payload), timeoutSeconds * 1000);
    const durationMs = Date.now() - started;

    if (res.error || res.timedOut) {
      const reason = res.timedOut
        ? `Hook '${hook.name}' timed out after ${timeoutSeconds}s.`
        : `Hook '${hook.name}' failed to start: ${res.error}`;
      this.recordLog({
        id: randomUUID().toUpperCase(),
        timestamp: new Date().toISOString(),
        hookID: hook.id,
        hookName: hook.name,
        scope,
        event,
        backend: payload.backend,
        project: payload.project,
        tool: payload.tool ?? null,
        outcome: "error",
        reason,
        durationMs,
      });
      return { decision: failDecision, reason, durationMs, outcome: "error" };
    }

    if (hook.action === "notify" || ASYNC_EVENTS.has(event)) {
      this.recordLog({
        id: randomUUID().toUpperCase(),
        timestamp: new Date().toISOString(),
        hookID: hook.id,
        hookName: hook.name,
        scope,
        event,
        backend: payload.backend,
        project: payload.project,
        tool: payload.tool ?? null,
        outcome: "notify",
        durationMs,
      });
      return { decision: "allow", durationMs, outcome: "notify" };
    }

    const stdout = res.stdout.trim();
    if (res.code !== 0) {
      const reason = res.stderr.trim() || stdout || `Hook '${hook.name}' exited with code ${res.code}.`;
      this.recordLog({
        id: randomUUID().toUpperCase(),
        timestamp: new Date().toISOString(),
        hookID: hook.id,
        hookName: hook.name,
        scope,
        event,
        backend: payload.backend,
        project: payload.project,
        tool: payload.tool ?? null,
        outcome: failDecision === "block" ? "block" : "error",
        reason,
        durationMs,
      });
      return { decision: failDecision, reason, durationMs, outcome: failDecision === "block" ? "block" : "error" };
    }

    if (!stdout) {
      this.recordLog({
        id: randomUUID().toUpperCase(),
        timestamp: new Date().toISOString(),
        hookID: hook.id,
        hookName: hook.name,
        scope,
        event,
        backend: payload.backend,
        project: payload.project,
        tool: payload.tool ?? null,
        outcome: "pass",
        durationMs,
      });
      return { decision: "allow", durationMs, outcome: "pass" };
    }

    try {
      const parsed = JSON.parse(stdout) as { decision?: string; reason?: string; additionalContext?: string };
      let decision: "allow" | "block" | "ask";
      if (parsed.decision === "block" || parsed.decision === "deny") {
        decision = "block";
      } else if (parsed.decision === "ask") {
        decision = "ask";
      } else if (parsed.decision === "allow" || parsed.decision === undefined) {
        decision = "allow";
      } else {
        const reason = `Hook '${hook.name}' returned unrecognized decision '${String(parsed.decision)}'.`;
        this.recordLog({
          id: randomUUID().toUpperCase(),
          timestamp: new Date().toISOString(),
          hookID: hook.id,
          hookName: hook.name,
          scope,
          event,
          backend: payload.backend,
          project: payload.project,
          tool: payload.tool ?? null,
          outcome: "error",
          reason,
          durationMs,
        });
        return { decision: failDecision, reason, durationMs, outcome: "error" };
      }
      const outcome = decision === "block" ? "block" : decision === "ask" ? "ask" : "pass";
      this.recordLog({
        id: randomUUID().toUpperCase(),
        timestamp: new Date().toISOString(),
        hookID: hook.id,
        hookName: hook.name,
        scope,
        event,
        backend: payload.backend,
        project: payload.project,
        tool: payload.tool ?? null,
        outcome,
        reason: parsed.reason ?? null,
        durationMs,
      });
      return { decision, reason: parsed.reason, additionalContext: parsed.additionalContext, durationMs, outcome };
    } catch {
      const reason = `Hook '${hook.name}' returned malformed JSON.`;
      this.recordLog({
        id: randomUUID().toUpperCase(),
        timestamp: new Date().toISOString(),
        hookID: hook.id,
        hookName: hook.name,
        scope,
        event,
        backend: payload.backend,
        project: payload.project,
        tool: payload.tool ?? null,
        outcome: "error",
        reason,
        durationMs,
      });
      return { decision: failDecision, reason, durationMs, outcome: "error" };
    }
  }

  snapshot(testResult?: Record<string, unknown> | null): Record<string, unknown> {
    const hookRows = this.globalDoc.hooks.map((h) => ({
      hookID: h.id,
      name: h.name,
      description: h.description ?? null,
      enabled: h.enabled,
      scope: "global",
      repoPath: null,
      repoName: null,
      events: h.events,
      action: h.action,
      onError: h.onError ?? (h.action === "notify" ? "failOpen" : "failClosed"),
      timeoutSeconds: h.timeoutSeconds ?? 10,
      async: Boolean(h.async || h.action === "notify"),
      summary: hookSummary(h),
    }));

    return {
      revision: `hooks-${this.revisionCounter}`,
      enabled: this.globalDoc.enabled,
      file: this.globalFile,
      loadError: this.loadError,
      hooks: hookRows,
      trustedRepos: Object.values(this.trust.repos),
      pendingRepoTrusts: [...this.pendingTrusts.values()],
      logs: [...this.logs].reverse().slice(0, 50),
      ...(testResult ? { testResult } : {}),
    };
  }

  async handleAction(body: Record<string, unknown>): Promise<{ status: number; body: Record<string, unknown> }> {
    if (typeof body.enabled === "boolean") {
      this.globalDoc.enabled = body.enabled;
      this.globalDoc.revision += 1;
      this.saveGlobal();
      return { status: 200, body: this.snapshot() };
    }
    if (body.reload === true) {
      this.reload();
      return { status: 200, body: this.snapshot() };
    }
    if (body.clearLogs === true) {
      this.logs = [];
      try { writeFileSync(this.logFile, "[]", { mode: 0o600 }); } catch { /* ignore */ }
      this.revisionCounter += 1;
      return { status: 200, body: this.snapshot() };
    }
    if (body.setHookEnabled && typeof body.setHookEnabled === "object") {
      const { id, enabled } = body.setHookEnabled as { id?: string; enabled?: boolean };
      const target = this.globalDoc.hooks.find((h) => h.id === id);
      if (!target || typeof enabled !== "boolean") {
        return { status: 404, body: { error: `Hook '${id ?? ""}' not found.` } };
      }
      target.enabled = enabled;
      this.globalDoc.revision += 1;
      this.saveGlobal();
      return { status: 200, body: this.snapshot() };
    }
    if (body.trustRepo && typeof body.trustRepo === "object") {
      const { repoPath, sha256 } = body.trustRepo as { repoPath?: string; sha256?: string };
      if (!repoPath || !sha256 || !/^[a-f0-9]{64}$/i.test(sha256)) {
        return { status: 400, body: { error: "Provide repoPath and 64-character sha256." } };
      }
      const inspected = this.inspectRepoHooks(repoPath);
      if (inspected.error) return { status: 400, body: { error: inspected.error } };
      if (!inspected.parsed || !inspected.sha256) return { status: 404, body: { error: "Repo hooks file not found." } };
      if (inspected.sha256.toLowerCase() !== sha256.toLowerCase()) {
        return { status: 409, body: { error: "Repo hooks or scripts changed before approval; reload and inspect the new hash." } };
      }
      this.trust.repos[inspected.trustKey] = {
        repoPath: inspected.canonicalRoot,
        approvedSHA256: inspected.sha256,
        hookCount: inspected.parsed.hooks.length,
        approvedAt: new Date().toISOString(),
        approvedBy: "user",
      };
      this.pendingTrusts.delete(inspected.trustKey);
      this.saveTrust();
      return { status: 200, body: this.snapshot() };
    }
    if (body.revokeRepo && typeof body.revokeRepo === "object") {
      const { repoPath } = body.revokeRepo as { repoPath?: string };
      if (!repoPath) return { status: 400, body: { error: "Provide repoPath." } };
      const key = normalizeKeyPath(repoPath);
      delete this.trust.repos[key];
      this.pendingTrusts.delete(key);
      this.saveTrust();
      return { status: 200, body: this.snapshot() };
    }
    if (body.testHook && typeof body.testHook === "object") {
      const { id, event, workdir, command } = body.testHook as { id?: string; event?: CantripHookEvent; workdir?: string; command?: string };
      const hook = this.globalDoc.hooks.find((h) => h.id === id);
      if (!hook) return { status: 404, body: { error: `Hook '${id ?? ""}' not found.` } };
      const effectiveEvent = event ?? hook.events[0] ?? "PreToolUse";
      const effectiveWorkdir = workdir || homedir();
      const payload: HookPayload = {
        tabID: "dry-run",
        project: basename(effectiveWorkdir) || effectiveWorkdir,
        workdir: effectiveWorkdir,
        backend: "Windows Host",
        tabKind: "regular",
        event: effectiveEvent,
        tool: "shell",
        toolKind: "shell",
        command: command ?? "echo cantrip-hook-test",
      };
      const matched = matcherMatches(hook.matcher, payload);
      if (!matched) {
        return {
          status: 200,
          body: this.snapshot({
            hookID: hook.id,
            hookName: hook.name,
            event: effectiveEvent,
            matched: false,
            outcome: "skipped",
            decision: "allow",
            reason: "Matcher did not match the sample payload.",
            durationMs: 0,
          }),
        };
      }
      const res = await this.executeHook(hook, "global", undefined, effectiveEvent, payload);
      return {
        status: 200,
        body: this.snapshot({
          hookID: hook.id,
          hookName: hook.name,
          event: effectiveEvent,
          matched: true,
          outcome: res.outcome,
          decision: res.decision,
          reason: res.reason ?? null,
          additionalContext: res.additionalContext ?? null,
          durationMs: res.durationMs,
        }),
      };
    }
    return { status: 400, body: { error: "Unsupported hooks action." } };
  }
}
