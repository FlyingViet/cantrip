import { execFile } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { createWriteStream, existsSync, mkdirSync, renameSync, rmSync } from "node:fs";
import { dirname, join } from "node:path";
import { Readable } from "node:stream";
import { pipeline } from "node:stream/promises";

const APPLE_EPOCH_OFFSET = 978307200;
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const WINDOWS_RELEASES_API = "https://api.github.com/repos/FlyingViet/cantrip/releases?per_page=50";
const RELEASE_DOWNLOAD_BASE = "https://github.com/FlyingViet/cantrip/releases/download/";
const ALLOWED_DOWNLOAD_HOSTS = new Set([
  "github.com",
  "objects.githubusercontent.com",
  "release-assets.githubusercontent.com",
]);
const MAX_INSTALLER_BYTES = 350 * 1024 * 1024;

function nowApple(): number {
  return Date.now() / 1000 - APPLE_EPOCH_OFFSET;
}

// MARK: - Semver & Release Helpers (ported from legacy windows/src/shared/update.ts)

export function parseSemver(raw: string): [number, number, number] | null {
  const m = /^(?:windows-v|v)?(\d+)\.(\d+)\.(\d+)$/.exec(raw.trim());
  return m ? [Number(m[1]), Number(m[2]), Number(m[3])] : null;
}

export function compareSemver(a: [number, number, number], b: [number, number, number]): number {
  for (let i = 0; i < 3; i++) {
    if (a[i] !== b[i]) return a[i] - b[i];
  }
  return 0;
}

export function latestWindowsReleaseTag(releases: unknown): string | null {
  if (!Array.isArray(releases)) return null;
  let best: { tag: string; ver: [number, number, number] } | null = null;
  for (const r of releases as Array<{ tag_name?: unknown; draft?: unknown; prerelease?: unknown }>) {
    if (!r || r.draft === true || r.prerelease === true || typeof r.tag_name !== "string") continue;
    if (!r.tag_name.startsWith("windows-v")) continue;
    const ver = parseSemver(r.tag_name);
    if (!ver) continue;
    if (!best || compareSemver(ver, best.ver) > 0) best = { tag: r.tag_name, ver };
  }
  return best?.tag ?? null;
}

const INSTALLER_FILE_RE = /^Cantrip(?:Gateway)?-Setup-\d+\.\d+\.\d+(?:-x64)?\.exe$/;
const SHA512_B64_RE = /^[A-Za-z0-9+/]{86}==$/;

/** Parses top-level `path:` and `sha512:` from electron-builder's `latest.yml`, validating strict filename and digest format. */
export function parseLatestYml(yml: string): { path: string; sha512: string } | null {
  let filePath = "";
  let sha512 = "";
  for (const rawLine of yml.split(/\r?\n/)) {
    // Only accept top-level (unindented) keys so nested `files:` entries cannot override them.
    if (/^\s/.test(rawLine)) continue;
    const line = rawLine.trim();
    if (!filePath && line.startsWith("path:")) {
      filePath = line.slice(5).trim().replace(/^["']|["']$/g, "");
    } else if (!sha512 && line.startsWith("sha512:")) {
      sha512 = line.slice(7).trim().replace(/^["']|["']$/g, "");
    }
  }
  if (!INSTALLER_FILE_RE.test(filePath) || !SHA512_B64_RE.test(sha512)) {
    return null;
  }
  return { path: filePath, sha512 };
}

export function isAllowedDownloadURL(rawURL: string): boolean {
  try {
    const u = new URL(rawURL);
    if (u.protocol !== "https:") return false;
    if (u.username || u.password) return false;
    if (u.port && u.port !== "443") return false;
    return ALLOWED_DOWNLOAD_HOSTS.has(u.hostname.toLowerCase());
  } catch {
    return false;
  }
}

// MARK: - 1. Windows Host Maintenance & Verified Self-Update (/api/v1/maintenance)

export type HostMaintenanceAction = "check" | "update" | "restart";

export interface HostMaintenanceJob {
  request: { id: string; action: HostMaintenanceAction; revision: string };
  phase: "starting" | "checking" | "updating" | "restarting" | "succeeded" | "failed";
  message: string;
  output: string;
  startedAt: number;
  finishedAt?: number;
}

export interface MaintenanceCallbacks {
  version: string;
  isPackaged: boolean;
  busySessionsCount: () => number;
  fetchImpl?: typeof fetch;
  onRestart?: () => void;
  onInstallUpdate?: (installerPath: string) => void;
}

export class HostMaintenanceEngine {
  private revision = randomUUID().toUpperCase();
  private acceptedRequestIDs: string[] = [];
  private latestVersion: string | undefined;
  private latestTag: string | undefined;
  private installedBuild: string | undefined;
  private checkedAt: number | undefined;
  private job: HostMaintenanceJob | undefined;
  private readonly updatesDir: string;
  private readonly fetchImpl: typeof fetch;

  constructor(dataDir: string, private readonly callbacks: MaintenanceCallbacks) {
    this.updatesDir = join(dataDir, "updates");
    this.fetchImpl = callbacks.fetchImpl ?? globalThis.fetch.bind(globalThis);
  }

  snapshot(): Record<string, unknown> {
    const actions: HostMaintenanceAction[] = ["check", "update", "restart"];
    return {
      revision: this.revision,
      available: true,
      runningBuild: `v${this.callbacks.version}`,
      ...(this.installedBuild ? { installedBuild: this.installedBuild } : {}),
      busySessions: this.callbacks.busySessionsCount(),
      ...(this.checkedAt ? { checkedAt: this.checkedAt } : {}),
      ...(this.job ? { job: this.job } : {}),
      acceptedRequestIDs: this.acceptedRequestIDs,
      install: "release",
      ...(this.latestVersion ? { latestVersion: this.latestVersion } : {}),
      actions,
    };
  }

  submit(body: Record<string, unknown>): { status: number; body: Record<string, unknown> } {
    const id = typeof body.id === "string" ? body.id.trim().toUpperCase() : "";
    const action = typeof body.action === "string" ? body.action : "";
    const rev = typeof body.revision === "string" ? body.revision.trim() : "";

    if (!UUID_RE.test(id)) return { status: 400, body: { error: "Provide a valid UUID request id." } };
    if (action !== "check" && action !== "update" && action !== "restart") {
      return { status: 400, body: { error: `Unsupported maintenance action '${action}'.` } };
    }
    if (this.acceptedRequestIDs.includes(id)) {
      return { status: 202, body: this.snapshot() };
    }
    if (rev !== this.revision) {
      return { status: 409, body: { error: "Maintenance status changed. Refresh and try again.", ...this.snapshot() } };
    }
    if (this.job && this.job.phase !== "succeeded" && this.job.phase !== "failed") {
      return { status: 409, body: { error: "A maintenance job is already running.", ...this.snapshot() } };
    }
    if ((action === "update" || action === "restart") && this.callbacks.busySessionsCount() > 0) {
      return { status: 409, body: { error: "Wait for active runs to finish before restarting or updating.", ...this.snapshot() } };
    }

    this.acceptedRequestIDs.unshift(id);
    if (this.acceptedRequestIDs.length > 20) this.acceptedRequestIDs.length = 20;
    this.revision = randomUUID().toUpperCase();

    const startedAt = nowApple();
    this.job = {
      request: { id, action, revision: rev },
      phase: action === "check" ? "checking" : action === "update" ? "updating" : "restarting",
      message: action === "check" ? "Checking GitHub Releases for Cantrip for Windows…" : action === "update" ? "Checking & downloading latest Windows release…" : "Restarting Cantrip…",
      output: "",
      startedAt,
    };

    if (action === "check") {
      void this.runCheck();
    } else if (action === "update") {
      void this.runUpdate();
    } else {
      this.job.phase = "succeeded";
      this.job.finishedAt = nowApple();
      this.job.message = "Restart scheduled.";
      setTimeout(() => this.callbacks.onRestart?.(), 400).unref();
    }

    return { status: 202, body: this.snapshot() };
  }

  private async fetchChecked(url: string, accept = "application/octet-stream"): Promise<Response> {
    let current = url;
    for (let hop = 0; hop < 5; hop++) {
      if (!isAllowedDownloadURL(current)) {
        throw new Error(`Blocked unexpected update download host: ${current}`);
      }
      const res = await this.fetchImpl(current, {
        method: "GET",
        headers: { accept, "user-agent": `Cantrip-Windows/${this.callbacks.version}` },
        redirect: "manual",
        credentials: "omit",
        signal: AbortSignal.timeout(30_000),
      });
      if ([301, 302, 303, 307, 308].includes(res.status)) {
        const loc = res.headers.get("location");
        if (!loc) throw new Error("Redirect missing Location header.");
        current = new URL(loc, current).toString();
        continue;
      }
      return res;
    }
    throw new Error("Too many redirects while downloading update.");
  }

  private async resolveLatestTag(): Promise<{ tag: string; version: string } | null> {
    const res = await this.fetchImpl(WINDOWS_RELEASES_API, {
      headers: {
        accept: "application/vnd.github+json",
        "user-agent": `Cantrip-Windows/${this.callbacks.version}`,
      },
      redirect: "manual",
      credentials: "omit",
      signal: AbortSignal.timeout(15_000),
    });
    if (!res.ok) throw new Error(`GitHub releases returned HTTP ${res.status}`);
    const tag = latestWindowsReleaseTag(await res.json());
    if (!tag) return null;
    return { tag, version: tag.slice("windows-v".length) };
  }

  private async runCheck(): Promise<void> {
    try {
      const latest = await this.resolveLatestTag();
      this.checkedAt = nowApple();
      if (!latest) {
        if (this.job) {
          this.job.phase = "succeeded";
          this.job.finishedAt = nowApple();
          this.job.message = `Cantrip v${this.callbacks.version} is running (no published windows-v* release yet).`;
        }
        return;
      }
      this.latestTag = latest.tag;
      this.latestVersion = `v${latest.version}`;
      const cur = parseSemver(this.callbacks.version);
      const next = parseSemver(latest.version);
      const newer = cur && next && compareSemver(next, cur) > 0;
      if (this.job) {
        this.job.phase = "succeeded";
        this.job.finishedAt = nowApple();
        this.job.message = newer
          ? `Update available: Cantrip v${latest.version} (running v${this.callbacks.version}).`
          : `Cantrip v${this.callbacks.version} is up to date.`;
      }
    } catch (error) {
      if (this.job) {
        this.job.phase = "failed";
        this.job.finishedAt = nowApple();
        this.job.message = error instanceof Error ? error.message : String(error);
      }
    }
  }

  private async runUpdate(): Promise<void> {
    try {
      if (!this.callbacks.isPackaged) {
        throw new Error("In-app updates are only available in installed Windows builds.");
      }
      const latest = await this.resolveLatestTag();
      this.checkedAt = nowApple();
      if (!latest) throw new Error("No published windows-v* release found on GitHub.");
      this.latestTag = latest.tag;
      this.latestVersion = `v${latest.version}`;

      const cur = parseSemver(this.callbacks.version);
      const next = parseSemver(latest.version);
      if (cur && next && compareSemver(next, cur) <= 0) {
        if (this.job) {
          this.job.phase = "succeeded";
          this.job.finishedAt = nowApple();
          this.job.message = `Already on latest release v${this.callbacks.version}.`;
        }
        return;
      }

      const feedBase = `${RELEASE_DOWNLOAD_BASE}${encodeURIComponent(latest.tag)}`;
      const ymlRes = await this.fetchChecked(`${feedBase}/latest.yml`, "text/plain");
      if (!ymlRes.ok) throw new Error(`Release ${latest.tag} is missing latest.yml (HTTP ${ymlRes.status}).`);
      const parsed = parseLatestYml(await ymlRes.text());
      if (!parsed) throw new Error("Release latest.yml is invalid or missing sha512.");

      const dlRes = await this.fetchChecked(`${feedBase}/${encodeURIComponent(parsed.path)}`);
      if (!dlRes.ok || !dlRes.body) throw new Error(`Could not download ${parsed.path} (HTTP ${dlRes.status}).`);

      mkdirSync(this.updatesDir, { recursive: true, mode: 0o700 });
      const tmpFile = join(this.updatesDir, `${parsed.path}.part`);
      const finalFile = join(this.updatesDir, parsed.path);
      const hash = createHash("sha512");
      let total = 0;

      try {
        const readable = Readable.fromWeb(dlRes.body as unknown as import("node:stream/web").ReadableStream<Uint8Array>);
        async function* metered(src: AsyncIterable<Uint8Array>) {
          for await (const chunk of src) {
            total += chunk.length;
            if (total > MAX_INSTALLER_BYTES) throw new Error("Installer exceeds 350 MiB safety cap.");
            hash.update(chunk);
            yield chunk;
          }
        }
        await pipeline(metered(readable), createWriteStream(tmpFile, { mode: 0o600 }));
        const actualSha512 = hash.digest("base64");
        if (actualSha512 !== parsed.sha512) {
          throw new Error("Downloaded installer SHA-512 verification failed.");
        }
        renameSync(tmpFile, finalFile);
      } catch (err) {
        try { rmSync(tmpFile, { force: true }); } catch { /* ignore */ }
        throw err;
      }

      if (this.callbacks.busySessionsCount() > 0) {
        this.installedBuild = `v${latest.version}`;
        if (this.job) {
          this.job.phase = "failed";
          this.job.finishedAt = nowApple();
          this.job.message = `Verified ${parsed.path}, but active sessions started during download. Retry Update once idle.`;
        }
        return;
      }
      this.installedBuild = `v${latest.version}`;
      if (this.job) {
        this.job.phase = "succeeded";
        this.job.finishedAt = nowApple();
        this.job.message = `Verified ${parsed.path} (SHA-512 OK). Launching installer…`;
      }
      setTimeout(() => this.callbacks.onInstallUpdate?.(finalFile), 500).unref();
    } catch (error) {
      if (this.job) {
        this.job.phase = "failed";
        this.job.finishedAt = nowApple();
        this.job.message = error instanceof Error ? error.message : String(error);
      }
    }
  }
}

// MARK: - 2. GitHub Builds Monitor (/api/v1/github/builds)

const GH_SSH_PREFIX = `git${"@"}github.com:`;

function parseGitHubRepoFromRemote(remoteURL: string): string | null {
  const cleaned = remoteURL.trim();
  if (cleaned.toLowerCase().startsWith(GH_SSH_PREFIX)) {
    const rest = cleaned.slice(GH_SSH_PREFIX.length);
    const ssh = /^([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+?)(?:\.git)?$/i.exec(rest);
    if (ssh) return ssh[1];
  }
  const https = /^https?:\/\/(?:www\.)?github\.com\/([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+?)(?:\.git)?\/?$/i.exec(cleaned);
  if (https) return https[1];
  return null;
}

function runCmd(bin: string, args: string[], cwd?: string, timeoutMs = 10_000): Promise<{ ok: boolean; stdout: string; stderr: string }> {
  return new Promise((resolve) => {
    execFile(bin, args, { cwd, timeout: timeoutMs, windowsHide: true, maxBuffer: 2 * 1024 * 1024 }, (err, stdout, stderr) => {
      resolve({ ok: !err, stdout: String(stdout ?? ""), stderr: String(stderr ?? "") });
    });
  });
}

export class HostBuildsMonitor {
  private lastSnapshot: Record<string, unknown> = { repositories: [], isRefreshing: false };
  private lastRefreshAt = 0;
  private refreshing = false;

  constructor(private readonly getWorkdirs: () => string[]) {}

  snapshot(): Record<string, unknown> {
    if (!this.refreshing && Date.now() - this.lastRefreshAt >= 60_000) {
      void this.refresh();
    }
    return { ...this.lastSnapshot, isRefreshing: this.refreshing };
  }

  async refresh(): Promise<Record<string, unknown>> {
    if (this.refreshing) return this.lastSnapshot;
    this.refreshing = true;
    try {
      const repos = new Set<string>();
      for (const dir of this.getWorkdirs()) {
        if (!dir || !existsSync(dir)) continue;
        const remote = await runCmd("git", ["-c", "core.fsmonitor=false", "remote", "get-url", "origin"], dir, 3000);
        if (remote.ok) {
          const slug = parseGitHubRepoFromRemote(remote.stdout);
          if (slug) repos.add(slug);
        }
      }

      if (repos.size === 0) {
        this.lastSnapshot = { repositories: [], isRefreshing: false };
        this.lastRefreshAt = Date.now();
        return this.lastSnapshot;
      }

      const authCheck = await runCmd("gh", ["auth", "status"], undefined, 5000);
      if (!authCheck.ok) {
        this.lastSnapshot = {
          repositories: [],
          isRefreshing: false,
          error: "GitHub CLI (gh) is not installed or signed in on this PC.",
        };
        this.lastRefreshAt = Date.now();
        return this.lastSnapshot;
      }

      const repoEntries: Array<Record<string, unknown>> = [];
      const checkedAt = new Date().toISOString();
      for (const slug of [...repos].slice(0, 6)) {
        const res = await runCmd(
          "gh",
          [
            "run", "list", "-R", slug, "--limit", "8",
            "--json", "databaseId,workflowName,displayTitle,number,attempt,headBranch,headSha,status,createdAt,startedAt,url",
          ],
          undefined,
          8000,
        );
        const appName = slug.split("/")[1] ?? slug;
        if (!res.ok) {
          repoEntries.push({
            repository: slug,
            app: appName,
            runner: "GitHub Actions",
            runnerStatus: "unknown",
            busy: false,
            checkedAt,
            jobs: [],
            warning: res.stderr.trim() || "Could not list workflow runs.",
          });
          continue;
        }
        let runs: Array<Record<string, unknown>> = [];
        try { runs = JSON.parse(res.stdout) as Array<Record<string, unknown>>; } catch { runs = []; }
        const active = runs.filter((r) => ["queued", "in_progress", "waiting", "pending", "requested"].includes(String(r.status ?? "")));
        const jobs = active.map((r) => ({
          id: `${slug}/run/${r.databaseId}`,
          workflow: String(r.workflowName ?? "Workflow"),
          title: String(r.displayTitle ?? r.workflowName ?? "Build"),
          number: Number(r.number ?? 0),
          attempt: Number(r.attempt ?? 1),
          branch: String(r.headBranch ?? "main"),
          commit: String(r.headSha ?? "").slice(0, 7),
          status: String(r.status ?? "queued"),
          job: String(r.workflowName ?? "build"),
          createdAt: String(r.createdAt ?? checkedAt),
          ...(typeof r.startedAt === "string" && r.startedAt ? { startedAt: r.startedAt } : {}),
          url: String(r.url ?? `https://github.com/${slug}/actions`),
          assignment: { kind: "githubHosted" },
        }));
        repoEntries.push({
          repository: slug,
          app: appName,
          runner: "GitHub Actions",
          runnerStatus: "online",
          busy: jobs.some((j) => j.status === "in_progress"),
          checkedAt,
          jobs,
        });
      }

      this.lastSnapshot = { repositories: repoEntries, isRefreshing: false };
      this.lastRefreshAt = Date.now();
      return this.lastSnapshot;
    } finally {
      this.refreshing = false;
    }
  }
}

export { parseGitHubRepoFromRemote };
