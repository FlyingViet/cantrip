import { createHash, randomBytes, timingSafeEqual } from "node:crypto";
import * as http from "node:http";
import * as tls from "node:tls";
import { gzipSync } from "node:zlib";
import type { SecretBox } from "../store";
import { PSK_CIPHERS, PSK_IDENTITY, pskKey } from "../transport";
import { StandardHostBackendRuntime, type HostBackendRuntime } from "./backends";
import { HostBackendMonitor } from "./cliDiscovery";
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
import { join } from "node:path";

export const LOCAL_CLIENT_KEY_HEADER = "x-cantrip-local-key";
const MAX_JSON_BODY_BYTES = 8 * 1024 * 1024;
const MAX_CHUNK_BODY_BYTES = 16 * 1024 * 1024;

export interface WindowsHostOptions {
  dataDir: string;
  secretBox: SecretBox;
  /** Optional custom backend runtime (for deterministic tests). */
  backendRuntime?: HostBackendRuntime;
  /** Override loopback bind port (0 = ephemeral in tests). */
  loopbackPortOverride?: number;
  /** Called when host settings affecting tray/login-item change. */
  onSettingsChanged?: () => void;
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
  readonly localKey = randomBytes(32).toString("base64url");

  private httpServer: http.Server | null = null;
  private lanServer: tls.Server | null = null;
  private readonly lanSockets = new Set<tls.TLSSocket>();
  private actualLoopbackPort = 0;
  private actualLANPort: number | null = null;
  private detectedTailscaleURL = "";
  private readonly log: (line: string) => void;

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
    this.configStore.setOnMutate(() => this.options.onSettingsChanged?.());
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
    void detectTailscaleDNSName().then((url) => {
      if (url) this.detectedTailscaleURL = url;
    });
    this.monitor.start();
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
    this.configStore.clearPending();
    this.sessions.disposeAll();
    await this.stopLANListener();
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

  private isAuthorized(req: http.IncomingMessage): boolean {
    const header = String(req.headers.authorization ?? "");
    if (!header.startsWith("Bearer ")) return false;
    const provided = header.slice(7).trim();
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

  private async readJSON(req: http.IncomingMessage): Promise<Record<string, unknown> | null> {
    const buf = await this.readBody(req, MAX_JSON_BODY_BYTES);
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
        this.sendJSON(req, res, 200, { status: "ok", host: "windows" });
        return;
      }

      if (!pathname.startsWith("/api/v1/")) {
        this.sendError(req, res, 404, "Not found.");
        return;
      }

      if (!this.isAuthorized(req)) {
        this.sendError(req, res, 401, "invalid pairing token");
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
          this.sendJSON(req, res, 200, this.sessions.listSnapshot());
          return;
        }
        if (method === "POST") {
          const body = await this.readJSON(req);
          if (!body) return this.sendError(req, res, 400, "Send a JSON object.");
          const tab = this.sessions.createTab({
            sectionID: typeof body.sectionID === "string" ? body.sectionID : null,
            workdir: typeof body.workdir === "string" ? body.workdir : undefined,
            title: typeof body.title === "string" ? body.title : undefined,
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
        this.handleHomeRoutes(req, res, method, pathname, url.searchParams);
        return;
      }

      if (pathname === "/api/v1/settings") {
        await this.handleSettingsRoute(req, res, method);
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

      if (pathname === "/api/v1/mcp" && method === "GET") {
        this.sendJSON(req, res, 200, { servers: [], revision: "win-phase1" });
        return;
      }
      if (pathname === "/api/v1/skills" && method === "GET") {
        this.sendJSON(req, res, 200, { skills: [], rules: [], drift: [] });
        return;
      }
      if (pathname === "/api/v1/memory" && method === "GET") {
        this.sendJSON(req, res, 200, { enabled: false, exists: false, documents: [] });
        return;
      }
      if (pathname === "/api/v1/copilot/usage" && method === "GET") {
        this.sendJSON(req, res, 200, { isRefreshing: false, activeBackend: this.configStore.current.backend });
        return;
      }
      if (pathname === "/api/v1/github/builds" && method === "GET") {
        this.sendJSON(req, res, 200, { repositories: [], isRefreshing: false });
        return;
      }
      if (pathname === "/api/v1/maintenance" && method === "GET") {
        this.sendJSON(req, res, 200, {
          revision: "00000000-0000-0000-0000-000000000001",
          available: false,
          unavailableReason: "Windows host updates use the Windows installer (Phase 4 adds in-app auto-updates).",
          runningBuild: "windows-host",
          busySessions: this.sessions.allTabs.filter((t) => t.isStreaming).length,
          acceptedRequestIDs: [],
          install: "release",
          actions: [],
        });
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
        });
        if (result.error) return this.sendError(req, res, result.status ?? 400, result.error);
        if (query.get("ack") === "compact") {
          this.sendJSON(req, res, 202, {
            ok: true,
            accepted: true,
            deduplicated: false,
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
        this.sendJSON(req, res, 200, { message: { ...msg, isLocalPrivate: false } });
        return;
      }
    }

    if (sub === "metadata" && method === "POST") {
      const body = await this.readJSON(req);
      if (!body) return this.sendError(req, res, 400, "Send a JSON object.");
      if (typeof body.customTitle === "string") session.customTitle = cleanTitle(body.customTitle);
      if (typeof body.isLocked === "boolean" && !session.isCantripHome) session.isLocked = body.isLocked;
      if (typeof body.workdir === "string" && body.workdir.trim()) {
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
    if (sub === "resumeQueue" && method === "POST") {
      session.resumeQueue();
      this.sendJSON(req, res, 200, { session: session.detail({ recentExchanges }) });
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
      if (method === "DELETE") {
        if (!session.removeQueued(rest[2])) return this.sendError(req, res, 404, "Queued message not found.");
        this.sendJSON(req, res, 200, { session: session.detail({ recentExchanges }) });
        return;
      }
      if (method === "POST" && rest[3] === "send-now") {
        const err = session.sendQueuedNow(rest[2]);
        if (err.error) return this.sendError(req, res, err.status ?? 400, err.error);
        this.sendJSON(req, res, 200, { session: session.detail({ recentExchanges }) });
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

  private handleHomeRoutes(
    req: http.IncomingMessage,
    res: http.ServerResponse,
    method: string,
    pathname: string,
    query: URLSearchParams,
  ): void {
    if (method !== "GET") return this.sendError(req, res, 405, "Method not allowed.");
    if (pathname === "/api/v1/home") {
      const rev = query.get("revision");
      if (rev && rev === this.sessions.homeSession.historyRevision) {
        this.sendJSON(req, res, 200, { unchanged: true });
        return;
      }
      this.sendJSON(req, res, 200, { session: this.sessions.homeSession.detail({ recentExchanges: 3 }) });
      return;
    }
    if (pathname === "/api/v1/home/tasks") {
      this.sendJSON(req, res, 200, { tasks: [], revision: "win-home-1", supportsReordering: true });
      return;
    }
    if (pathname === "/api/v1/home/artifacts") {
      this.sendJSON(req, res, 200, { artifacts: [], revision: "win-home-1", supportsDownloads: true });
      return;
    }
    if (pathname === "/api/v1/home/background") {
      this.sendJSON(req, res, 200, {
        sessionID: HOME_BG_SESSION_ID,
        runs: [],
        queued: [],
        revision: "win-home-1",
        maxParallel: 3,
        runningCount: 0,
        supportsStop: true,
      });
      return;
    }
    if (pathname === "/api/v1/home/upcoming") {
      this.sendJSON(req, res, 200, { items: [], revision: "win-home-1" });
      return;
    }
    this.sendError(req, res, 404, "Not found.");
  }

  private async handleSettingsRoute(req: http.IncomingMessage, res: http.ServerResponse, method: string): Promise<void> {
    const local = this.isLocalClient(req);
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

    const { updates, localAPIKey, errors, guardedKeys } = this.configStore.validateChanges(
      body.changes as Record<string, unknown>,
      local,
    );
    if (Object.keys(errors).length > 0) {
      return this.sendJSON(req, res, 422, { error: "Check the highlighted settings.", fields: errors });
    }

    const prevBackend = this.configStore.current.backend;
    const prevLANPort = this.configStore.current.lanPort;
    if (guardedKeys.length > 0) {
      if (this.configStore.pendingChange) {
        return this.sendJSON(req, res, 409, {
          error: "Keep or undo the pending change before making another guarded change.",
          settings: this.configStore.buildManifest(local, this.listenerStatus()),
        });
      }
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

    this.sendJSON(req, res, 200, this.configStore.buildManifest(local, this.listenerStatus()));
  }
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
