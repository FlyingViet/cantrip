// Agent policy, tool servers and skills on the Windows host: they can make code run, so they travel
// only as signed bundles (design 19.2 and 19.6; ClusterBundles.swift on the Mac). The signed setting
// carries a digest; the bundle is a blob in the kernel. Credentials, private servers and skills that
// hold something secret-looking stay on this PC.
import { randomUUID } from "node:crypto";
import { existsSync, lstatSync, mkdirSync, readdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { dirname, isAbsolute, join } from "node:path";
import { SERVICES_KEY } from "./services";
import type { HostMCPStore, HostSkillsStore, StoredMCPServer } from "../hostExtras";
import type { AgentPolicyRule, AgentPolicyStore } from "../policyAndHooks";
import { sortedJSON } from "./valueText";

export const POLICY_KEY = "agentPolicy";
export const MCP_KEY = "mcp.servers";
export const SKILLS_KEY = "skills.library";
export const BUNDLE_LABELS: Record<string, string> = { [POLICY_KEY]: "Agent policy", [MCP_KEY]: "Tool servers", [SKILLS_KEY]: "Skills", [SERVICES_KEY]: "Services" };
const MAX_SKILL_BYTES = 2_000_000;

/** Names this PC got from the cluster, so its own servers and skills are never replaced. */
export interface Managed {
  servers: string[];
  skills: string[];
}

interface SkillFile {
  text?: string;
  base64?: string;
  run?: boolean;
}

/** A credential-looking string: known token shapes, private keys, or `name=value` with a secret-looking name. */
const SECRET_PATTERNS = [
  /-----BEGIN [A-Z ]*PRIVATE KEY-----/,
  /\b(?:sk|pk|rk)[-_](?:live|test|ant|proj)?[-_A-Za-z0-9]{16,}/,
  /\bgh[pousr]_[A-Za-z0-9]{20,}/,
  /\bgithub_pat_[A-Za-z0-9_]{20,}/,
  /\bxox[abprs]-[A-Za-z0-9-]{10,}/,
  /\bAKIA[0-9A-Z]{16}\b/,
  /\bAIza[0-9A-Za-z_-]{30,}/,
  /\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{5,}/,
  /(?:api[_-]?key|token|secret|passwo?r?d|credential|cookie)["']?\s*[:=]\s*["']?[A-Za-z0-9+/_.-]{12,}/i,
];

export function looksSecret(text: string): boolean {
  return SECRET_PATTERNS.some((p) => p.test(text));
}

const SECRET_WORDS = ["TOKEN", "SECRET", "KEY", "PASSWORD", "PASSWD", "AUTH", "CREDENTIAL", "COOKIE", "SESSION"];

/** `--api-key VALUE` or `--token=VALUE`, whatever VALUE looks like. */
export function passesCredential(args: string[]): boolean {
  return args.some((arg, i) => {
    if (!arg.startsWith("-")) return false;
    const [flag, value] = arg.replace(/^-+/, "").split(/=(.*)/s);
    const name = flag.toUpperCase().replace(/-/g, "_");
    if (/_(PATH|URL|HOST|PORT)$/.test(name) || !SECRET_WORDS.some((w) => name.includes(w))) return false;
    return value !== undefined || (i + 1 < args.length && !args[i + 1].startsWith("-"));
  });
}

/** A relative path that stays inside its folder, on Windows too. */
export function isSafePath(path: string): boolean {
  // eslint-disable-next-line no-control-regex
  if (!path || isAbsolute(path) || /[\\:\u0000-\u001f<>"|?*]/.test(path)) return false;
  return path.split("/").every((p) => p !== "" && p !== "." && p !== ".." && p.toLowerCase() !== ".git" && !/[. ]$/.test(p) && !/^(con|prn|aux|nul|com\d|lpt\d)(\.|$)/i.test(p));
}

const SKILL_NAME = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/;

export class HostBundles {
  constructor(
    private readonly policy: AgentPolicyStore,
    private readonly mcp: HostMCPStore,
    private readonly skills: HostSkillsStore,
    /** Whether a server's command runs on this PC. */
    private readonly hasCommand: (command: string) => boolean = commandExists,
  ) {}

  /** Key → bundle, for whatever this PC has. */
  bodies(): Record<string, string> {
    const out: Record<string, string> = {};
    const p = this.policy.current;
    out[POLICY_KEY] = sortedJSON({ platform: "windows", enabled: p.enabled, rules: p.rules });
    const servers: Record<string, unknown> = {};
    for (const s of this.mcp.definitions()) {
      if (s.remote || !s.command || s.name.toLowerCase() === "personal") continue;
      const args = s.args ?? [];
      if (passesCredential(args) || looksSecret([s.command, ...args].join(" "))) continue;
      servers[s.name] = { command: s.command, args, ...(s.hasCredentials ? { secretEnv: { credential: `mcp.${s.name}` } } : {}) };
    }
    if (Object.keys(servers).length) out[MCP_KEY] = sortedJSON(servers);
    const skills: Record<string, unknown> = {};
    for (const name of this.skills.libraryNames()) {
      const files = readSkill(join(this.skills.libraryDir, name));
      if (files && !Object.values(files).some((f) => f.text !== undefined && looksSecret(f.text))) skills[name] = files;
    }
    if (Object.keys(skills).length) out[SKILLS_KEY] = sortedJSON(skills);
    return out;
  }

  /** Applies one verified bundle; returns what still needs a person on this PC. */
  apply(key: string, body: string, managed: Managed): string[] {
    const shared = JSON.parse(body) as Record<string, unknown>;
    if (key === POLICY_KEY) return this.applyPolicy(shared);
    if (key === MCP_KEY) return this.applyServers(shared as Record<string, { command?: string; args?: string[]; env?: Record<string, string>; secretEnv?: Record<string, string> }>, managed);
    if (key === SKILLS_KEY) return this.applySkills(shared as Record<string, Record<string, SkillFile>>, managed);
    return [];
  }

  private applyPolicy(shared: Record<string, unknown>): string[] {
    // A Mac's rules use folders, repositories and command words this PC's policy can't express.
    // Guessing would loosen them, so this PC keeps its own rules and says so.
    if (shared.platform !== "windows" || !Array.isArray(shared.rules)) return ["The shared agent policy is written for a Mac. This PC keeps its own rules; review them here"];
    const next = { enabled: shared.enabled !== false, rules: shared.rules as AgentPolicyRule[] };
    const own = this.policy.current;
    if (sortedJSON({ enabled: own.enabled, rules: own.rules }) !== sortedJSON(next)) this.policy.update(next);
    return [];
  }

  private applyServers(shared: Record<string, { command?: string; args?: string[]; env?: Record<string, string>; secretEnv?: Record<string, string> }>, managed: Managed): string[] {
    const steps: string[] = [];
    const own = new Set(this.mcp.definitions().map((s) => s.name).filter((n) => !managed.servers.includes(n)));
    const install: StoredMCPServer[] = [];
    for (const [name, def] of Object.entries(shared).sort(([a], [b]) => (a < b ? -1 : 1))) {
      if (own.has(name) || typeof def.command !== "string") continue;
      const needs = Object.keys(def.secretEnv ?? {}).sort();
      if (needs.length) steps.push(`Tool server ${name} needs its credential (${needs.join(", ")}), which stays on the first device`);
      else if (def.env && Object.keys(def.env).length) steps.push(`Tool server ${name} needs its options set here (${Object.keys(def.env).sort().join(", ")})`);
      else if (!this.hasCommand(def.command)) steps.push(`Tool server ${name} isn't installed here (${def.command})`);
      else install.push({ name, remote: false, oauth: false, relayed: false, enabled: true, disabledBackends: [], command: def.command, args: def.args ?? [] });
    }
    this.mcp.replaceManaged(managed.servers, install);
    managed.servers = install.map((s) => s.name);
    return steps;
  }

  private applySkills(shared: Record<string, Record<string, SkillFile>>, managed: Managed): string[] {
    const root = this.skills.libraryDir;
    const present = new Set(this.skills.libraryNames(true));
    for (const [name, files] of Object.entries(shared)) {
      if (!SKILL_NAME.test(name) || !isSafePath(name) || !files["SKILL.md"] || !Object.keys(files).every(isSafePath)) throw new Error(`The skill ${name.slice(0, 64)} has an unsafe file name.`);
    }
    const installed: string[] = [];
    for (const [name, files] of Object.entries(shared)) {
      if (present.has(name) && !managed.skills.includes(name)) continue; // This PC's own skill.
      installed.push(name);
      const destination = join(root, name);
      if (existsSync(destination) && sortedJSON(readSkill(destination)) === sortedJSON(files)) continue;
      const staged = join(dirname(root), `skill-${randomUUID()}`);
      try {
        for (const [path, entry] of Object.entries(files)) {
          const target = join(staged, ...path.split("/"));
          mkdirSync(dirname(target), { recursive: true });
          writeFileSync(target, entry.text !== undefined ? entry.text : Buffer.from(entry.base64 ?? "", "base64"));
        }
        mkdirSync(root, { recursive: true, mode: 0o700 });
        rmSync(destination, { recursive: true, force: true });
        renameSync(staged, destination);
      } finally {
        rmSync(staged, { recursive: true, force: true });
      }
    }
    for (const name of managed.skills) if (!installed.includes(name) && present.has(name)) rmSync(join(root, name), { recursive: true, force: true });
    managed.skills = installed;
    return [];
  }
}

/** Every regular file by relative path with `/`; null when the skill is too large to share. */
function readSkill(folder: string): Record<string, SkillFile> | null {
  const out: Record<string, SkillFile> = {};
  let total = 0;
  const walk = (dir: string, prefix: string): boolean => {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      if ([".git", ".DS_Store", "__pycache__", "node_modules"].includes(entry.name)) continue;
      const path = join(dir, entry.name);
      if (entry.isDirectory()) {
        if (!walk(path, `${prefix}${entry.name}/`)) return false;
      } else if (entry.isFile() && !lstatSync(path).isSymbolicLink()) {
        const data = readFileSync(path);
        total += data.length;
        if (total > MAX_SKILL_BYTES) return false;
        const text = data.toString("utf8");
        out[`${prefix}${entry.name}`] = Buffer.from(text, "utf8").equals(data) ? { text } : { base64: data.toString("base64") };
      }
    }
    return true;
  };
  try {
    return walk(folder, "") ? out : null;
  } catch {
    return null;
  }
}

export function commandExists(command: string): boolean {
  if (isAbsolute(command)) return existsSync(command);
  if (/[\\/]/.test(command)) return false;
  const windows = process.platform === "win32";
  const extensions = windows ? ["", ...(process.env.PATHEXT ?? ".COM;.EXE;.BAT;.CMD").split(";")] : [""];
  return (process.env.PATH ?? "").split(windows ? ";" : ":").some((dir) => dir && extensions.some((e) => existsSync(join(dir, command + e))));
}
