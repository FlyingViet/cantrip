import { createHash, randomBytes, timingSafeEqual } from "node:crypto";
import * as http from "node:http";
import type { Socket } from "node:net";
import * as tls from "node:tls";
import { gzipSync } from "node:zlib";
import type { SecretBox } from "../store";
import { CLIENT_PSK_PREFIX, PSK_CIPHERS, PSK_IDENTITY, pskKey } from "../transport";
import { listPrivateLocalModels, scopedLocalAPIKey, StandardHostBackendRuntime, type HostBackendRuntime } from "./backends";
import { HostAgentsEngine } from "./agentsEngine";
import { HostAutonomyEngine } from "./autonomyEngine";
import { HostCliPipeServer } from "./cliPipe";
import { HostBackendMonitor } from "./cliDiscovery";
import { HostHomeEngine } from "./homeEngine";
import { HostMCPStore, HostMemoryReader, HostSkillsStore } from "./hostExtras";
import { HostBuildsMonitor, HostMaintenanceEngine } from "./hostOps";
import { HostSpacesEngine } from "./spacesEngine";
import {
  HostConfigStore,
  buildPairingLink,
  configureTailscaleServe,
  detectTailscaleDNSName,
  generatePairingToken,
  localLANIPv4Addresses,
  type HostListenerStatus,
} from "./hostConfig";
import { AgentPolicyStore, CantripHookEngine } from "./policyAndHooks";
import { HOME_BG_SESSION_ID, HostSessionManager } from "./sessionManager";
import { existsSync } from "node:fs";
import { join } from "node:path";
import { homedir, hostname } from "node:os";
import { CLUSTER_PROTOCOL_VERSION, CLUSTER_ROUTE_PREFIX } from "./cluster/protocol";
import type { HostCluster, HostClusterOptions } from "./cluster/hostCluster";
import type { ScreenState } from "./cluster/adoptionHost";
import { addAdoption, adoptionAllowed } from "./cluster/adoptionPage";
import { singleDeviceStatus } from "./cluster/status";

export const LOCAL_CLIENT_KEY_HEADER = "x-cantrip-local-key";
const MAX_JSON_BODY_BYTES = 8 * 1024 * 1024;
const TOKEN_CALLER = "token";
const MAX_CHUNK_BODY_BYTES = 16 * 1024 * 1024;

export interface WindowsHostOptions {
  dataDir: string;
  secretBox: SecretBox;
  /** App version reported in `/api/v1/maintenance` and `cantrip status`. */
  appVersion?: string;
  isPackaged?: boolean;
  /** Optional custom backend runtime (for deterministic tests). */
  backendRuntime?: HostBackendRuntime;
  /** Override loopback bind port (0 = ephemeral in tests). */
  loopbackPortOverride?: number;
  /** Called when host settings affecting tray/login-item/hotkey change. */
  onSettingsChanged?: () => void;
  /** Called when Maintenance triggers an app restart. */
  onRestart?: () => void;
  /** Called when Maintenance has verified and staged a Windows release installer. */
  onInstallUpdate?: (installerPath: string) => void;
  /** Optional fetch override for Maintenance tests. */
  fetchImpl?: typeof fetch;
  /** Tests: this computer's Tailscale address, instead of asking Tailscale. */
  detectTailscale?: typeof detectTailscaleDNSName;
  /** Tests: where the cluster keeps its key and who confirms, instead of Credential Manager and Windows Hello. */
  clusterOverrides?: Partial<Pick<HostClusterOptions, "keyStore" | "confirmOwner" | "workersFile" | "probe" | "adoption" | "voter" | "push">>;
  /** The window with this PC's adoption code, while it shows one. */
  showAdoption?: (state: ScreenState) => void;
  /** Tells the owner at this PC what a phone did from elsewhere. */
  showNotice?: (title: string, body: string) => void;
  /** Optional log sink (never logs secrets or message content). */
  log?: (line: string) => void;
}

/**
 * Full Cantrip Host server for Windows:
 * - Always listens on loopback HTTP (`127.0.0.1:<port>`) for local "This PC" UI and Tailscale Serve.
 * - When `remoteAccessEnabled` is on, also binds an encrypted LAN TLS-PSK listener
 *   (`ECDHE-PSK-CHACHA20-POLY1305`, identity `cantrip-remote-v1`, key `SHA256(token)`).
 * - Implements the exact `/api/v1/*` protocol shared with Cantrip Agent iOS, macOS, and Gateway Windows.
 */
export class WindowsHostServer {
  readonly configStore: HostConfigStore;
  readonly policyStore: AgentPolicyStore;
  readonly hookEngine: CantripHookEngine;
  readonly monitor: HostBackendMonitor;
  readonly sessions: HostSessionManager;
  readonly autonomy: HostAutonomyEngine;
  readonly home: HostHomeEngine;
  readonly agents: HostAgentsEngine;
  readonly spaces: HostSpacesEngine;
  readonly memory: HostMemoryReader;
  readonly mcp: HostMCPStore;
  readonly skills: HostSkillsStore;
  readonly builds: HostBuildsMonitor;
  readonly maintenance: HostMaintenanceEngine;
  readonly cliPipe: HostCliPipeServer;
  readonly localKey = randomBytes(32).toString("base64url");

  private httpServer: http.Server | null = null;
  private lanServer: tls.Server | null = null;
  private readonly lanSockets = new Set<tls.TLSSocket>();
  /** Whose connection each one is: a paired client's ID, or `TOKEN_CALLER`. This PC's own window isn't listed. */
  private readonly callers = new Map<Socket, { id: string; res: http.ServerResponse }>();
  private actualLoopbackPort = 0;
  private actualLANPort: number | null = null;
  private detectedTailscaleURL = "";
  private readonly log: (line: string) => void;

  /** Loaded only when a kernel file exists or a cluster request arrives: a single device never loads
   *  the cluster code, libsodium or node:sqlite. */
  private cluster: HostCluster | null = null;
  private clusterLoad: Promise<HostCluster> | null = null;

  private clusterFilesExist(): boolean {
    return ["kernel.sqlite", "membership.json"].some((name) => existsSync(join(this.options.dataDir, "cluster", name)));
  }

  private loadCluster(): Promise<HostCluster> {
    if (!this.clusterLoad) {
      this.clusterLoad = import("./cluster/hostCluster.js").then(async (m) => {
        const cluster = await m.createHostCluster({
          dataDir: this.options.dataDir,
          hostName: () => this.configStore.current.hostName || hostname(),
          config: this.configStore,
          policy: this.policyStore,
          mcp: this.mcp,
          skills: this.skills,
          monitor: this.monitor,
          listener: () => this.listenerStatus(),
          applyChanges: async (changes) => {
            const reply = await this.saveSettingsChanges(changes, false);
            if (reply) throw new m.SettingsRefusal(reply.status, String(reply.body.error), reply.body.fields as Record<string, string> | undefined);
          },
          workersFile: join(homedir(), ".cache", "Cantrip", "fleet", "workers.json"),
          version: this.options.appVersion,
          log: this.log,
          pairing: {
            tokens: () => this.configStore.pairingTokens(),
            replace: () => {
              this.configStore.replacePairingToken();
              this.endConnections(TOKEN_CALLER);
            },
          },
          clientGone: (id) => this.endConnections(id),
          notify: this.options.showNotice,
          ...this.options.clusterOverrides,
          adoption: { showScreen: this.options.showAdoption, notify: this.options.showNotice, ...this.options.clusterOverrides?.adoption },
        });
        this.cluster = cluster;
        return cluster;
      });
    }
    return this.clusterLoad;
  }

  constructor(private readonly options: WindowsHostOptions) {
    this.log = options.log ?? (() => {});
    this.configStore = new HostConfigStore(join(options.dataDir, "host-config.json"), options.secretBox);
    this.policyStore = new AgentPolicyStore(join(options.dataDir, "policy.json"));
    this.hookEngine = new CantripHookEngine(options.dataDir);
    this.monitor = new HostBackendMonitor(() => this.configStore.current);
    const runtime = options.backendRuntime ?? new StandardHostBackendRuntime(this.monitor);
    this.sessions = new HostSessionManager(
      options.dataDir,
      this.configStore,
      this.policyStore,
      this.hookEngine,
      runtime,
      this.monitor,
    );
    this.sessions.setOnAlert((alert) => this.cluster?.push.tell(alert));
    this.autonomy = new HostAutonomyEngine(options.dataDir);
    this.home = new HostHomeEngine(
      options.dataDir,
      this.configStore,
      this.policyStore,
      this.hookEngine,
      runtime,
      HOME_BG_SESSION_ID,
    );
    this.memory = new HostMemoryReader(() => this.configStore.current.memoryDir);
    this.mcp = new HostMCPStore(options.dataDir);
    this.skills = new HostSkillsStore(options.dataDir);
    this.spaces = new HostSpacesEngine(options.dataDir, {
      onAskHome: (prompt) => {
        this.sessions.homeSession.sendMessage({ text: prompt, mode: "auto" });
      },
      onRunTask: (taskID) => {
        const res = this.home.runTaskNow(taskID);
        return { ok: res.status >= 200 && res.status < 300, error: typeof res.body.error === "string" ? res.body.error : undefined };
      },
    });
    this.agents = new HostAgentsEngine(options.dataDir, {
      availableMCPServers: () => {
        const snap = this.mcp.snapshot() as { servers?: Array<{ name?: string }> };
        return Array.isArray(snap.servers) ? snap.servers.map((s) => String(s.name ?? "")).filter(Boolean) : [];
      },
      ensureAgentSession: (agent, guardrailPresets) => {
        const sid = agent.sessionID || `A6E00000-${agent.id.slice(0, 4)}-4A6E-8000-${agent.id.replace(/-/g, "").slice(0, 12)}`;
        return this.sessions.ensureAgentSession(sid, agent.name, agent.privacyMode === "localOnly", {
          agentID: agent.id,
          canAccessCodingProjects: agent.canAccessCodingProjects,
          allowedMCPServers: agent.allowedMCPServers,
          guardrailPresets,
          codingWorkdirs: this.sessions.allTabs.map((t) => t.workdir).filter(Boolean),
        }).summary();
      },
      disposeAgentSession: (sessionID) => this.sessions.disposeAgentSession(sessionID),
      getAgentSessionSummary: (sessionID) => this.sessions.getSession(sessionID)?.summary() ?? null,
      getSpacesForIDs: (ids) => this.spaces.summariesForIDs(ids),
      getTasksForIDs: (ids) => {
        const set = new Set(ids.map((i) => i.toUpperCase()));
        const snap = this.home.tasksSnapshot() as { tasks?: Array<Record<string, unknown>> };
        return (snap.tasks ?? [])
          .filter((t) => set.has(String(t.id ?? "").toUpperCase()))
          .map((t) => ({ id: t.id, title: t.title, schedule: t.schedule ?? "", enabled: t.enabled !== false, state: t.state ?? "idle" }));
      },
    });
    this.builds = new HostBuildsMonitor(() => this.sessions.allTabs.map((t) => t.workdir));
    this.maintenance = new HostMaintenanceEngine(options.dataDir, {
      version: options.appVersion ?? "0.4.0",
      isPackaged: Boolean(options.isPackaged),
      busySessionsCount: () => this.sessions.allTabs.filter((t) => t.isStreaming || t.terminal.isRunning).length
        + (this.sessions.homeSession.isStreaming ? 1 : 0),
      fetchImpl: options.fetchImpl,
      onRestart: options.onRestart && (() => void this.leaves("restart").finally(options.onRestart)),
      onInstallUpdate: options.onInstallUpdate && ((path) => void this.leaves("restart").finally(() => options.onInstallUpdate!(path))),
    });
    this.cliPipe = new HostCliPipeServer(options.dataDir, (cmd, args, body) => this.handleCliCommand(cmd, args, body));
    this.configStore.setOnMutate(() => {
      this.cluster?.settings.settle();
      this.options.onSettingsChanged?.();
    });
  }

  /** Tells a cluster's main device why this PC goes quiet. A single device has nobody to tell. */
  async leaves(kind: "restart" | "sleep"): Promise<void> {
    await this.cluster?.member.leaves(kind);
  }

  get loopbackPort(): number {
    return this.actualLoopbackPort;
  }

  get lanPort(): number | null {
    return this.actualLANPort;
  }

  get token(): string {
    return this.configStore.token;
  }

  get loopbackOrigin(): string {
    return `http://127.0.0.1:${this.actualLoopbackPort}/`;
  }

  listenerStatus(): HostListenerStatus {
    return {
      loopbackPort: this.actualLoopbackPort,
      lanPort: this.actualLANPort,
      lanAddresses: localLANIPv4Addresses(),
      tailscaleURL: this.configStore.current.tailscaleURL || this.detectedTailscaleURL,
    };
  }

  pairingLink(): string {
    const status = this.listenerStatus();
    const lanIP = status.lanAddresses[0];
    const directAddress = status.lanPort && lanIP ? `${lanIP}:${status.lanPort}` : "";
    return buildPairingLink({
      token: this.configStore.token,
      name: this.configStore.current.hostName,
      tailscaleURL: status.tailscaleURL || undefined,
      directAddress: directAddress || undefined,
    });
  }

  async start(): Promise<void> {
    if (this.httpServer) return;
    // One device: the way to add another one, without loading the cluster code.
    this.configStore.setClusterView({
      stamp: () => null,
      decorate: (manifest, local) => addAdoption(manifest, { local, alone: true, allowed: adoptionAllowed(join(this.options.dataDir, "cluster")), clustered: false, host: this.configStore.current.hostName, also: [], found: [] }),
    });
    if (this.clusterFilesExist()) await this.loadCluster();
    const server = http.createServer((req, res) => {
      void this.handleRequest(req, res);
    });

    const preferredPort = this.options.loopbackPortOverride !== undefined
      ? this.options.loopbackPortOverride
      : this.configStore.current.loopbackPort;

    try {
      await listenServer(server, preferredPort, "127.0.0.1");
    } catch {
      // If default 8765 is occupied, fall back to an ephemeral loopback port so local "This PC" still boots.
      await listenServer(server, 0, "127.0.0.1");
    }
    const addr = server.address();
    this.actualLoopbackPort = typeof addr === "object" && addr ? addr.port : 0;
    this.httpServer = server;
    this.log(`host: loopback listening on http://127.0.0.1:${this.actualLoopbackPort}`);

    await this.syncLANListener();
    void (this.options.detectTailscale ?? detectTailscaleDNSName)().then((url) => {
      if (url) this.detectedTailscaleURL = url;
    });
    this.monitor.start();
    this.autonomy.start();
    this.home.start();
    try {
      await this.cliPipe.start();
    } catch (error) {
      this.log(`host: CLI pipe start skipped: ${error instanceof Error ? error.message : String(error)}`);
    }
  }

  /** The window with the adoption code was closed. */
  closeAdoption(): void {
    this.cluster?.settings.adoption.screen.close();
  }

  async syncLANListener(): Promise<void> {
    const cfg = this.configStore.current;
    if (!cfg.remoteAccessEnabled) {
      await this.stopLANListener();
      return;
    }
    if (this.lanServer && (cfg.lanPort === 0 || cfg.lanPort === this.actualLANPort)) {
      return;
    }
    await this.stopLANListener();
    if (!this.httpServer) return;

    const tlsServer = tls.createServer({
      ciphers: PSK_CIPHERS,
      minVersion: "TLSv1.2",
      maxVersion: "TLSv1.2",
      pskCallback: (_socket, identity) => {
        const key = identity.startsWith(CLIENT_PSK_PREFIX) ? this.cluster?.clients.lanSecret(identity.slice(CLIENT_PSK_PREFIX.length)) : null;
        if (key) return pskKey(key);
        if (identity !== PSK_IDENTITY) return null;
        return pskKey(this.configStore.token);
      },
    });
    tlsServer.on("secureConnection", (socket) => {
      this.lanSockets.add(socket);
      socket.once("close", () => this.lanSockets.delete(socket));
      this.httpServer?.emit("connection", socket);
    });
    tlsServer.on("tlsClientError", () => { /* bad PSK or probe */ });

    try {
      await listenServer(tlsServer, cfg.lanPort, "0.0.0.0");
      const addr = tlsServer.address();
      this.actualLANPort = typeof addr === "object" && addr ? addr.port : null;
      this.lanServer = tlsServer;
      this.log(`host: encrypted LAN TLS-PSK listening on port ${this.actualLANPort}`);
    } catch (error) {
      this.log(`host: LAN TLS-PSK listener failed: ${error instanceof Error ? error.message : String(error)}`);
      try { tlsServer.close(); } catch { /* ignore */ }
      this.lanServer = null;
      this.actualLANPort = null;
    }
  }

  private async stopLANListener(): Promise<void> {
    const srv = this.lanServer;
    this.lanServer = null;
    this.actualLANPort = null;
    for (const sock of this.lanSockets) {
      try { sock.destroy(); } catch { /* ignore */ }
    }
    this.lanSockets.clear();
    if (!srv) return;
    await new Promise<void>((resolve) => srv.close(() => resolve()));
  }

  async stop(): Promise<void> {
    this.monitor.stop();
    this.autonomy.stop();
    this.home.stop();
    await this.cliPipe.stop();
    this.configStore.clearPending();
    this.sessions.disposeAll();
    await this.stopLANListener();
    this.cluster?.close();
    this.cluster = null;
    this.clusterLoad = null;
    const srv = this.httpServer;
    this.httpServer = null;
    this.actualLoopbackPort = 0;
    if (srv) {
      await new Promise<void>((resolve) => {
        srv.close(() => resolve());
        srv.closeAllConnections?.();
      });
    }
  }

  // MARK: - Auth & Helpers

  private endConnections(caller: string): void {
    for (const [socket, { id, res }] of this.callers) {
      if (id !== caller) continue;
      // A stream ends now. A request still at work gets its answer first: it may be the one that removed the client.
      if (res.headersSent) socket.destroy();
      else res.once("finish", () => socket.destroy());
    }
  }

  private readonly known = new WeakSet<Socket>();

  private remember(req: http.IncomingMessage, res: http.ServerResponse, id: string | null): void {
    if (!this.known.has(req.socket)) req.socket.once("close", () => this.callers.delete(req.socket));
    this.known.add(req.socket);
    if (id) this.callers.set(req.socket, { id, res });
    else this.callers.delete(req.socket);
  }

  private async clusterIfAny(): Promise<HostCluster | null> {
    return this.cluster ?? (this.clusterFilesExist() ? this.loadCluster() : null);
  }

  /** Paired clients with a key of their own. True when the request was one of theirs. */
  private async handleClients(req: http.IncomingMessage, res: http.ServerResponse, path: string, body: () => Promise<Record<string, unknown> | null>): Promise<boolean> {
    if (!path.startsWith("/api/v1/clients")) return false;
    const enrolls = path === "/api/v1/clients";
    if (req.method !== "POST" || !(enrolls || ["/api/v1/clients/challenge", "/api/v1/clients/session"].includes(path))) return false;
    if (enrolls && !this.isAuthorized(req)) {
      this.sendError(req, res, 401, "invalid pairing token");
      return true;
    }
    const json = await body(), clients = (await this.clusterIfAny())?.clients;
    try {
      if (!clients) throw Object.assign(new Error("This device has no cluster."), { code: "no-cluster", status: 404 });
      if (!json) throw Object.assign(new Error("Send a JSON object."), { code: "bad-request", status: 400 });
      this.sendJSON(req, res, 200, enrolls ? await clients.enroll(json) : path.endsWith("challenge") ? clients.challenge() : clients.session(json));
    } catch (error) {
      const e = error as { code?: string; status?: number; message: string };
      this.sendJSON(req, res, typeof e.status === "number" ? e.status : 500, { error: typeof e.status === "number" ? e.message : "The request failed.", code: e.code });
    }
    return true;
  }

  private isAuthorized(req: http.IncomingMessage): boolean {
    const provided = bearer(req);
    const expected = this.configStore.token;
    if (!provided || !expected) return false;
    const a = createHash("sha256").update(provided, "utf8").digest();
    const b = createHash("sha256").update(expected, "utf8").digest();
    return timingSafeEqual(a, b);
  }

  private isLocalClient(req: http.IncomingMessage): boolean {
    const provided = String(req.headers[LOCAL_CLIENT_KEY_HEADER] ?? "");
    if (!provided) return false;
    const a = Buffer.from(provided, "utf8");
    const b = Buffer.from(this.localKey, "utf8");
    return a.length === b.length && timingSafeEqual(a, b);
  }

  private sendJSON(req: http.IncomingMessage, res: http.ServerResponse, status: number, payload: unknown): void {
    const raw = Buffer.from(JSON.stringify(payload), "utf8");
    const headers: Record<string, string> = {
      "content-type": "application/json; charset=utf-8",
      "cache-control": "no-store",
      "x-content-type-options": "nosniff",
    };

    if (req.method === "GET" && status === 200) {
      const etag = `W/"${createHash("sha256").update(raw).digest("hex").slice(0, 24)}"`;
      headers.etag = etag;
      if (req.headers["if-none-match"] === etag) {
        res.writeHead(304, headers);
        res.end();
        return;
      }
    }

    const acceptsGzip = String(req.headers["accept-encoding"] ?? "").toLowerCase().includes("gzip");
    if (acceptsGzip && raw.length > 1024) {
      const gz = gzipSync(raw);
      headers["content-encoding"] = "gzip";
      res.writeHead(status, headers);
      res.end(gz);
      return;
    }
    res.writeHead(status, headers);
    res.end(raw);
  }

  private sendError(req: http.IncomingMessage, res: http.ServerResponse, status: number, error: string): void {
    this.sendJSON(req, res, status, { error });
  }

  private async readBody(req: http.IncomingMessage, limit: number): Promise<Buffer> {
    return new Promise((resolve, reject) => {
      const chunks: Buffer[] = [];
      let total = 0;
      req.on("data", (chunk: Buffer) => {
        total += chunk.length;
        if (total > limit) {
          req.destroy();
          reject(new Error("Request body too large."));
          return;
        }
        chunks.push(chunk);
      });
      req.on("end", () => resolve(Buffer.concat(chunks)));
      req.on("error", reject);
    });
  }

  private async readJSON(req: http.IncomingMessage, limit = MAX_JSON_BODY_BYTES): Promise<Record<string, unknown> | null> {
    const buf = await this.readBody(req, limit);
    if (!buf.length) return {};
    try {
      const parsed = JSON.parse(buf.toString("utf8"));
      return parsed && typeof parsed === "object" && !Array.isArray(parsed) ? (parsed as Record<string, unknown>) : null;
    } catch {
      return null;
    }
  }

  // MARK: - Router

  private async handleRequest(req: http.IncomingMessage, res: http.ServerResponse): Promise<void> {
    try {
      const method = (req.method ?? "GET").toUpperCase();
      const url = new URL(req.url ?? "/", "http://127.0.0.1");
      const pathname = url.pathname;

      if (method === "GET" && pathname === "/health") {
        const fields = this.cluster ? this.cluster.service.healthFields() : { protocol: CLUSTER_PROTOCOL_VERSION };
        this.sendJSON(req, res, 200, { status: "ok", host: "windows", ...fields });
        return;
      }

      if (pathname.startsWith(CLUSTER_ROUTE_PREFIX)) {
        const raw = method === "GET" ? "" : (await this.readBody(req, 1024 * 1024)).toString("utf8");
        const header = (name: string) => {
          const v = req.headers[name];
          return Array.isArray(v) ? v[0] : v;
        };
        const signed = { device: header("x-cantrip-device"), ts: header("x-cantrip-ts"), nonce: header("x-cantrip-nonce"), signature: header("x-cantrip-signature") };
        const cluster = await this.loadCluster();
        const reply = cluster.feed.takes(pathname) ? await cluster.feed.handle(method, pathname, signed, raw, (gone) => void res.once("close", gone)) : cluster.service.handle(method, pathname, signed, raw, req.socket.remoteAddress ?? "");
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }

      if (!pathname.startsWith("/api/v1/")) {
        this.sendError(req, res, 404, "Not found.");
        return;
      }

      // The page of a Mac in the cluster goes on with this device after a takeover, from the address it was opened at. Its
      // browser lets it read an answer only when this device names that address; its pass decides what it may do.
      const origin = req.headers.origin;
      if (origin && this.cluster?.clients.isPage(origin)) {
        res.setHeader("access-control-allow-origin", origin);
        res.setHeader("access-control-expose-headers", "ETag, X-Cantrip-Coordinator");
        res.setHeader("vary", "Origin");
        if (method === "OPTIONS") {
          res.writeHead(200, { "access-control-allow-methods": "GET, POST, PUT, DELETE", "access-control-allow-headers": "Authorization, Content-Type, If-None-Match, Last-Event-ID", "access-control-max-age": "600", "content-length": "0" });
          res.end();
          return;
        }
      }

      if (await this.handleClients(req, res, pathname, () => this.readJSON(req, 8 * 1024))) return;

      // The shared pairing token, or a pass that a client's own key got (cluster/clients.ts).
      const shared = this.isAuthorized(req), caller = shared ? null : this.cluster?.clients.caller(bearer(req)) ?? null;
      if (!shared && !caller) {
        this.sendError(req, res, 401, "invalid pairing token");
        return;
      }
      this.remember(req, res, caller?.client.id ?? (this.isLocalClient(req) ? null : TOKEN_CALLER));
      if (caller?.client.main) res.setHeader("x-cantrip-coordinator", this.cluster!.clients.rank(caller.client.id));
      // Taking over from a device that is gone: the approver's signature decides, not whether this device still hears who was removed.
      const takesOver = method === "POST" && ["/api/v1/cluster/takeover", "/api/v1/cluster/takeover/approve"].includes(pathname);
      if (caller?.limited && !takesOver && !(method === "GET" && ["/api/v1/cluster/status", "/api/v1/cluster/members"].includes(pathname))) {
        this.sendJSON(req, res, 503, { error: `${this.configStore.current.hostName || hostname()} hasn't heard from the device that coordinates for a while, so it can't check that this device is still paired.`, code: "cut-off" });
        return;
      }

      if (pathname === "/api/v1/notifications" || pathname === "/api/v1/notifications/opened") {
        // Only a coordinator with a cluster sends alerts from Windows, to clients with a key of their own.
        const push = this.cluster?.clients.active ? this.cluster.push : null;
        if (!push) return this.sendError(req, res, 404, "Not found.");
        const clear = method === "DELETE", opened = pathname.endsWith("/opened");
        if (method === "GET" && !opened) return this.sendJSON(req, res, 200, push.status());
        if (method !== "POST" && (!clear || opened)) return this.sendError(req, res, 405, "Method not allowed.");
        const body = await this.readJSON(req, 4096), { pushRegistration } = await import("./cluster/push.js");
        if (opened) return this.sendJSON(req, res, 200, { badge: 0 });
        if (!caller) return this.sendError(req, res, 409, "Update the app to get alerts from this PC.");
        const to = clear ? null : pushRegistration(body);
        if (!clear && !to) return this.sendError(req, res, 400, "Invalid notification registration.");
        try {
          push.register(caller.client.id, to);
        } catch (e) {
          const { status, message } = e as { status?: number; message: string };
          return this.sendError(req, res, status ?? 503, status ? message : "The cluster couldn't save that. Try again in a moment.");
        }
        return this.sendJSON(req, res, 200, push.status());
      }

      if (takesOver) {
        const json = await this.readJSON(req, 256 * 1024), cluster = await this.clusterIfAny();
        if (!cluster) return this.sendError(req, res, 404, "This device has no cluster.");
        if (!json) return this.sendError(req, res, 400, "Send a JSON object.");
        try {
          this.sendJSON(req, res, 200, pathname.endsWith("/approve") ? await cluster.takeover.approve(json) : cluster.takeover.ask(json));
        } catch (error) {
          const e = error as { code?: string; status?: number; message: string }, known = typeof e.status === "number";
          this.sendJSON(req, res, known ? e.status! : 500, { error: known ? e.message : "Taking over didn't work. Nothing changed.", code: known ? e.code : "failed" });
        }
        return;
      }

      if (pathname === "/api/v1/cluster/members" && method === "GET") {
        const cluster = await this.clusterIfAny();
        if (!cluster?.clients.active) return this.sendError(req, res, 404, "This device has no cluster.");
        this.sendJSON(req, res, 200, cluster.clients.members(caller?.client.id));
        return;
      }

      if (pathname === "/api/v1/cluster/status" && method === "GET") {
        const status = this.cluster || this.clusterFilesExist() ? (await this.loadCluster()).status(Date.now()) : singleDeviceStatus(this.configStore.current.hostName || hostname());
        this.sendJSON(req, res, 200, status);
        return;
      }

      if (pathname === "/api/v1/ready" && method === "GET") {
        this.sendJSON(req, res, 200, {
          status: "ready",
          sessions: this.sessions.allTabs.map((t) => t.summary()),
          supportsSettings: true,
          settingsRevision: this.configStore.revision,
        });
        return;
      }

      if (pathname === "/api/v1/live-status" && method === "GET") {
        this.sendJSON(req, res, 200, this.sessions.liveStatusSnapshot());
        return;
      }

      if (pathname === "/api/v1/sessions") {
        if (method === "GET") {
          this.sendJSON(req, res, 200, { ...this.sessions.listSnapshot(), ...(this.cluster?.clients.offers ? { clusterClients: true } : {}) });
          return;
        }
        if (method === "POST") {
          const body = await this.readJSON(req);
          if (!body) return this.sendError(req, res, 400, "Send a JSON object.");
          const tab = this.sessions.createTab({
            sectionID: typeof body.sectionID === "string" ? body.sectionID : null,
            workdir: typeof body.workdir === "string" ? body.workdir : undefined,
            title: typeof body.title === "string" ? body.title : undefined,
            isLocalPrivate: body.privateLocal === true || body.isLocalPrivate === true,
          });
          this.sendJSON(req, res, 201, { session: tab.detail() });
          return;
        }
        this.sendError(req, res, 405, "Method not allowed.");
        return;
      }

      if (pathname.startsWith("/api/v1/sessions/")) {
        await this.handleSessionRoutes(req, res, method, pathname, url.searchParams);
        return;
      }

      if (pathname === "/api/v1/sections" || pathname.startsWith("/api/v1/sections/")) {
        await this.handleSectionRoutes(req, res, method, pathname);
        return;
      }

      if (pathname === "/api/v1/home" || pathname.startsWith("/api/v1/home/")) {
        await this.handleHomeRoutes(req, res, method, pathname, url.searchParams);
        return;
      }

      if (pathname === "/api/v1/agents" || pathname.startsWith("/api/v1/agents/")) {
        await this.handleAgentRoutes(req, res, method, pathname);
        return;
      }

      if (pathname === "/api/v1/rules" || pathname.startsWith("/api/v1/rules/")) {
        await this.handleRuleRoutes(req, res, method, pathname);
        return;
      }

      if (pathname === "/api/v1/settings") {
        await this.handleSettingsRoute(req, res, method, url.searchParams.get("device") ?? "");
        return;
      }

      if (pathname === "/api/v1/backends") {
        if (method === "GET") {
          this.sendJSON(req, res, 200, this.monitor.snapshot());
          return;
        }
        if (method === "POST") {
          const body = await this.readJSON(req);
          if (!body) return this.sendError(req, res, 400, "Send a JSON object.");
          const reply = await this.monitor.handleAction(body);
          this.sendJSON(req, res, reply.status, reply.body);
          return;
        }
        this.sendError(req, res, 405, "Method not allowed.");
        return;
      }

      if (pathname === "/api/v1/hooks") {
        if (method === "GET") {
          this.sendJSON(req, res, 200, this.hookEngine.snapshot());
          return;
        }
        if (method === "POST") {
          const body = await this.readJSON(req);
          if (!body) return this.sendError(req, res, 400, "Send a JSON object.");
          const reply = await this.hookEngine.handleAction(body);
          this.sendJSON(req, res, reply.status, reply.body);
          return;
        }
        this.sendError(req, res, 405, "Method not allowed.");
        return;
      }

      if (pathname === "/api/v1/policy") {
        if (method === "GET") {
          this.sendJSON(req, res, 200, { policy: this.policyStore.current, file: this.policyStore.filePath });
          return;
        }
        if (method === "POST") {
          const body = await this.readJSON(req);
          if (!body) return this.sendError(req, res, 400, "Send a JSON object.");
          const updated = this.policyStore.update({
            enabled: typeof body.enabled === "boolean" ? body.enabled : undefined,
            rules: Array.isArray(body.rules) ? (body.rules as never) : undefined,
          });
          this.sendJSON(req, res, 200, { policy: updated, file: this.policyStore.filePath });
          return;
        }
        this.sendError(req, res, 405, "Method not allowed.");
        return;
      }

      if (pathname === "/api/v1/mcp") {
        if (method === "GET") {
          this.sendJSON(req, res, 200, this.mcp.snapshot());
          return;
        }
        if (method === "POST") {
          const body = await this.readJSON(req);
          if (!body) return this.sendError(req, res, 400, "Send a JSON object.");
          const reply = this.mcp.handleAction(body, this.isLocalClient(req));
          this.sendJSON(req, res, reply.status, reply.body);
          return;
        }
        this.sendError(req, res, 405, "Method not allowed.");
        return;
      }
      if (pathname === "/api/v1/skills") {
        if (method === "GET") {
          this.sendJSON(req, res, 200, this.skills.snapshot());
          return;
        }
        if (method === "POST") {
          const body = await this.readJSON(req);
          if (!body) return this.sendError(req, res, 400, "Send a JSON object.");
          const reply = this.skills.handleAction(body);
          this.sendJSON(req, res, reply.status, reply.body);
          return;
        }
        this.sendError(req, res, 405, "Method not allowed.");
        return;
      }
      if (pathname === "/api/v1/memory" && method === "GET") {
        this.sendJSON(req, res, 200, this.memory.catalog(url.searchParams.get("q") ?? "", url.searchParams.get("after")));
        return;
      }
      if (pathname === "/api/v1/memory/document" && method === "GET") {
        const id = url.searchParams.get("id") ?? "";
        const offset = Number.parseInt(url.searchParams.get("offset") ?? "0", 10);
        const rev = url.searchParams.get("revision");
        const reply = this.memory.readDocument(id, Number.isFinite(offset) ? offset : 0, rev);
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }
      if (pathname === "/api/v1/usage-fallback") {
        if (method === "GET") {
          this.sendJSON(req, res, 200, this.configStore.usageFallbackSnapshot());
          return;
        }
        if (method === "POST") {
          const body = await this.readJSON(req);
          if (!body) return this.sendError(req, res, 400, "Send a JSON object.");
          const reply = this.configStore.updateUsageFallback(body);
          this.sendJSON(req, res, reply.status, reply.body);
          return;
        }
        this.sendError(req, res, 405, "Method not allowed.");
        return;
      }
      if (pathname === "/api/v1/copilot/usage" && method === "GET") {
        this.sendJSON(req, res, 200, {
          isRefreshing: false,
          activeBackend: this.configStore.current.backend,
          checkedAt: new Date().toISOString(),
        });
        return;
      }
      if (pathname === "/api/v1/github/builds" && method === "GET") {
        this.sendJSON(req, res, 200, this.builds.snapshot());
        return;
      }
      if (pathname === "/api/v1/maintenance") {
        if (method === "GET") {
          this.sendJSON(req, res, 200, this.maintenance.snapshot());
          return;
        }
        if (method === "POST") {
          const body = await this.readJSON(req);
          if (!body) return this.sendError(req, res, 400, "Send a JSON object.");
          const reply = this.maintenance.submit(body);
          this.sendJSON(req, res, reply.status, reply.body);
          return;
        }
        this.sendError(req, res, 405, "Method not allowed.");
        return;
      }

      this.sendError(req, res, 404, "Not found.");
    } catch (error) {
      this.sendError(req, res, 500, error instanceof Error ? error.message : "Internal host error.");
    }
  }

  private async handleSessionRoutes(
    req: http.IncomingMessage,
    res: http.ServerResponse,
    method: string,
    pathname: string,
    query: URLSearchParams,
  ): Promise<void> {
    const rest = pathname.slice("/api/v1/sessions/".length).split("/").map(decodeURIComponent);
    const sessionID = rest[0];
    const session = this.sessions.getSession(sessionID);
    if (!session) return this.sendError(req, res, 404, "Session not found.");

    const sub = rest[1];
    const recentExchanges = query.has("recentExchanges") ? Number(query.get("recentExchanges")) : undefined;

    if (!sub) {
      if (method !== "GET") return this.sendError(req, res, 405, "Method not allowed.");
      const before = query.get("before") ?? undefined;
      const rev = query.get("revision");
      if (!before && rev && rev === session.historyRevision) {
        this.sendJSON(req, res, 200, { unchanged: true });
        return;
      }
      this.sendJSON(req, res, 200, { session: session.detail({ before, recentExchanges }) });
      return;
    }

    if (sub === "messages") {
      if (method === "POST" && rest.length === 2) {
        const body = await this.readJSON(req);
        if (!body || typeof body.text !== "string") return this.sendError(req, res, 400, "Provide message text.");
        const result = session.sendMessage({
          text: body.text,
          mode: typeof body.mode === "string" ? (body.mode as "auto" | "queue" | "interrupt" | "inject") : "auto",
          images: Array.isArray(body.images) ? (body.images as Array<{ data: string }>) : undefined,
          fileIDs: Array.isArray(body.fileIDs) ? (body.fileIDs as string[]) : undefined,
          inputRequestID: typeof body.inputRequestID === "string" ? body.inputRequestID : undefined,
          replyTo: body.replyTo && typeof body.replyTo === "object" ? (body.replyTo as { messageID: string; quote?: string; sourceSessionID?: string }) : undefined,
          location: body.location && typeof body.location === "object" ? (body.location as { latitude: number; longitude: number; timeZone?: string; label?: string }) : undefined,
          clientMessageID: typeof body.clientMessageID === "string" ? body.clientMessageID : undefined,
        });
        if (result.error) return this.sendError(req, res, result.status ?? 400, result.error);
        if (query.get("ack") === "compact") {
          this.sendJSON(req, res, 202, {
            ok: true,
            accepted: true,
            deduplicated: Boolean(result.deduplicated),
            sessionID: session.id,
            queued: result.queued,
            isStreaming: session.isStreaming,
            queuedCount: session.queued.length,
            messageID: result.messageID,
            historyRevision: session.historyRevision,
          });
          return;
        }
        this.sendJSON(req, res, 202, { session: session.detail({ recentExchanges }) });
        return;
      }
      if (method === "GET" && rest.length >= 3) {
        const msg = session.messages.find((m) => m.id === rest[2]);
        if (!msg) return this.sendError(req, res, 404, "Message not found.");
        if (rest[3] === "reasoning") {
          this.sendJSON(req, res, 200, { reasoning: msg.thinking ? [{ title: "Reasoning", text: msg.thinking, number: 1 }] : [] });
          return;
        }
        this.sendJSON(req, res, 200, { message: { ...msg, isLocalPrivate: session.isLocalPrivate } });
        return;
      }
    }

    if (sub === "metadata" && method === "POST") {
      const body = await this.readJSON(req);
      if (!body) return this.sendError(req, res, 400, "Send a JSON object.");
      if (typeof body.customTitle === "string") session.customTitle = cleanTitle(body.customTitle);
      if (typeof body.isLocked === "boolean" && !session.isCantripHome) session.isLocked = body.isLocked;
      if (typeof body.workdir === "string" && body.workdir.trim()) {
        if (session.agentPolicy && !session.agentPolicy.canAccessCodingProjects) {
          return this.sendError(req, res, 403, "Workdir cannot be changed on a non-coding Specialist Agent.");
        }
        session.workdir = body.workdir.trim();
        session.terminal.setWorkdir(session.workdir);
      }
      session.saveMetadata();
      this.sendJSON(req, res, 200, { session: session.detail({ recentExchanges }) });
      return;
    }

    if (sub === "move" && method === "POST") {
      const body = await this.readJSON(req);
      if (!body || typeof body.targetID !== "string" || (body.placement !== "before" && body.placement !== "after")) {
        return this.sendError(req, res, 400, "Provide targetID and placement (before|after).");
      }
      const err = this.sessions.moveTab(session.id, body.targetID, body.placement);
      if (err.error) return this.sendError(req, res, err.status ?? 400, err.error);
      this.sendJSON(req, res, 200, { sessions: this.sessions.allTabs.map((t) => t.summary()), sections: this.sessions.allSections });
      return;
    }

    if (sub === "section" && method === "POST") {
      const body = await this.readJSON(req);
      if (!body || !("sectionID" in body)) return this.sendError(req, res, 400, "Provide sectionID (string or null).");
      const err = this.sessions.setTabSection(session.id, typeof body.sectionID === "string" ? body.sectionID : null);
      if (err.error) return this.sendError(req, res, err.status ?? 400, err.error);
      this.sendJSON(req, res, 200, { session: session.detail({ recentExchanges }) });
      return;
    }

    if (sub === "cancel" && method === "POST") {
      session.cancelRun(false);
      this.sendJSON(req, res, 200, { session: session.detail({ recentExchanges }) });
      return;
    }
    if (sub === "stop" && method === "POST") {
      session.stopRun();
      this.sendJSON(req, res, 200, { session: session.detail({ recentExchanges }) });
      return;
    }
    if (sub === "pauseQueue" && method === "POST") {
      session.pauseQueue();
      this.sendJSON(req, res, 200, { session: session.detail({ recentExchanges }) });
      return;
    }
    if (sub === "resumeQueue" && method === "POST") {
      session.resumeQueue();
      this.sendJSON(req, res, 200, { session: session.detail({ recentExchanges }) });
      return;
    }
    if (sub === "steer" && method === "POST") {
      const body = await this.readJSON(req);
      const message = typeof body?.message === "string" ? body.message.trim() : "";
      if (!message) {
        this.sendError(req, res, 400, "Send {\"message\": \"...\"}.");
        return;
      }
      const result = session.steerActiveTurn(message);
      if (!result.ok) {
        this.sendError(req, res, result.status, result.error);
        return;
      }
      this.sendJSON(req, res, 200, { ...result, session: session.detail({ recentExchanges }) });
      return;
    }
    if (sub === "pause" && method === "POST") {
      const body = await this.readJSON(req);
      const reason = typeof body?.reason === "string" ? body.reason.trim() : undefined;
      const result = session.cleanPauseTab(reason);
      this.sendJSON(req, res, 200, { ...result, session: session.detail({ recentExchanges }) });
      return;
    }
    if (sub === "resumeTab" && method === "POST") {
      const result = session.resumePausedTab();
      this.sendJSON(req, res, 200, { ...result, session: session.detail({ recentExchanges }) });
      return;
    }
    if (sub === "resume" && method === "POST") {
      const body = await this.readJSON(req);
      const err = session.resumeInterrupted(typeof body?.messageID === "string" ? body.messageID : undefined);
      if (err.error) return this.sendError(req, res, err.status ?? 400, err.error);
      this.sendJSON(req, res, 200, { session: session.detail({ recentExchanges }) });
      return;
    }
    if (sub === "new-conversation" && method === "POST") {
      session.newConversation();
      this.sendJSON(req, res, 200, { session: session.detail({ recentExchanges }) });
      return;
    }
    if (sub === "start-fresh" && method === "POST") {
      session.startFresh();
      this.sendJSON(req, res, 200, { session: session.detail({ recentExchanges }) });
      return;
    }
    if (sub === "close" && method === "POST") {
      const err = this.sessions.closeTab(session.id);
      if (err.error) return this.sendError(req, res, err.status ?? 400, err.error);
      this.sendJSON(req, res, 200, { closed: true, sessions: this.sessions.allTabs.map((t) => t.summary()) });
      return;
    }
    if (sub === "delete-message" && method === "POST") {
      const body = await this.readJSON(req);
      if (!body || typeof body.messageID !== "string") return this.sendError(req, res, 400, "Provide messageID.");
      const err = session.deleteMessage(body.messageID);
      if (err.error) return this.sendError(req, res, err.status ?? 400, err.error);
      this.sendJSON(req, res, 200, { session: session.detail({ recentExchanges }) });
      return;
    }

    if (sub === "queue" && rest[2]) {
      if (method === "POST" && rest[2] === "merge" && rest.length === 3) {
        const body = await this.readJSON(req);
        if (!body || !Array.isArray(body.ids)) return this.sendError(req, res, 400, "Provide an ids array.");
        const resMerge = session.mergeQueued(
          body.ids.map(String),
          typeof body.text === "string" ? body.text : undefined,
        );
        if (resMerge.error) return this.sendError(req, res, resMerge.status ?? 400, resMerge.error);
        this.sendJSON(req, res, 200, { session: session.detail({ recentExchanges }) });
        return;
      }
      if (method === "POST" && rest[2] === "reorder" && rest.length === 3) {
        const body = await this.readJSON(req);
        if (!body) return this.sendError(req, res, 400, "Send a JSON object.");
        let ids: string[] | null = null;
        if (Array.isArray(body.ids)) {
          ids = body.ids.map(String);
        } else if (typeof body.id === "string" && (typeof body.toIndex === "number" || typeof body.position === "number")) {
          const toIndex = typeof body.toIndex === "number" ? body.toIndex : Number(body.position) - 1;
          const current = session.queued.map((q) => q.id);
          const fromIndex = current.indexOf(body.id);
          if (fromIndex < 0) return this.sendError(req, res, 409, "Queued message not found.");
          if (toIndex < 0 || toIndex >= current.length) return this.sendError(req, res, 400, "Target index out of range.");
          current.splice(fromIndex, 1);
          current.splice(toIndex, 0, body.id);
          ids = current;
        }
        if (!ids) return this.sendError(req, res, 400, "Provide ids or id + toIndex.");
        const resReorder = session.reorderQueued(ids);
        if (resReorder.error) return this.sendError(req, res, resReorder.status ?? 400, resReorder.error);
        this.sendJSON(req, res, 200, { session: session.detail({ recentExchanges }) });
        return;
      }
      if ((method === "PATCH" && rest.length === 3) || (method === "POST" && rest[3] === "edit")) {
        const body = await this.readJSON(req);
        if (!body || typeof body.text !== "string") return this.sendError(req, res, 400, "Provide text.");
        const resEdit = session.editQueued(rest[2], body.text);
        if (resEdit.error) return this.sendError(req, res, resEdit.status ?? 400, resEdit.error);
        this.sendJSON(req, res, 200, { session: session.detail({ recentExchanges }) });
        return;
      }
      if (method === "DELETE") {
        if (!session.removeQueued(rest[2])) return this.sendError(req, res, 404, "Queued message not found.");
        this.sendJSON(req, res, 200, { session: session.detail({ recentExchanges }) });
        return;
      }
      if (method === "POST" && (rest[3] === "send-now" || rest[3] === "send")) {
        const err = session.sendQueuedNow(rest[2]);
        if (err.error) return this.sendError(req, res, err.status ?? 400, err.error);
        this.sendJSON(req, res, 200, { session: session.detail({ recentExchanges }) });
        return;
      }
      if (method === "POST" && rest[3] === "fork") {
        const forked = await this.sessions.forkQueuedToChild(session.id, rest[2]);
        if (forked.error) return this.sendError(req, res, forked.status ?? 400, forked.error);
        this.sendJSON(req, res, 201, { childID: forked.childID, session: forked.session });
        return;
      }
    }

    if (sub === "children" && rest[2]) {
      if (method === "GET" && rest[3] === "conversation") {
        const conv = this.sessions.childConversation(session.id, rest[2]);
        if (!conv) return this.sendError(req, res, 404, "Child conversation not found.");
        this.sendJSON(req, res, 200, { conversation: conv });
        return;
      }
      if (method === "POST" && rest[3]) {
        const body = await this.readJSON(req);
        const acted = await this.sessions.handleChildAction(session.id, rest[2], rest[3], {
          local: this.isLocalClient(req),
          sha256: typeof body?.sha256 === "string" ? body.sha256 : undefined,
        });
        if (acted.error) return this.sendError(req, res, acted.status ?? 400, acted.error);
        this.sendJSON(req, res, 200, { session: acted.session });
        return;
      }
    }

    if (sub === "input") {
      if (method === "GET" && rest.length === 2) {
        this.sendJSON(req, res, 200, { requests: session.pendingInputSnapshots() });
        return;
      }
      if (method === "POST" && rest[2]) {
        const body = await this.readJSON(req);
        if (!body || typeof body.decision !== "string") return this.sendError(req, res, 400, "Provide decision.");
        const ans = session.answerInput(rest[2], { decision: body.decision, text: typeof body.text === "string" ? body.text : undefined });
        if ("error" in ans) return this.sendError(req, res, ans.status, ans.error);
        this.sendJSON(req, res, 200, ans);
        return;
      }
    }

    if (sub === "private-settings") {
      if (!session.isLocalPrivate) return this.sendError(req, res, 400, "Not a Private Local session.");
      if (method === "GET") {
        this.sendJSON(req, res, 200, session.privateSettingsSnapshot());
        return;
      }
      if (method === "POST") {
        const body = await this.readJSON(req);
        if (!body) return this.sendError(req, res, 400, "Send a JSON object.");
        const reply = session.updatePrivateSettings(body);
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }
    }

    if (sub === "private-models" && method === "GET") {
      if (!session.isLocalPrivate) return this.sendError(req, res, 400, "Not a Private Local session.");
      const baseURL = query.get("baseURL") || session.privateLocal.baseURL;
      const api = query.get("api") === "openai" ? "openai" : query.get("api") === "ollama" ? "ollama" : session.privateLocal.api;
      const scopedKey = scopedLocalAPIKey(baseURL, this.configStore.current.localBaseURL, this.configStore.apiKey);
      const reply = await listPrivateLocalModels(baseURL, api, scopedKey, this.options.fetchImpl);
      this.sendJSON(req, res, reply.status, reply.body);
      return;
    }

    if (sub === "private-tools" && method === "GET") {
      if (!session.isLocalPrivate) return this.sendError(req, res, 400, "Not a Private Local session.");
      this.sendJSON(req, res, 200, { servers: [] });
      return;
    }

    if (sub === "model-settings") {
      if (method === "GET") {
        this.sendJSON(req, res, 200, session.modelSettingsSnapshot(query.get("backend")));
        return;
      }
      if (method === "POST") {
        const body = await this.readJSON(req);
        if (!body) return this.sendError(req, res, 400, "Send a JSON object.");
        const reply = session.updateModelSettings(body);
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }
    }

    if (sub === "commands" && method === "GET") {
      this.sendJSON(req, res, 200, {
        backend: session.effectiveBackend,
        workdir: session.workdir,
        revision: "win-cmd-v1",
        commands: [
          { name: "clear", description: "Start a fresh conversation divider", kind: "cantrip", source: "Cantrip", requiresInput: false, insert: "/clear", availability: "cantrip", action: "startFresh" },
          { name: "model", description: "Change this tab's backend or model", kind: "cantrip", source: "Cantrip", requiresInput: false, insert: "/model", availability: "cantrip", action: "modelSettings" },
        ],
      });
      return;
    }

    if (sub === "terminal") {
      if (session.agentPolicy && !session.agentPolicy.canAccessCodingProjects) {
        return this.sendError(req, res, 403, "Terminal is disabled for non-coding Specialist Agents.");
      }
      const from = query.has("from") ? Number(query.get("from")) : undefined;
      const epoch = query.get("epoch") ?? undefined;
      if (method === "GET" && rest.length === 2) {
        this.sendJSON(req, res, 200, session.terminal.snapshot({ from, epoch }));
        return;
      }
      if (method === "POST") {
        if (rest[2] === "interrupt") {
          session.terminal.interrupt();
        } else if (rest[2] === "clear") {
          session.terminal.clear();
        } else if (rest[2] === "restart") {
          session.terminal.restart();
        } else {
          const body = await this.readJSON(req);
          if (!body || typeof body.command !== "string") return this.sendError(req, res, 400, "Provide command.");
          if (session.terminal.isRunning) session.terminal.sendInput(body.command);
          else void session.terminal.run(body.command);
        }
        this.sendJSON(req, res, 200, session.terminal.snapshot({ from, epoch }));
        return;
      }
    }

    if (sub === "files" && rest[2]) {
      if (method === "GET") {
        const up = session.getUploadStatus(rest[2]);
        if (!up) return this.sendError(req, res, 404, "Upload not found.");
        this.sendJSON(req, res, 200, {
          upload: { totalBytes: up.totalBytes, name: up.name, sha256: up.sha256, receivedBytes: up.receivedBytes, claimed: up.claimed },
        });
        return;
      }
      if (method === "PUT") {
        const raw = await this.readBody(req, MAX_CHUNK_BODY_BYTES);
        const reply = session.handleFileChunk(rest[2], query, raw);
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }
    }

    if (sub === "attachments" && method === "GET" && rest.length >= 3) {
      const parts = rest.slice(2);
      if (parts[parts.length - 1] === "thumbnail") parts.pop();
      const buf = session.readAttachment(parts.join("/"));
      if (!buf) return this.sendError(req, res, 404, "Attachment not found.");
      this.sendJSON(req, res, 200, { data: buf.toString("base64"), mimeType: "image/jpeg" });
      return;
    }

    this.sendError(req, res, 404, "Session route not found.");
  }

  private async handleSectionRoutes(
    req: http.IncomingMessage,
    res: http.ServerResponse,
    method: string,
    pathname: string,
  ): Promise<void> {
    const tail = pathname === "/api/v1/sections" ? "" : decodeURIComponent(pathname.slice("/api/v1/sections/".length));
    if (!tail) {
      if (method === "GET") {
        this.sendJSON(req, res, 200, { sections: this.sessions.allSections });
        return;
      }
      if (method === "POST") {
        const body = await this.readJSON(req);
        if (!body || typeof body.name !== "string") return this.sendError(req, res, 400, "Provide section name.");
        const resSec = this.sessions.createSection(body.name);
        if (resSec.error) return this.sendError(req, res, resSec.status ?? 400, resSec.error);
        this.sendJSON(req, res, 201, { sections: this.sessions.allSections, section: resSec.section });
        return;
      }
      this.sendError(req, res, 405, "Method not allowed.");
      return;
    }

    if (method === "PATCH") {
      const body = await this.readJSON(req);
      if (!body) return this.sendError(req, res, 400, "Send a JSON object.");
      const err = this.sessions.updateSection(tail, {
        name: typeof body.name === "string" ? body.name : undefined,
        position: typeof body.position === "number" ? body.position : undefined,
      });
      if (err.error) return this.sendError(req, res, err.status ?? 400, err.error);
      this.sendJSON(req, res, 200, { sections: this.sessions.allSections });
      return;
    }
    if (method === "DELETE") {
      const err = this.sessions.deleteSection(tail);
      if (err.error) return this.sendError(req, res, err.status ?? 400, err.error);
      this.sendJSON(req, res, 200, { sections: this.sessions.allSections, sessions: this.sessions.allTabs.map((t) => t.summary()) });
      return;
    }
    this.sendError(req, res, 405, "Method not allowed.");
  }

  private async handleHomeRoutes(
    req: http.IncomingMessage,
    res: http.ServerResponse,
    method: string,
    pathname: string,
    query: URLSearchParams,
  ): Promise<void> {
    if (pathname === "/api/v1/home" && method === "GET") {
      const rev = query.get("revision");
      if (rev && rev === this.sessions.homeSession.historyRevision) {
        this.sendJSON(req, res, 200, { unchanged: true });
        return;
      }
      this.sendJSON(req, res, 200, { session: this.sessions.homeSession.detail({ recentExchanges: 3 }) });
      return;
    }

    const parts = pathname.slice("/api/v1/home/".length).split("/").filter(Boolean).map(decodeURIComponent);
    const root = parts[0];

    // Goals & Telemetry
    if (root === "goals") {
      if (parts.length === 1 && method === "GET") {
        this.sendJSON(req, res, 200, this.autonomy.goalsSnapshot(query.get("revision")));
        return;
      }
      if (parts.length === 1 && method === "POST") {
        const body = await this.readJSON(req);
        if (!body) return this.sendError(req, res, 400, "Send a JSON object.");
        const reply = this.autonomy.createGoal(body as never);
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }
      if (parts.length === 3 && method === "POST") {
        const body = await this.readJSON(req);
        if (parts[2] === "telemetry") {
          const reply = this.autonomy.recordTelemetry(parts[1], (body ?? {}) as never);
          this.sendJSON(req, res, reply.status, reply.body);
          return;
        }
        const reply = this.autonomy.goalAction(parts[1], parts[2], typeof body?.reason === "string" ? body.reason : undefined);
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }
      return this.sendError(req, res, 405, "Method not allowed.");
    }

    // Non-Blocking Decision Queue
    if (root === "decisions") {
      if (parts.length === 1 && method === "GET") {
        this.sendJSON(req, res, 200, this.autonomy.decisionsSnapshot(query.get("revision")));
        return;
      }
      if (parts.length === 1 && method === "POST") {
        const body = await this.readJSON(req);
        if (!body) return this.sendError(req, res, 400, "Send a JSON object.");
        const reply = this.autonomy.enqueueDecision(body as never);
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }
      if (parts.length === 3 && parts[2] === "resolve" && method === "POST") {
        const body = await this.readJSON(req);
        if (!body || typeof body.optionID !== "string") return this.sendError(req, res, 400, "Provide optionID.");
        const reply = this.autonomy.resolveDecision(parts[1], body.optionID, typeof body.source === "string" ? body.source : "User");
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }
      return this.sendError(req, res, 405, "Method not allowed.");
    }

    // Resource Leases
    if (root === "leases") {
      if (parts.length === 1 && method === "GET") {
        this.sendJSON(req, res, 200, this.autonomy.leasesSnapshot(query.get("revision")));
        return;
      }
      if (parts.length === 2 && parts[1] === "acquire" && method === "POST") {
        const body = await this.readJSON(req);
        if (!body || typeof body.resource !== "string") return this.sendError(req, res, 400, "Provide resource.");
        const reply = this.autonomy.acquireLease(body as never);
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }
      if (parts.length === 3 && parts[2] === "release" && method === "POST") {
        const reply = this.autonomy.releaseLease(parts[1]);
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }
      return this.sendError(req, res, 405, "Method not allowed.");
    }

    // Home Tasks
    if (root === "tasks") {
      if (parts.length === 1 && method === "GET") {
        this.sendJSON(req, res, 200, this.home.tasksSnapshot(query.get("revision")));
        return;
      }
      if (parts.length === 1 && method === "POST") {
        const body = await this.readJSON(req);
        if (!body) return this.sendError(req, res, 400, "Send a JSON object.");
        const reply = this.home.createTask(body as never);
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }
      if (parts.length === 2 && (method === "PATCH" || method === "POST")) {
        const body = await this.readJSON(req);
        if (!body) return this.sendError(req, res, 400, "Send a JSON object.");
        const reply = this.home.updateTask(parts[1], body as never);
        if (reply.status === 200 && reply.body.task) {
          this.sendJSON(req, res, 200, reply.body.task);
        } else {
          this.sendJSON(req, res, reply.status, reply.body);
        }
        return;
      }
      if (parts.length === 2 && method === "DELETE") {
        const reply = this.home.deleteTask(parts[1]);
        this.sendJSON(req, res, reply.status, reply.status === 200 ? { deleted: true, ...reply.body } : reply.body);
        return;
      }
      if (parts.length === 3 && parts[2] === "move" && method === "POST") {
        const body = await this.readJSON(req);
        if (!body || typeof body.targetID !== "string" || (body.placement !== "before" && body.placement !== "after")) {
          return this.sendError(req, res, 400, "Provide targetID and placement (before|after).");
        }
        const reply = this.home.moveTask(parts[1], body.targetID, body.placement);
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }
      if (parts.length === 3 && parts[2] === "run" && method === "POST") {
        const reply = this.home.runTaskNow(parts[1]);
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }
      return this.sendError(req, res, 405, "Method not allowed.");
    }

    // Artifacts
    if (root === "artifacts") {
      if (parts.length === 1 && method === "GET") {
        this.sendJSON(req, res, 200, this.home.artifactsSnapshot(query.get("revision")));
        return;
      }
      if (parts.length === 1 && method === "POST") {
        const body = await this.readJSON(req);
        if (!body) return this.sendError(req, res, 400, "Send a JSON object.");
        const reply = this.home.registerArtifact(body as never);
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }
      if (parts.length === 2 && method === "GET") {
        const reply = this.home.readArtifactPreview(parts[1]);
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }
      if (parts.length === 2 && method === "DELETE") {
        const reply = this.home.deleteArtifact(parts[1]);
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }
      if (parts.length === 3 && parts[2] === "thumbnail" && method === "GET") {
        const reply = this.home.readArtifactThumbnail(parts[1]);
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }
      if (parts.length === 3 && parts[2] === "file" && method === "GET") {
        if (!this.home.streamArtifactFile(parts[1], res)) {
          this.sendError(req, res, 404, "Artifact file not found.");
        }
        return;
      }
      return this.sendError(req, res, 405, "Method not allowed.");
    }

    // Background Runs
    if (root === "background") {
      if (parts.length === 1 && method === "GET") {
        this.sendJSON(req, res, 200, this.home.backgroundSnapshot());
        return;
      }
      if (parts.length === 3 && parts[2] === "stop" && method === "POST") {
        const reply = this.home.stopBackgroundRun(parts[1]);
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }
      return this.sendError(req, res, 405, "Method not allowed.");
    }

    // Upcoming
    if (root === "upcoming") {
      if (parts.length === 1 && method === "GET") {
        this.sendJSON(req, res, 200, this.home.upcomingSnapshot(query.get("revision")));
        return;
      }
      if (parts.length === 1 && method === "POST") {
        const body = await this.readJSON(req);
        if (!body) return this.sendError(req, res, 400, "Send a JSON object.");
        const reply = this.home.addUpcoming(body as never);
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }
      if (parts.length === 2 && (parts[1] === "cancel" || parts[1] === "resume") && method === "POST") {
        const body = await this.readJSON(req);
        const itemID = typeof body?.id === "string" ? body.id : "";
        if (!itemID) return this.sendError(req, res, 400, "Provide upcoming item id.");
        const reply = parts[1] === "cancel" ? this.home.cancelUpcoming(itemID) : this.home.resumeUpcoming(itemID);
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }
      if (parts.length === 3 && (parts[2] === "cancel" || parts[2] === "resume") && method === "POST") {
        const reply = parts[2] === "cancel" ? this.home.cancelUpcoming(parts[1]) : this.home.resumeUpcoming(parts[1]);
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }
      return this.sendError(req, res, 405, "Method not allowed.");
    }

    // Views
    if (root === "views" && parts.length === 1 && method === "GET") {
      this.sendJSON(req, res, 200, this.home.viewsSnapshot(query.get("revision")));
      return;
    }

    // Interactive Spaces
    if (root === "spaces") {
      const headerBundleRev = req.headers["x-cantrip-bundle-revision"];
      const knownBundleRevision =
        (typeof headerBundleRev === "string" ? headerBundleRev : query.get("bundleRevision"))?.trim() || null;
      const omitBundle =
        query.get("includeBundle") === "0"
        || query.get("includeBundle")?.toLowerCase() === "false"
        || query.get("dataOnly") === "1"
        || query.get("dataOnly")?.toLowerCase() === "true";
      if (parts.length === 1) {
        if (method === "GET") {
          this.sendJSON(req, res, 200, this.spaces.listSpaces(query.get("revision")));
          return;
        }
        if (method === "POST") {
          const body = await this.readJSON(req);
          if (!body) return this.sendError(req, res, 400, "Send a JSON object.");
          const reply = this.spaces.createSpace(body);
          this.sendJSON(req, res, reply.status, reply.body);
          return;
        }
      }
      if (parts.length === 2) {
        if (method === "GET") {
          const reply = this.spaces.getSpace(parts[1], { knownBundleRevision, omitBundle });
          this.sendJSON(req, res, reply.status, reply.body);
          return;
        }
        if (method === "DELETE") {
          const reply = this.spaces.deleteSpace(parts[1]);
          this.sendJSON(req, res, reply.status, reply.body);
          return;
        }
      }
      if (parts.length === 3 && method === "POST") {
        const body = (await this.readJSON(req)) ?? {};
        if (parts[2] === "state") {
          const reply = this.spaces.updateSpaceState(parts[1], body);
          this.sendJSON(req, res, reply.status, reply.body);
          return;
        }
        if (parts[2] === "refresh") {
          const reply = this.spaces.refreshSpace(parts[1], { knownBundleRevision, omitBundle });
          this.sendJSON(req, res, reply.status, reply.body);
          return;
        }
        if (parts[2] === "pin") {
          const reply = this.spaces.pinSpace(parts[1], body.pinned !== false);
          this.sendJSON(req, res, reply.status, reply.body);
          return;
        }
      }
      if (parts.length === 4 && parts[2] === "actions" && method === "POST") {
        const body = (await this.readJSON(req)) ?? {};
        const reply = this.spaces.runSpaceAction(parts[1], parts[3], body);
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }
      return this.sendError(req, res, 405, "Method not allowed.");
    }

    // Proactive Suggestions (For You / Scout)
    if (root === "suggestions") {
      if (parts.length === 1 && method === "GET") {
        this.sendJSON(req, res, 200, this.spaces.listSuggestions(query.get("revision")));
        return;
      }
      if (parts.length === 2 && method === "POST") {
        const body = (await this.readJSON(req)) ?? {};
        if (parts[1] === "unmute") {
          const reply = this.spaces.unmuteTopic(String(body.topicKey ?? ""));
          this.sendJSON(req, res, reply.status, reply.body);
          return;
        }
        if (parts[1] === "config") {
          const reply = this.spaces.updateSuggestionConfig(body);
          this.sendJSON(req, res, reply.status, reply.body);
          return;
        }
        if (parts[1] === "scout") {
          const reply = this.spaces.triggerScout();
          this.sendJSON(req, res, reply.status, reply.body);
          return;
        }
      }
      if (parts.length === 3 && method === "POST") {
        const body = (await this.readJSON(req)) ?? {};
        if (parts[2] === "accept") {
          const reply = this.spaces.acceptSuggestion(parts[1]);
          this.sendJSON(req, res, reply.status, reply.body);
          return;
        }
        if (parts[2] === "dismiss") {
          const reply = this.spaces.dismissSuggestion(parts[1], body.muteTopic === true, typeof body.cooldownDays === "number" ? body.cooldownDays : 7);
          this.sendJSON(req, res, reply.status, reply.body);
          return;
        }
        if (parts[2] === "snooze") {
          const reply = this.spaces.snoozeSuggestion(parts[1], typeof body.hours === "number" ? body.hours : 4);
          this.sendJSON(req, res, reply.status, reply.body);
          return;
        }
      }
      return this.sendError(req, res, 405, "Method not allowed.");
    }

    this.sendError(req, res, 404, "Not found.");
  }

  private async handleAgentRoutes(
    req: http.IncomingMessage,
    res: http.ServerResponse,
    method: string,
    pathname: string,
  ): Promise<void> {
    const parts = pathname.slice("/api/v1/agents".length).split("/").filter(Boolean).map(decodeURIComponent);
    if (parts.length === 0) {
      if (method === "GET") {
        this.sendJSON(req, res, 200, this.agents.listAgents());
        return;
      }
      if (method === "POST") {
        const body = await this.readJSON(req);
        if (!body) return this.sendError(req, res, 400, "Send a JSON object.");
        const reply = this.agents.createAgent(body);
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }
      return this.sendError(req, res, 405, "Method not allowed.");
    }
    if (parts.length === 1 && parts[0] === "draft" && method === "POST") {
      const body = await this.readJSON(req);
      if (!body) return this.sendError(req, res, 400, "Send a JSON object.");
      const reply = this.agents.draftAgent(body);
      this.sendJSON(req, res, reply.status, reply.body);
      return;
    }
    if (parts.length === 1) {
      if (method === "GET") {
        const reply = this.agents.getAgentDetail(parts[0]);
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }
      if (method === "PATCH") {
        const body = await this.readJSON(req);
        if (!body) return this.sendError(req, res, 400, "Send a JSON object.");
        const reply = this.agents.updateAgent(parts[0], body);
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }
      if (method === "DELETE") {
        const reply = this.agents.deleteAgent(parts[0]);
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }
    }
    if (parts.length === 4 && parts[1] === "rules" && parts[3] === "promote" && method === "POST") {
      const body = (await this.readJSON(req)) ?? {};
      const reply = this.agents.promoteCustomRule(parts[0], parts[2], body.autoAttachToNewAgents === true);
      this.sendJSON(req, res, reply.status, reply.body);
      return;
    }
    this.sendError(req, res, 404, "Not found.");
  }

  private async handleRuleRoutes(
    req: http.IncomingMessage,
    res: http.ServerResponse,
    method: string,
    pathname: string,
  ): Promise<void> {
    const parts = pathname.slice("/api/v1/rules".length).split("/").filter(Boolean).map(decodeURIComponent);
    if (parts.length === 0) {
      if (method === "GET") {
        this.sendJSON(req, res, 200, this.agents.listRules());
        return;
      }
      if (method === "POST") {
        const body = await this.readJSON(req);
        if (!body) return this.sendError(req, res, 400, "Send a JSON object.");
        const reply = this.agents.createRule(body);
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }
      return this.sendError(req, res, 405, "Method not allowed.");
    }
    if (parts.length === 1 && parts[0] === "polish" && method === "POST") {
      const body = await this.readJSON(req);
      if (!body) return this.sendError(req, res, 400, "Send a JSON object.");
      const reply = this.agents.polishRule(body);
      this.sendJSON(req, res, reply.status, reply.body);
      return;
    }
    if (parts.length === 1) {
      if (method === "PATCH") {
        const body = await this.readJSON(req);
        if (!body) return this.sendError(req, res, 400, "Send a JSON object.");
        const reply = this.agents.updateRule(parts[0], body);
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }
      if (method === "DELETE") {
        const reply = this.agents.deleteRule(parts[0]);
        this.sendJSON(req, res, reply.status, reply.body);
        return;
      }
    }
    this.sendError(req, res, 404, "Not found.");
  }

  /** Runs a cluster request; a refusal becomes the same 4xx body the rest of this route sends. */
  private async clusterReply(req: http.IncomingMessage, res: http.ServerResponse, local: boolean, run: () => Promise<Record<string, unknown> | void>, device = ""): Promise<boolean> {
    try {
      const body = await run();
      if (!body) return false;
      this.sendJSON(req, res, 200, body);
    } catch (e) {
      const r = e as { status?: number; message?: string; fields?: Record<string, string> };
      if (typeof r.status !== "number") throw e;
      this.sendJSON(req, res, r.status, {
        error: r.message,
        ...(r.fields && Object.keys(r.fields).length ? { fields: r.fields } : {}),
        ...(r.status === 409 ? { settings: device ? this.cluster?.settings.deviceManifest(device) : this.configStore.buildManifest(local, this.listenerStatus()) } : {}),
      });
    }
    return true;
  }

  private async handleSettingsRoute(req: http.IncomingMessage, res: http.ServerResponse, method: string, device = ""): Promise<void> {
    const local = this.isLocalClient(req);
    // Another member's own settings. Without a cluster there is no other device, and this PC answers as before.
    if (device && this.cluster && !this.cluster.settings.isThisDevice(device)) {
      const settings = this.cluster.settings;
      if (method !== "GET" && method !== "POST") return this.sendError(req, res, 405, "Method not allowed.");
      const body = method === "POST" ? await this.readJSON(req) : null;
      if (method === "POST" && !body) return this.sendError(req, res, 400, "Send a JSON object.");
      await this.clusterReply(req, res, local, async () => (body ? settings.handleDevice(device, body) : settings.deviceManifest(device)), device);
      return;
    }
    if (method === "GET") {
      this.sendJSON(req, res, 200, this.configStore.buildManifest(local, this.listenerStatus()));
      return;
    }
    if (method !== "POST") return this.sendError(req, res, 405, "Method not allowed.");

    const body = await this.readJSON(req);
    if (!body) return this.sendError(req, res, 400, "Send a JSON object.");

    if (typeof body.keep === "string") {
      if (!this.configStore.keepPending(body.keep)) {
        return this.sendJSON(req, res, 409, {
          error: "That pending change already expired or was already kept.",
          settings: this.configStore.buildManifest(local, this.listenerStatus()),
        });
      }
      this.sendJSON(req, res, 200, this.configStore.buildManifest(local, this.listenerStatus()));
      return;
    }

    if (typeof body.revert === "string") {
      if (!this.configStore.revertPending(body.revert, () => { void this.syncLANListener(); })) {
        return this.sendJSON(req, res, 409, {
          error: "No matching pending change to undo.",
          settings: this.configStore.buildManifest(local, this.listenerStatus()),
        });
      }
      await this.syncLANListener();
      this.sendJSON(req, res, 200, this.configStore.buildManifest(local, this.listenerStatus()));
      return;
    }

    if (typeof body.action === "string") {
      if (body.action.startsWith("cluster.") && (this.cluster || /^cluster\.(find$|look$|adopt\.|adoptable\.|enroll$|challenge$)/.test(body.action))) {
        const cluster = await this.loadCluster();
        await this.clusterReply(req, res, local, async () => {
          const result = await cluster.settings.perform(body, local);
          return this.configStore.buildManifest(local, this.listenerStatus(), result ?? {});
        });
        return;
      }
      if (body.action === "showPairingLink") {
        if (!local) return this.sendError(req, res, 403, "Pairing links can only be viewed directly on this Windows PC.");
        if (!this.configStore.current.remoteAccessEnabled) {
          return this.sendError(req, res, 409, "Turn on Allow remote connections first.");
        }
        const link = this.pairingLink();
        this.sendJSON(req, res, 200, this.configStore.buildManifest(local, this.listenerStatus(), {
          title: `Pair ${this.configStore.current.hostName}`,
          message: "Scan the QR code in Cantrip Agent on iPhone/iPad or paste the link in Cantrip on another computer.",
          link,
          copy: link,
          qr: true,
        }));
        return;
      }
      if (body.action === "configureTailscale") {
        const result = await configureTailscaleServe(this.actualLoopbackPort);
        if (result.ok && result.url) {
          this.detectedTailscaleURL = result.url;
          this.configStore.update({ tailscaleURL: result.url });
        }
        this.sendJSON(req, res, 200, this.configStore.buildManifest(local, this.listenerStatus(), {
          message: result.message,
        }));
        return;
      }
      if (body.action === "rotatePairingToken") {
        // Its answer has the new token, which would outlast this client's own removal.
        if (!this.isAuthorized(req)) return this.sendError(req, res, 403, `Replace the pairing token on ${this.configStore.current.hostName}.`);
        const oldToken = this.configStore.token;
        const newToken = generatePairingToken();
        if (local) {
          this.configStore.update({}, { pairingToken: newToken });
          this.sendJSON(req, res, 200, this.configStore.buildManifest(local, this.listenerStatus(), {
            message: "Pairing token replaced. Copy the updated pairing link for your other devices.",
          }));
        } else {
          // Guarded remote rotation: apply after responding so the caller receives the new token and calls keep().
          const pending = this.configStore.beginGuardedChange(
            ["pairingToken"],
            "the new pairing token",
            { pairingToken: oldToken },
            () => {},
            () => { this.log("host: reverted unconfirmed pairing token change"); },
          );
          setTimeout(() => {
            if (this.configStore.pendingChange?.id === pending.id) {
              this.configStore.update({}, { pairingToken: newToken });
            }
          }, 300).unref();
          this.sendJSON(req, res, 200, this.configStore.buildManifest(local, this.listenerStatus(), {
            message: "Pairing token replaced.",
            pairingToken: newToken,
          }));
        }
        return;
      }
      return this.sendError(req, res, 400, `Unknown action '${body.action}'.`);
    }

    if (typeof body.revision !== "string" || !body.changes || typeof body.changes !== "object" || Array.isArray(body.changes)) {
      return this.sendError(req, res, 400, "Provide revision and changes.");
    }
    if (body.revision !== this.configStore.revision) {
      return this.sendJSON(req, res, 409, {
        error: "Settings changed elsewhere. Reloaded the latest values.",
        settings: this.configStore.buildManifest(local, this.listenerStatus()),
      });
    }

    const changes = body.changes as Record<string, unknown>;
    const cluster = this.cluster;
    if (cluster) {
      let refused = false;
      let write: (() => void) | null = null;
      refused = await this.clusterReply(req, res, local, async () => {
        const { errors } = this.configStore.validateChanges(changes, local);
        if (Object.keys(errors).length === 0) write = await cluster.settings.prepare(changes, body.approvals, local);
        (write as (() => void) | null)?.();
      });
      if (refused) return;
    }
    const reply = await this.saveSettingsChanges(changes, local);
    if (reply) {
      return this.sendJSON(req, res, reply.status, { ...reply.body, ...(reply.status === 409 ? { settings: this.configStore.buildManifest(local, this.listenerStatus()) } : {}) });
    }
    this.sendJSON(req, res, 200, this.configStore.buildManifest(local, this.listenerStatus()));
  }

  /** Checks and saves changes with their side effects; returns the refusal, or null when saved. */
  private async saveSettingsChanges(changes: Record<string, unknown>, local: boolean): Promise<{ status: number; body: Record<string, unknown> } | null> {
    const { updates, localAPIKey, errors, guardedKeys } = this.configStore.validateChanges(changes, local);
    if (Object.keys(errors).length > 0) return { status: 422, body: { error: "Check the highlighted settings.", fields: errors } };

    const prevBackend = this.configStore.current.backend;
    const prevLANPort = this.configStore.current.lanPort;
    if (guardedKeys.length > 0) {
      if (this.configStore.pendingChange) return { status: 409, body: { error: "Keep or undo the pending change before making another guarded change." } };
      this.configStore.beginGuardedChange(
        guardedKeys,
        `LAN port ${updates.lanPort ?? prevLANPort}`,
        { lanPort: prevLANPort },
        () => this.configStore.update(updates, localAPIKey !== undefined ? { localAPIKey } : undefined),
        () => { void this.syncLANListener(); },
      );
    } else {
      this.configStore.update(updates, localAPIKey !== undefined ? { localAPIKey } : undefined);
    }

    if (updates.backend && updates.backend !== prevBackend) {
      this.sessions.notifyDefaultBackendChanged(updates.backend);
    }
    if ("remoteAccessEnabled" in updates || "lanPort" in updates) {
      await this.syncLANListener();
    }
    return null;
  }

  // MARK: - Local CLI Pipe Dispatch (`cantrip status|pair|hooks|goal|lease|tab|config`)

  private async handleCliCommand(
    command: string,
    args: string[],
    _body?: Record<string, unknown>,
  ): Promise<{ ok: boolean; data?: unknown; error?: string }> {
    const sub = (args[0] ?? "list").toLowerCase();
    if (command === "status") {
      const s = this.listenerStatus();
      return {
        ok: true,
        data: {
          status: "ready",
          host: "windows",
          version: this.options.appVersion ?? "0.4.0",
          hostName: this.configStore.current.hostName,
          loopbackPort: s.loopbackPort,
          remoteAccessEnabled: this.configStore.current.remoteAccessEnabled,
          lanPort: s.lanPort,
          lanAddresses: s.lanAddresses,
          tailscaleURL: s.tailscaleURL,
          backend: this.configStore.current.backend,
          tabs: this.sessions.allTabs.length,
          running: this.sessions.allTabs.filter((t) => t.isStreaming).length,
          pid: process.pid,
        },
      };
    }

    if (command === "pair") {
      if (!this.configStore.current.remoteAccessEnabled) {
        return { ok: false, error: "Remote access is off. Enable 'Allow remote connections' in Settings → Host & Pairing first." };
      }
      const s = this.listenerStatus();
      const directAddress = s.lanPort && s.lanAddresses[0] ? `${s.lanAddresses[0]}:${s.lanPort}` : "";
      return {
        ok: true,
        data: {
          hostName: this.configStore.current.hostName,
          remoteAccessEnabled: true,
          directAddress,
          tailscaleURL: s.tailscaleURL,
          link: this.pairingLink(),
        },
      };
    }

    if (command === "hooks") {
      if (sub === "logs") {
        const snap = this.hookEngine.snapshot();
        return { ok: true, data: { logs: snap.logs } };
      }
      if (sub === "enable" || sub === "disable") {
        return { ok: false, error: "Enable or disable Cantrip Hooks from Settings → Tools & sign-ins." };
      }
      return { ok: true, data: this.hookEngine.snapshot() };
    }

    if (command === "goal") {
      if (sub === "list") return { ok: true, data: this.autonomy.goalsSnapshot() };
      if ((sub === "pause" || sub === "resume" || sub === "cancel") && args[1]) {
        const reply = this.autonomy.goalAction(args[1], sub, args.slice(2).join(" ") || undefined);
        return reply.status < 300 ? { ok: true, data: reply.body } : { ok: false, error: String(reply.body.error ?? "Goal action failed.") };
      }
      return { ok: false, error: "Usage: cantrip goal [list|pause|resume|cancel] [id]" };
    }

    if (command === "lease") {
      if (sub === "list") return { ok: true, data: this.autonomy.leasesSnapshot() };
      if (sub === "release" && args[1]) {
        const reply = this.autonomy.releaseLease(args[1]);
        return reply.status < 300 ? { ok: true, data: reply.body } : { ok: false, error: String(reply.body.error ?? "Lease release failed.") };
      }
      return { ok: false, error: "Usage: cantrip lease [list|release] [id]" };
    }

    if (command === "tab") {
      if (sub === "list") {
        return { ok: true, data: { sessions: this.sessions.allTabs.map((t) => ({ id: t.id, title: t.customTitle || t.title, backend: t.effectiveBackend, isStreaming: t.isStreaming })) } };
      }
      if (sub === "new") {
        const tab = this.sessions.createTab({ title: args.slice(1).join(" ") || undefined });
        return { ok: true, data: { id: tab.id, title: tab.title } };
      }
      return { ok: false, error: "Usage: cantrip tab [list|new]" };
    }

    // `cantrip cluster join`, `leave` or `approve` wrote the cluster files from its own process.
    if (command === "cluster-changed") {
      if (this.cluster || this.clusterFilesExist()) (await this.loadCluster()).reload();
      return { ok: true };
    }

    if (command === "config") {
      const cfg = this.configStore.current as unknown as Record<string, unknown>;
      if (sub === "list" || !args[0]) return { ok: true, data: cfg };
      if (sub === "get" && args[1]) {
        if (!Object.prototype.hasOwnProperty.call(cfg, args[1])) return { ok: false, error: `Unknown config key '${args[1]}'.` };
        return { ok: true, data: { [args[1]]: cfg[args[1]] } };
      }
      if (sub === "set" && args[1] && args[2] !== undefined) {
        const key = args[1];
        const UI_ONLY_KEYS = new Set([
          "allowActions", "remoteAccessEnabled", "memoryDir", "localBaseURL", "localAPIKey",
          "claudePath", "copilotPath", "codexPath", "agyPath",
        ]);
        if (UI_ONLY_KEYS.has(key)) {
          return { ok: false, error: `'${key}' is security-sensitive and can only be changed in the Settings window on this PC.` };
        }
        const refusal = this.cluster?.settings.configRefusal(key);
        if (refusal) return { ok: false, error: refusal };
        const raw = args.slice(2).join(" ");
        const parsed = raw === "true" ? true : raw === "false" ? false : /^\d+$/.test(raw) ? Number(raw) : raw;
        const { updates, errors } = this.configStore.validateChanges({ [key]: parsed }, true);
        if (Object.keys(errors).length) return { ok: false, error: Object.values(errors).join("; ") };
        this.configStore.update(updates);
        if ("lanPort" in updates) await this.syncLANListener();
        return { ok: true, data: { [key]: (this.configStore.current as unknown as Record<string, unknown>)[key] } };
      }
      return { ok: false, error: "Usage: cantrip config [list|get KEY|set KEY VALUE]" };
    }

    return { ok: false, error: `Unknown command '${command}'. Run 'cantrip help'.` };
  }
}

function bearer(req: http.IncomingMessage): string {
  const header = String(req.headers.authorization ?? "");
  return header.startsWith("Bearer ") ? header.slice(7).trim() : "";
}

function cleanTitle(raw: string): string {
  return raw.replace(/\s+/g, " ").trim().slice(0, 80);
}

function listenServer(server: http.Server | tls.Server, port: number, host: string): Promise<void> {
  return new Promise((resolve, reject) => {
    const onError = (err: Error) => {
      server.removeListener("listening", onListening);
      reject(err);
    };
    const onListening = () => {
      server.removeListener("error", onError);
      resolve();
    };
    server.once("error", onError);
    server.once("listening", onListening);
    server.listen(port, host);
  });
}
