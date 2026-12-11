import { execFile, spawn } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, lstatSync, mkdirSync, readFileSync, realpathSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { basename, dirname, isAbsolute, join, relative, resolve, sep } from "node:path";
import { normalizeToolAction } from "./backends";
import { killTree } from "./cliDiscovery";
import type { AgentPolicyStore, CantripHookEngine } from "./policyAndHooks";

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const MAX_GATE_BYTES = 64 * 1024;
const MAX_GATE_STEPS = 16;
const MAX_GATE_ARGS = 32;
const ALLOWED_SYSTEM_CMDS = new Set(["npm", "npx", "node", "git", "python", "python3", "dotnet", "cargo", "go"]);

export interface GitExecResult {
  code: number;
  stdout: string;
  stderr: string;
}

function scrubbedGateEnv(): NodeJS.ProcessEnv {
  const allowed = [
    "PATH", "Path", "HOME", "USERPROFILE", "HOMEDRIVE", "HOMEPATH", "SystemRoot", "COMSPEC", "ComSpec",
    "TEMP", "TMP", "TMPDIR", "APPDATA", "LOCALAPPDATA", "PATHEXT", "LANG", "LC_ALL", "TERM",
  ];
  const env: NodeJS.ProcessEnv = { NO_COLOR: "1", GIT_TERMINAL_PROMPT: "0" };
  for (const key of allowed) {
    if (process.env[key] !== undefined) env[key] = process.env[key];
  }
  return env;
}

function normalizeEOL(buf: Buffer): Buffer {
  return Buffer.from(buf.toString("utf8").replace(/\r\n/g, "\n"), "utf8");
}

function runGit(cwd: string, args: string[], timeoutMs = 30_000): Promise<GitExecResult> {
  const nullHooks = process.platform === "win32" ? "NUL" : "/dev/null";
  const safeArgs = ["-c", `core.hooksPath=${nullHooks}`, "-c", "core.fsmonitor=false", ...args];
  return new Promise((resolvePromise) => {
    execFile("git", safeArgs, { cwd, env: scrubbedGateEnv(), timeout: timeoutMs, windowsHide: true, maxBuffer: 4 * 1024 * 1024 }, (err, stdout, stderr) => {
      if (!err) {
        resolvePromise({ code: 0, stdout: String(stdout ?? ""), stderr: String(stderr ?? "") });
      } else {
        const code = typeof (err as { code?: unknown }).code === "number" ? Number((err as { code?: number }).code) : 1;
        resolvePromise({ code, stdout: String(stdout ?? ""), stderr: String(stderr ?? "") || err.message });
      }
    });
  });
}

function runGitBuffer(cwd: string, args: string[], timeoutMs = 30_000): Promise<{ code: number; stdout: Buffer }> {
  const nullHooks = process.platform === "win32" ? "NUL" : "/dev/null";
  const safeArgs = ["-c", `core.hooksPath=${nullHooks}`, "-c", "core.fsmonitor=false", ...args];
  return new Promise((resolvePromise) => {
    execFile("git", safeArgs, { cwd, env: scrubbedGateEnv(), timeout: timeoutMs, windowsHide: true, encoding: "buffer", maxBuffer: 4 * 1024 * 1024 }, (err, stdout) => {
      const buf = Buffer.isBuffer(stdout) ? stdout : Buffer.from(stdout ?? "");
      if (!err) resolvePromise({ code: 0, stdout: buf });
      else resolvePromise({ code: 1, stdout: buf });
    });
  });
}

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

function isInsideDir(candidate: string, parent: string): boolean {
  try {
    const c = process.platform === "win32" ? canonicalPath(candidate).toLowerCase() : canonicalPath(candidate);
    const p = process.platform === "win32" ? canonicalPath(parent).toLowerCase() : canonicalPath(parent);
    return c === p || c.startsWith(p.endsWith(sep) ? p : p + sep);
  } catch {
    return false;
  }
}

export interface ChildWorktreeInfo {
  repoRoot: string;
  repoName: string;
  baseBranch: string;
  baseCommit: string;
  branch: string;
  worktreePath: string;
}

export interface ChildDiffSummary {
  files: Array<{ path: string; added: number; removed: number }>;
  added: number;
  removed: number;
}

export interface PreMergeGateStep {
  id: string;
  label: string;
  command: string;
  args?: string[];
  timeoutSeconds?: number;
}

export interface PreMergeGateResult {
  passed: boolean;
  label?: string;
  diagnostic?: string;
  pendingTrustSHA256?: string;
}

export interface WorktreeMergeOutcome {
  status: "merged" | "conflict" | "error";
  mergeCommit?: string;
  conflictFiles?: string[];
  conflictExcerpt?: string;
  error?: string;
}

/**
 * Real Git Worktree & Pre-Merge Gate Coordinator for Windows Host child tabs:
 * - Creates isolated branches (`cantrip/child-<short>`) and worktrees under `<dataDir>/worktrees/<uuid>`.
 * - Enforces base-commit integrity on BOTH `.cantrip/gate.json` AND every referenced repo script,
 *   requires explicit hash-pinned repo gate trust (`gate-trust.json`), fires `PreMerge` hooks, and
 *   requires explicit policy/hook `allow` (failing closed on `ask`/`deny`).
 * - Verifies parent repo branch & clean state before merging.
 */
export class ChildWorktreeCoordinator {
  readonly worktreesDir: string;
  private readonly trustFile: string;
  private trustedGates: Record<string, string> = {};

  constructor(dataDir: string) {
    this.worktreesDir = join(dataDir, "worktrees");
    this.trustFile = join(dataDir, "gate-trust.json");
    this.loadTrust();
  }

  private loadTrust(): void {
    if (!existsSync(this.trustFile)) return;
    try {
      const parsed = JSON.parse(readFileSync(this.trustFile, "utf8")) as { repos?: Record<string, string> };
      if (parsed?.repos && typeof parsed.repos === "object") this.trustedGates = { ...parsed.repos };
    } catch { /* ignore */ }
  }

  private saveTrust(): void {
    mkdirSync(dirname(this.trustFile), { recursive: true, mode: 0o700 });
    const tmp = `${this.trustFile}.tmp`;
    writeFileSync(tmp, JSON.stringify({ version: 1, repos: this.trustedGates }, null, 2), { mode: 0o600 });
    renameSync(tmp, this.trustFile);
  }

  private repoKey(repoRoot: string): string {
    const c = canonicalPath(repoRoot);
    return process.platform === "win32" ? c.toLowerCase() : c;
  }

  /** Explicitly pins a repository's `.cantrip/gate.json` + referenced base-commit scripts SHA-256. */
  trustGate(repoRoot: string, sha256: string): void {
    if (!/^[a-f0-9]{64}$/i.test(sha256)) throw new Error("Invalid gate SHA-256.");
    this.trustedGates[this.repoKey(repoRoot)] = sha256.toLowerCase();
    this.saveTrust();
  }

  async createWorktree(parentWorkdir: string, childID: string): Promise<ChildWorktreeInfo | null> {
    if (!UUID_RE.test(childID) || !existsSync(parentWorkdir)) return null;
    const top = await runGit(parentWorkdir, ["rev-parse", "--show-toplevel"]);
    if (top.code !== 0 || !top.stdout.trim()) return null;
    const repoRoot = top.stdout.trim();
    const head = await runGit(repoRoot, ["rev-parse", "HEAD"]);
    if (head.code !== 0 || !head.stdout.trim()) return null;
    const baseCommit = head.stdout.trim();
    const branchRes = await runGit(repoRoot, ["rev-parse", "--abbrev-ref", "HEAD"]);
    const baseBranch = branchRes.code === 0 && branchRes.stdout.trim() && branchRes.stdout.trim() !== "HEAD"
      ? branchRes.stdout.trim()
      : "HEAD";

    const short = childID.replace(/[^a-zA-Z0-9]/g, "").slice(0, 8).toLowerCase();
    const branch = `cantrip/child-${short}`;
    mkdirSync(this.worktreesDir, { recursive: true, mode: 0o700 });
    const worktreePath = resolve(this.worktreesDir, childID);
    if (!isInsideDir(worktreePath, this.worktreesDir)) return null;
    if (existsSync(worktreePath)) {
      await runGit(repoRoot, ["worktree", "remove", "--force", worktreePath]);
    }
    const add = await runGit(repoRoot, ["worktree", "add", "-b", branch, worktreePath, baseCommit]);
    if (add.code !== 0) return null;

    const repoName = repoRoot.split(/[/\\]/).filter(Boolean).pop() ?? "repo";
    return { repoRoot, repoName, baseBranch, baseCommit, branch, worktreePath };
  }

  async inspectDiff(worktreePath: string, baseCommit: string): Promise<ChildDiffSummary> {
    const res = await runGit(worktreePath, ["diff", "--numstat", baseCommit]);
    if (res.code !== 0) return { files: [], added: 0, removed: 0 };
    const files: Array<{ path: string; added: number; removed: number }> = [];
    let added = 0;
    let removed = 0;
    for (const line of res.stdout.split(/\r?\n/)) {
      const parts = line.split("\t");
      if (parts.length < 3) continue;
      const a = Number.parseInt(parts[0], 10);
      const r = Number.parseInt(parts[1], 10);
      const addNum = Number.isFinite(a) ? a : 0;
      const remNum = Number.isFinite(r) ? r : 0;
      added += addNum;
      removed += remNum;
      files.push({ path: parts.slice(2).join("\t"), added: addNum, removed: remNum });
    }
    return { files, added, removed };
  }

  async computeGateTrustSHA(info: ChildWorktreeInfo): Promise<{ sha256: string; steps: PreMergeGateStep[] } | { error: string; label: string } | null> {
    const wtGatePath = resolve(info.worktreePath, ".cantrip", "gate.json");
    const wtHasGate = existsSync(wtGatePath);
    const baseGate = await runGitBuffer(info.repoRoot, ["show", `${info.baseCommit}:.cantrip/gate.json`]);

    if (baseGate.code !== 0) {
      if (wtHasGate) {
        return { label: "gate.json", error: "Child branch added .cantrip/gate.json; merge held for security review." };
      }
      return null;
    }

    if (baseGate.stdout.length > MAX_GATE_BYTES) {
      return { label: "gate.json", error: ".cantrip/gate.json exceeds 64 KB limit." };
    }

    if (!wtHasGate || lstatSync(wtGatePath).isSymbolicLink()) {
      return { label: "gate.json", error: "Child worktree deleted or symlinked .cantrip/gate.json." };
    }
    const baseGateNorm = normalizeEOL(baseGate.stdout);
    const wtGateNorm = normalizeEOL(readFileSync(wtGatePath));
    if (!wtGateNorm.equals(baseGateNorm)) {
      return { label: "gate.json", error: "Child worktree modified .cantrip/gate.json; gate changes cannot be auto-merged." };
    }

    let parsed: { enabled?: boolean; steps?: PreMergeGateStep[] };
    try {
      parsed = JSON.parse(baseGateNorm.toString("utf8")) as { enabled?: boolean; steps?: PreMergeGateStep[] };
    } catch (error) {
      return { label: "gate.json", error: `Invalid .cantrip/gate.json: ${error instanceof Error ? error.message : String(error)}` };
    }
    if (parsed.enabled === false || !Array.isArray(parsed.steps) || parsed.steps.length === 0) {
      return null;
    }
    if (parsed.steps.length > MAX_GATE_STEPS) {
      return { label: "gate.json", error: `.cantrip/gate.json exceeds max ${MAX_GATE_STEPS} steps.` };
    }

    const digest = createHash("sha256");
    digest.update("gate.json\0");
    digest.update(baseGateNorm);
    const seenScripts = new Set<string>();

    for (const step of parsed.steps) {
      const label = String(step.label || step.id || "Pre-merge gate");
      const rawCmd = String(step.command ?? "").trim();
      const args = Array.isArray(step.args) ? step.args.map(String) : [];
      if (!rawCmd) return { label, error: "Gate step has an empty command." };
      if (args.length > MAX_GATE_ARGS) return { label, error: `Gate step '${label}' exceeds ${MAX_GATE_ARGS} arguments.` };
      if (isAbsolute(rawCmd)) return { label, error: `Pre-merge gate step '${label}' cannot use an absolute path.` };

      if (rawCmd.includes("/") || rawCmd.includes("\\") || rawCmd.startsWith(".")) {
        const resolved = resolve(info.worktreePath, rawCmd);
        if (!existsSync(resolved) || lstatSync(resolved).isSymbolicLink() || !isInsideDir(resolved, info.worktreePath)) {
          return { label, error: `Gate script '${rawCmd}' is missing, symlinked, or escapes the child worktree.` };
        }
        const relPosix = relative(info.worktreePath, resolved).replace(/\\/g, "/");
        if (relPosix.startsWith("..")) {
          return { label, error: `Gate script '${rawCmd}' escapes the child worktree.` };
        }
        const baseScript = await runGitBuffer(info.repoRoot, ["show", `${info.baseCommit}:${relPosix}`]);
        if (baseScript.code !== 0) {
          return { label, error: `Gate script '${relPosix}' does not exist in base commit ${info.baseCommit.slice(0, 8)}.` };
        }
        const baseScriptNorm = normalizeEOL(baseScript.stdout);
        const wtScriptNorm = normalizeEOL(readFileSync(resolved));
        if (!wtScriptNorm.equals(baseScriptNorm)) {
          return { label, error: `Child branch modified pre-merge gate script '${relPosix}'; refusing to execute tampered gate.` };
        }
        if (!seenScripts.has(relPosix)) {
          seenScripts.add(relPosix);
          digest.update(`\0script:${relPosix}\0`);
          digest.update(baseScriptNorm);
        }
      } else if (!ALLOWED_SYSTEM_CMDS.has(rawCmd.toLowerCase())) {
        return { label, error: `Gate command '${rawCmd}' is not in the trusted pre-merge allowlist.` };
      }
    }

    return { sha256: digest.digest("hex"), steps: parsed.steps };
  }

  async runPreMergeGate(
    info: ChildWorktreeInfo,
    policyStore: AgentPolicyStore,
    hookEngine: CantripHookEngine,
    tabID: string,
  ): Promise<PreMergeGateResult> {
    const preMergeHook = await hookEngine.evaluatePreMerge(
      { tabID, workdir: info.worktreePath, backend: "PreMergeGate", tabKind: "child", allowActions: false },
      `merge ${info.branch} -> ${info.baseBranch}`,
    );
    if (!preMergeHook.allow) {
      return { passed: false, label: preMergeHook.by ?? "PreMerge hook", diagnostic: preMergeHook.reason };
    }

    const inspected = await this.computeGateTrustSHA(info);
    if (inspected === null) return { passed: true };
    if ("error" in inspected) {
      return { passed: false, label: inspected.label, diagnostic: inspected.error };
    }

    const pinned = this.trustedGates[this.repoKey(info.repoRoot)];
    if (!pinned || pinned !== inspected.sha256) {
      return {
        passed: false,
        label: "Pre-merge gate trust",
        diagnostic: `Repo pre-merge gate in ${info.repoName} requires trust approval (SHA ${inspected.sha256.slice(0, 12)}).`,
        pendingTrustSHA256: inspected.sha256,
      };
    }

    for (const step of inspected.steps) {
      const label = String(step.label || step.id || "Pre-merge gate");
      const rawCmd = String(step.command ?? "").trim();
      const args = Array.isArray(step.args) ? step.args.map(String) : [];

      let execBin = rawCmd;
      let execArgs = args;
      if (rawCmd.includes("/") || rawCmd.includes("\\") || rawCmd.startsWith(".")) {
        const resolved = resolve(info.worktreePath, rawCmd);
        const lower = resolved.toLowerCase();
        if (lower.endsWith(".cjs") || lower.endsWith(".js") || lower.endsWith(".mjs")) {
          execBin = process.execPath;
          execArgs = [resolved, ...args];
        } else {
          execBin = resolved;
        }
      }

      const cmdLine = [rawCmd, ...args].join(" ");
      const verdict = await hookEngine.evaluatePreToolUse(
        normalizeToolAction("run_command", { CommandLine: cmdLine }, info.worktreePath),
        { tabID, workdir: info.worktreePath, backend: "PreMergeGate", tabKind: "child", allowActions: true },
        policyStore,
      );
      if (verdict.kind !== "allow") {
        const detail = verdict.kind === "deny" ? `Blocked by ${verdict.by}: ${verdict.reason}` : `Requires approval: ${verdict.title}`;
        return { passed: false, label, diagnostic: detail };
      }

      const timeoutMs = Math.max(1000, Math.min(300_000, Math.round((step.timeoutSeconds ?? 60) * 1000)));
      const runOut = await new Promise<{ code: number; output: string }>((resolveStep) => {
        const env = scrubbedGateEnv();
        if (execBin === process.execPath) env.ELECTRON_RUN_AS_NODE = "1";
        let out = "";
        let done = false;
        const child = spawn(execBin, execArgs, { cwd: info.worktreePath, env, windowsHide: true, stdio: ["ignore", "pipe", "pipe"] });
        const timer = setTimeout(() => {
          if (!done) {
            done = true;
            killTree(child, "SIGTERM");
            resolveStep({ code: 124, output: `Gate step '${label}' timed out after ${Math.round(timeoutMs / 1000)}s.` });
          }
        }, timeoutMs);
        const cap = (c: Buffer) => { if (out.length < 4096) out += c.toString("utf8"); };
        child.stdout.on("data", cap);
        child.stderr.on("data", cap);
        child.on("error", (err) => {
          if (!done) {
            done = true;
            clearTimeout(timer);
            resolveStep({ code: 1, output: err.message });
          }
        });
        child.on("close", (code) => {
          if (!done) {
            done = true;
            clearTimeout(timer);
            resolveStep({ code: code ?? 1, output: out.trim() });
          }
        });
      });

      if (runOut.code !== 0) {
        return {
          passed: false,
          label,
          diagnostic: runOut.output || `Exited with status ${runOut.code}.`,
        };
      }
    }

    return { passed: true };
  }

  /** Commits any uncommitted changes in the child worktree, verifies parent repo state, then merges. */
  async mergeChild(info: ChildWorktreeInfo, commitTitle: string): Promise<WorktreeMergeOutcome> {
    if (info.baseBranch !== "HEAD") {
      const currentBranch = await runGit(info.repoRoot, ["rev-parse", "--abbrev-ref", "HEAD"]);
      if (currentBranch.code !== 0 || currentBranch.stdout.trim() !== info.baseBranch) {
        return {
          status: "error",
          error: `Parent repository switched off '${info.baseBranch}' (now on '${currentBranch.stdout.trim() || "unknown"}'); merge held.`,
        };
      }
    }
    const parentDirty = await runGit(info.repoRoot, ["status", "--porcelain"]);
    if (parentDirty.code === 0 && parentDirty.stdout.trim()) {
      return { status: "error", error: "Parent repository has uncommitted changes; merge held until clean." };
    }

    const status = await runGit(info.worktreePath, ["status", "--porcelain"]);
    if (status.code === 0 && status.stdout.trim()) {
      await runGit(info.worktreePath, ["add", "-A"]);
      const commit = await runGit(info.worktreePath, ["commit", "--no-verify", "-m", `Child tab: ${commitTitle.slice(0, 72)}`]);
      if (commit.code !== 0) {
        return { status: "error", error: `Couldn't commit child worktree changes: ${commit.stderr || commit.stdout}` };
      }
    }

    const merge = await runGit(info.repoRoot, ["merge", "--no-verify", "--no-ff", info.branch, "-m", `Merge child tab: ${commitTitle.slice(0, 64)}`]);
    if (merge.code === 0) {
      const sha = await runGit(info.repoRoot, ["rev-parse", "--short", "HEAD"]);
      await this.cleanupWorktree(info, true);
      return { status: "merged", mergeCommit: sha.stdout.trim() || undefined };
    }

    const unmerged = await runGit(info.repoRoot, ["diff", "--name-only", "--diff-filter=U"]);
    const conflictFiles = unmerged.stdout.split(/\r?\n/).map((s) => s.trim()).filter(Boolean);
    if (conflictFiles.length > 0) {
      let excerpt = "";
      try {
        const first = resolve(info.repoRoot, conflictFiles[0]);
        if (existsSync(first) && !lstatSync(first).isSymbolicLink() && isInsideDir(first, info.repoRoot)) {
          excerpt = readFileSync(first, "utf8").split(/\r?\n/).slice(0, 60).join("\n");
        }
      } catch { /* ignore */ }
      return { status: "conflict", conflictFiles, conflictExcerpt: excerpt };
    }

    await runGit(info.repoRoot, ["merge", "--abort"]);
    return { status: "error", error: (merge.stderr || merge.stdout || "Merge failed.").trim() };
  }

  async resolveConflict(info: ChildWorktreeInfo, choice: "keepParent" | "keepChild" | "leave", commitTitle: string): Promise<WorktreeMergeOutcome> {
    if (choice === "leave") {
      await runGit(info.repoRoot, ["merge", "--abort"]);
      return { status: "error", error: "Left unmerged on child branch." };
    }
    const unmerged = await runGit(info.repoRoot, ["diff", "--name-only", "--diff-filter=U"]);
    const files = unmerged.stdout.split(/\r?\n/).map((s) => s.trim()).filter(Boolean);
    const side = choice === "keepParent" ? "--ours" : "--theirs";
    for (const file of files) {
      await runGit(info.repoRoot, ["checkout", side, "--", file]);
      await runGit(info.repoRoot, ["add", "--", file]);
    }
    const done = await runGit(info.repoRoot, ["commit", "--no-verify", "-m", `Merge child tab (${choice}): ${commitTitle.slice(0, 56)}`]);
    if (done.code !== 0) {
      return { status: "error", error: (done.stderr || done.stdout || "Could not finish conflict resolution.").trim() };
    }
    const sha = await runGit(info.repoRoot, ["rev-parse", "--short", "HEAD"]);
    await this.cleanupWorktree(info, true);
    return { status: "merged", mergeCommit: sha.stdout.trim() || undefined };
  }

  async cleanupWorktree(info: ChildWorktreeInfo, deleteBranch: boolean): Promise<void> {
    if (!isInsideDir(info.worktreePath, this.worktreesDir)) return;
    await runGit(info.repoRoot, ["worktree", "remove", "--force", info.worktreePath]);
    if (existsSync(info.worktreePath)) {
      try { rmSync(info.worktreePath, { recursive: true, force: true }); } catch { /* ignore */ }
    }
    if (deleteBranch) {
      await runGit(info.repoRoot, ["branch", "-D", info.branch]);
    }
  }
}
