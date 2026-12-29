import {
  app, BrowserWindow, clipboard, dialog, globalShortcut, Menu, MenuItemConstructorOptions, ipcMain, IpcMainEvent, IpcMainInvokeEvent,
  nativeImage, nativeTheme, net, protocol, safeStorage, session, shell, Tray, Notification, powerMonitor,
} from "electron";
import { spawn } from "node:child_process";
import { randomBytes } from "node:crypto";
import { appendFileSync, mkdirSync, readFileSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import { basename, extname, join, resolve, sep } from "node:path";
import { backendsBridgeRequest } from "./backendsBridge";
import { artifactSaveRequest, DownloadResult, downloadError, downloadOverHTTPS, downloadOverPSK } from "./download";
import { mcpBridgeRequest } from "./mcpBridge";
import { hooksBridgeRequest } from "./hooksBridge";
import { runCantripCli } from "./host/cantripCli";
import { LOCAL_CLIENT_KEY_HEADER, WindowsHostServer } from "./host/server";
import type { ScreenState } from "./host/cluster/adoptionHost";
import { adoptionPage } from "./host/cluster/adoptionWindow";
import { migrateLegacyGatewayUserData } from "./migration";
import {
  AccessServiceToken, PairingError, ServerConfig, displayName, parsePairingLink, redeemPairingTicket, scopedAccessHeaders,
  validateAccessToken, validateServer, validateToken,
} from "./pairing";
import { approvalNotice } from "./approvalNotice";
import { hostname } from "node:os";
import { ClusterClient, type Access } from "./clusterClient";
import { Route, describeRoute, routesFor } from "./router";
import { probeAllServers } from "./reachability";
import { keepNewToken, settingsBridgeRequest, settingsRevisionInfo, takePairingToken } from "./settingsBridge";
import { GATEWAY_CSP, SpaceFrameRegistry, shouldAllowSubframeNavigation } from "./spaceFrames";
import { LOCAL_HOST_ID, Pairing, SettingsStore } from "./store";
import { HostRequest, HostResponse, LocalFileError, forwardedHeaders, sendOverHTTPS, sendOverPSK } from "./transport";

const HOST_SCHEME = "cantrip-host";
const HOST_ORIGIN = `${HOST_SCHEME}://mac/`;
// Persistent for the page's preferences (mascot, drafts, collapsed groups). The page never sees the
// pairing token; the DPAPI-encrypted settings file is its only copy.
const HOST_PARTITION = "persist:cantrip-gateway";
const LINK_SCHEME = "cantripagent";
const APP_ID = "dev.flyingviet.cantrip.windows";
const GATEWAY_SOURCE = "https://github.com/FlyingViet/cantrip/tree/main/Clients/CantripGatewayMac";
/** The bundled Gateway interface (Preact), served from the same origin as the Mac's API. */
const GATEWAY_ROOT = resolve(__dirname, "../gateway");
/**
 * Per-launch secret the Gateway page sends with each API call; only those calls get the pairing
 * token. The page never sees the token, and MCP App frames (sandboxed, opaque origin) get nothing.
 */
const GATEWAY_KEY = randomBytes(32).toString("base64url");
const spaceFrames = new SpaceFrameRegistry();
const CONTENT_TYPES: Record<string, string> = {
  ".html": "text/html; charset=utf-8", ".js": "text/javascript; charset=utf-8", ".css": "text/css; charset=utf-8",
  ".png": "image/png", ".svg": "image/svg+xml", ".json": "application/json", ".woff2": "font/woff2", ".map": "application/json",
};
const IS_WINDOWS = process.platform === "win32";
const TOOLBAR_HEIGHT = 52;
const WINDOW_BACKGROUND = "#1e1f21";

protocol.registerSchemesAsPrivileged([{
  scheme: HOST_SCHEME,
  privileges: { standard: true, secure: true, supportFetchAPI: true, corsEnabled: true, stream: true },
}]);

// End-to-end tests run against a throwaway profile.
if (process.env.CANTRIP_GATEWAY_USER_DATA) app.setPath("userData", process.env.CANTRIP_GATEWAY_USER_DATA);

// Run legacy Cantrip Gateway -> Cantrip userData migration BEFORE app.whenReady() so Chromium
// loads the migrated Local State (os_crypt.encrypted_key) needed to decrypt safeStorage tokens.
const earlyMigration = !process.argv.includes("--cli")
  ? migrateLegacyGatewayUserData(app.getPath("userData"))
  : { migratedSettings: false, migratedHost: false, migratedLocalState: false };

let store: SettingsStore;
let localHost: WindowsHostServer | null = null;
let selectedIsLocal = false;
let pairing: Pairing | null = null;
let router: ClusterClient | null = null;
let mainWindow: BrowserWindow | null = null;
let settingsWindow: BrowserWindow | null = null;
let tray: Tray | null = null;
let quitting = false;
let registeredHotkey: string | null = null;
let hotkeyConflict = false;
let pendingLink: string | null = null;
let pendingNotice: string | null = null;
let status = { connected: false, route: "", message: "", server: "", connectionID: "", isLocal: false, isFallback: false };
/** The selected Mac's settings support and revision from the main window's tab-list poll (null until it polls). */
let macSettings: { supportsSettings: boolean; settingsRevision: string } | null = null;

// MARK: - Log (content-free: routes and errors, never tokens or messages)

function logFile(): string {
  return join(app.getPath("userData"), "logs", "gateway.log");
}

function log(line: string): void {
  try {
    const file = logFile();
    mkdirSync(join(app.getPath("userData"), "logs"), { recursive: true });
    try {
      if (statSync(file).size > 1_000_000) renameSync(file, `${file}.1`);
    } catch { /* first write */ }
    appendFileSync(file, `[${new Date().toISOString()}] ${line}\n`);
  } catch { /* logging must never break the app */ }
}

// MARK: - Host bridge

function routeAccessHeaders(route: Route, requestPath: string, server: ServerConfig, accessToken?: AccessServiceToken | null): Record<string, string> {
  if (route.kind !== "fallback" || !server.fallbackURL || !accessToken) return {};
  const targetURL = new URL(requestPath.replace(/^\//, ""), route.origin).toString();
  return scopedAccessHeaders(server.fallbackURL, targetURL, accessToken);
}

function sendRoute({ route, psk }: Access, request: HostRequest, active: Pairing, headersTimeoutMs?: number): Promise<HostResponse> {
  if (route.kind === "direct") return sendOverPSK(route, psk.secret, request, { pskIdentity: psk.identity, ...(headersTimeoutMs ? { idleTimeoutMs: headersTimeoutMs } : {}) });
  const extraHeaders = routeAccessHeaders(route, request.path, active.server, active.accessToken);
  return sendOverHTTPS(route.origin, request, net.fetch.bind(net), {
    extraHeaders,
    ...(headersTimeoutMs ? { headersTimeoutMs } : {}),
    isFallbackOrAccessScoped: route.kind === "fallback",
    allowHTML: request.path.startsWith("/mcp-app/"),
  });
}

/** Removes a partial download; a file that can't be removed is left rather than failing the save. */
function discard(file: string): void {
  try { rmSync(file, { force: true }); } catch { /* left for the user */ }
}

function downloadRoute({ route, psk, bearer }: Access, plain: HostRequest, destination: string): Promise<DownloadResult> {
  if (!pairing) throw new Error("Not paired.");
  const request = { ...plain, headers: { ...plain.headers, authorization: `Bearer ${bearer}` } };
  if (route.kind === "direct") return downloadOverPSK(route, psk.secret, request, destination, { pskIdentity: psk.identity });
  const extraHeaders = routeAccessHeaders(route, request.path, pairing.server, pairing.accessToken);
  return downloadOverHTTPS(route.origin, request, net.fetch.bind(net), destination, {
    extraHeaders,
    isFallbackOrAccessScoped: route.kind === "fallback",
  });
}

function localHostPairing(): Pairing | null {
  if (!localHost || !localHost.loopbackPort) return null;
  return {
    server: {
      name: `${localHost.configStore.current.hostName} (This PC)`,
      url: localHost.loopbackOrigin,
      directAddress: "",
      tailscaleOnly: true,
    },
    token: localHost.token,
  };
}

function loadActiveSelection(): { pairing: Pairing | null; isLocal: boolean } {
  const list = store.list();
  if (list.selectedID === LOCAL_HOST_ID || (list.selectedID === null && list.servers.length === 0)) {
    const local = localHostPairing();
    if (local) return { pairing: local, isLocal: true };
  }
  const remote = store.load();
  if (remote) return { pairing: remote, isLocal: false };
  const fallback = localHostPairing();
  return fallback ? { pairing: fallback, isLocal: true } : { pairing: null, isLocal: false };
}

function configureRouter(): void {
  const selectedPairing = pairing;
  const isLocal = selectedIsLocal;
  const selectedID = isLocal ? null : store.list().selectedID;
  router = selectedPairing
    ? new ClusterClient(isLocal ? null : selectedPairing.cluster ?? null, {
      server: selectedPairing.server,
      token: selectedPairing.token,
      name: hostname(),
      follow: !isLocal,
      send: (access, request, timeoutMs) => sendRoute(access, request, selectedPairing, timeoutMs),
      save: (cluster) => {
        if (pairing !== selectedPairing || !selectedID) return;
        selectedPairing.cluster = cluster;
        try { store.setCluster(selectedID, cluster); } catch (error) { log(`cluster: ${error instanceof Error ? error.message : String(error)}`); }
      },
      onRoute: (route, device) => {
        if (pairing !== selectedPairing) return;
        log(`route: ${describeRoute(route)}`);
        updateStatus({
          route: isLocal ? `This PC (127.0.0.1:${localHost?.loopbackPort ?? ""})` : describeRoute(route),
          server: device ?? displayName(selectedPairing.server),
          isLocal,
          isFallback: !isLocal && route.kind === "fallback",
        });
      },
      log,
    })
    : null;
  status = {
    connected: false,
    route: isLocal && localHost ? `This PC (127.0.0.1:${localHost.loopbackPort})` : router ? describeRoute(router.current) : "",
    message: "",
    server: pairing ? router?.device ?? displayName(pairing.server) : "",
    connectionID: isLocal ? LOCAL_HOST_ID : (store.list().selectedID ?? ""),
    isLocal,
    isFallback: !isLocal && router?.current.kind === "fallback",
  };
}

function updateStatus(change: Partial<typeof status>): void {
  const before = JSON.stringify(status);
  status = { ...status, ...change };
  if (JSON.stringify(status) === before) return;
  if (mainWindow && pairing) {
    const label = status.isLocal ? "This PC" : "the Mac";
    const state = status.connected ? status.route : `Can't reach ${label}`;
    mainWindow.setTitle(`Cantrip · ${status.server || displayName(pairing.server)} · ${state}`);
  }
  mainWindow?.webContents.send("gateway:status", status);
  settingsWindow?.webContents.send("gateway:status", status);
}

function serveGatewayFile(pathname: string): Response {
  const relative = pathname === "/" ? "index.html" : decodeURIComponent(pathname).replace(/^\/+/, "");
  const file = resolve(GATEWAY_ROOT, relative);
  if (!file.startsWith(GATEWAY_ROOT + sep)) return new Response("Not found", { status: 404 });
  try {
    const body = readFileSync(file);
    const headers: Record<string, string> = {
      "content-type": CONTENT_TYPES[extname(file).toLowerCase()] ?? "application/octet-stream",
      "cache-control": "no-store",
      "x-content-type-options": "nosniff",
    };
    if (file.endsWith(".html")) headers["content-security-policy"] = GATEWAY_CSP;
    return new Response(new Uint8Array(body), { status: 200, headers });
  } catch {
    return new Response("Not found", { status: 404 });
  }
}

function jsonError(status: number, error: string): Response {
  return new Response(JSON.stringify({ error }), { status, headers: { "content-type": "application/json" } });
}

async function handleHostRequest(request: Request): Promise<Response> {
  const url = new URL(request.url);
  if (url.host !== "mac") return new Response("Not found", { status: 404 });
  // Sandboxed Space iframes load from local in-memory URLs with their own SPACE_FRAME_CSP header
  // (avoiding srcdoc inheritance of GATEWAY_CSP) and never forward requests or tokens to the host.
  const spaceFrame = spaceFrames.responseFor(url.pathname, request.method);
  if (spaceFrame) return spaceFrame;
  const isAPI = url.pathname.startsWith("/api/");
  // MCP App views load from single-use URLs the host mints; they never carry the token.
  if (!isAPI && !url.pathname.startsWith("/mcp-app/") && url.pathname !== "/health") return serveGatewayFile(url.pathname);
  if (!router || !pairing) return jsonError(503, "This PC isn't paired with a Mac yet.");
  const requestedRouter = router;
  const headers = forwardedHeaders(request.headers);
  delete headers.authorization;
  if (isAPI && request.headers.get("x-cantrip-gateway") === GATEWAY_KEY) {
    headers.authorization = `Bearer ${pairing.token}`;
    if (selectedIsLocal && localHost) headers[LOCAL_CLIENT_KEY_HEADER] = localHost.localKey;
  }
  const hostRequest: HostRequest = {
    method: request.method,
    path: url.pathname + url.search,
    headers,
    body: request.method === "GET" || request.method === "HEAD" ? undefined : Buffer.from(await request.arrayBuffer()),
  };
  if (router !== requestedRouter) return jsonError(503, "The paired connection changed.");
  try {
    const response = await requestedRouter.request(hostRequest);
    if (router !== requestedRouter) return jsonError(503, "The paired connection changed.");
    if (!status.connected) log(`connected: ${describeRoute(router.current)}`);
    updateStatus({ connected: true, route: describeRoute(router.current), message: "" });
    const empty = request.method === "HEAD" || [204, 304].includes(response.status);
    return new Response(empty ? null : new Uint8Array(response.body), { status: response.status, headers: response.headers });
  } catch (error) {
    if (router !== requestedRouter) return jsonError(503, "The paired connection changed.");
    const message = error instanceof Error ? error.message : String(error);
    if (status.connected || status.message !== message) log(`unreachable: ${message}`);
    updateStatus({ connected: false, message });
    return jsonError(502, `Can't reach your Mac. ${message}`);
  }
}

// MARK: - Windows

function windowStateFile(): string {
  return join(app.getPath("userData"), "window.json");
}

function savedBounds(): Electron.Rectangle | undefined {
  try {
    const bounds = JSON.parse(readFileSync(windowStateFile(), "utf8"));
    if ([bounds.x, bounds.y, bounds.width, bounds.height].every(Number.isFinite)) return bounds;
  } catch { /* first launch */ }
  return undefined;
}

function isHostURL(url: string): boolean {
  return url.startsWith(HOST_ORIGIN);
}

function openExternally(url: string): void {
  if (/^https?:\/\//i.test(url)) void shell.openExternal(url);
}

/** App commands the Gateway page runs (menu items on macOS, the page's own shortcuts on Windows). */
export type GatewayCommand =
  | "chat" | "tasks" | "artifacts" | "background" | "newTab" | "newMessage" | "voiceMode"
  | "togglePause" | "modelSettings" | "startFresh" | "usage" | "memory" | "builds" | "mascot" | "toggleTerminal"
  | "githubSignIn";

function sendCommand(command: GatewayCommand): void {
  if (!mainWindow) return;
  if (mainWindow.isMinimized()) mainWindow.restore();
  mainWindow.show();
  mainWindow.webContents.send("gateway:command", command);
}

/** Kept until they're clicked or dismissed: a collected Notification loses its click. */
const approvalNotices = new Set<Notification>();

/** A clicked notification shows its card in the page's Inspector. */
function openApproval(id: string): void {
  if (!mainWindow) return;
  if (mainWindow.isMinimized()) mainWindow.restore();
  mainWindow.show();
  mainWindow.focus();
  mainWindow.webContents.send("gateway:approval", id);
}

function createMainWindow(): void {
  if (mainWindow) {
    void mainWindow.loadURL(HOST_ORIGIN);
    mainWindow.show();
    return;
  }
  const bounds = savedBounds();
  const window = new BrowserWindow({
    width: bounds?.width ?? 1180,
    height: bounds?.height ?? 820,
    x: bounds?.x,
    y: bounds?.y,
    minWidth: 760,
    minHeight: 540,
    title: "Cantrip Gateway",
    backgroundColor: WINDOW_BACKGROUND,
    show: false,
    // A unified toolbar like the Mac app's: the page draws the title bar; Windows keeps its
    // caption buttons as an overlay in the toolbar row.
    titleBarStyle: "hidden",
    ...(IS_WINDOWS
      ? { titleBarOverlay: { color: WINDOW_BACKGROUND, symbolColor: "#e8e8ea", height: TOOLBAR_HEIGHT } }
      : process.platform === "darwin" ? { trafficLightPosition: { x: 22, y: 19 } } : {}),
    webPreferences: {
      partition: HOST_PARTITION,
      preload: join(__dirname, "../preload/gateway.js"),
      contextIsolation: true,
      sandbox: true,
      nodeIntegration: false,
      spellcheck: true,
    },
  });
  mainWindow = window;
  window.on("page-title-updated", (event) => event.preventDefault());
  window.once("ready-to-show", () => window.show());
  window.on("close", (event) => {
    try { writeFileSync(windowStateFile(), JSON.stringify(window.getNormalBounds())); } catch { /* best effort */ }
    if (!quitting && localHost?.configStore.current.keepRunningInBackground) {
      event.preventDefault();
      window.hide();
    }
  });
  window.on("closed", () => {
    spaceFrames.clear();
    if (mainWindow === window) mainWindow = null;
  });
  window.on("focus", () => window.webContents.send("gateway:active", true));
  window.on("blur", () => window.webContents.send("gateway:active", false));
  window.webContents.setWindowOpenHandler(({ url }) => {
    openExternally(url);
    return { action: "deny" };
  });
  window.webContents.on("did-start-navigation", (details) => {
    if (details.isMainFrame && !details.isSameDocument) spaceFrames.clear();
  });
  window.webContents.on("will-frame-navigate", (details) => {
    if (!details.isMainFrame && !shouldAllowSubframeNavigation(details.url, details.frame?.url, HOST_ORIGIN)) {
      details.preventDefault();
    }
  });
  window.webContents.on("will-navigate", (event, url) => {
    if (isHostURL(url) && new URL(url).pathname === "/") return;
    event.preventDefault();
    openExternally(url);
  });
  window.webContents.on("before-input-event", (event, input) => {
    if (input.type !== "keyDown") return;
    const primary = IS_WINDOWS ? input.control : input.meta;
    const key = input.key.toLowerCase();
    if (primary && (key === "=" || key === "+")) window.webContents.setZoomLevel(window.webContents.getZoomLevel() + 0.5);
    else if (primary && key === "-") window.webContents.setZoomLevel(window.webContents.getZoomLevel() - 0.5);
    else if (primary && key === "0") window.webContents.setZoomLevel(0);
    else if ((primary && input.shift && key === "i") || key === "f12") window.webContents.toggleDevTools();
    else if (primary && key === ",") openSettings();
    else return;
    event.preventDefault();
  });
  updateStatus({});
  if (pairing) window.setTitle(`Cantrip Gateway · ${displayName(pairing.server)}`);
  void window.loadURL(HOST_ORIGIN);
}

let adoptionWindow: BrowserWindow | null = null;

/** *Ready to adopt*: a window of this process with this PC's code. It runs no script and has no bridge, so
 *  nothing but a person can read the code or open it; closing it stops the offer. */
function showAdoption(state: ScreenState): void {
  if (state.kind === "off") {
    adoptionWindow?.destroy();
    return;
  }
  const isNew = !adoptionWindow;
  const window = adoptionWindow ?? new BrowserWindow({
    width: 460, height: 400, resizable: false, minimizable: false, maximizable: false, fullscreenable: false,
    title: "Ready to adopt", backgroundColor: WINDOW_BACKGROUND, show: false, autoHideMenuBar: true,
    webPreferences: { partition: "adoption", javascript: false, contextIsolation: true, sandbox: true, nodeIntegration: false },
  });
  adoptionWindow = window;
  if (isNew) {
    // Not in screenshots or screen sharing.
    window.setContentProtection(true);
    window.webContents.setWindowOpenHandler(() => ({ action: "deny" }));
    window.webContents.on("will-navigate", (event) => event.preventDefault());
    window.on("closed", () => {
      if (adoptionWindow === window) adoptionWindow = null;
      void localHost?.closeAdoption();
    });
  }
  void window.loadURL(adoptionPage(state)).catch(() => undefined);
  window.show();
}

const SETTINGS_PAGE = `${HOST_ORIGIN}settings.html`;

/** Settings (Ctrl+,): saved Macs and voice, like the Mac app's Settings window. Not modal. */
function openSettings(link?: string): void {
  if (link) pendingLink = link;
  if (settingsWindow) {
    if (pendingLink) settingsWindow.webContents.send("gateway:link", pendingLink);
    pendingLink = null;
    if (settingsWindow.isMinimized()) settingsWindow.restore();
    settingsWindow.show();
    settingsWindow.focus();
    return;
  }
  const window = new BrowserWindow({
    width: 640,
    height: 760,
    minWidth: 480,
    minHeight: 520,
    title: "Settings · Cantrip Gateway",
    backgroundColor: WINDOW_BACKGROUND,
    show: false,
    titleBarStyle: "hidden",
    ...(IS_WINDOWS
      ? { titleBarOverlay: { color: WINDOW_BACKGROUND, symbolColor: "#e8e8ea", height: 44 } }
      : process.platform === "darwin" ? { trafficLightPosition: { x: 16, y: 14 } } : {}),
    webPreferences: {
      partition: HOST_PARTITION,
      preload: join(__dirname, "../preload/settings.js"),
      contextIsolation: true,
      sandbox: true,
      nodeIntegration: false,
    },
  });
  settingsWindow = window;
  window.once("ready-to-show", () => window.show());
  window.on("closed", () => {
    if (settingsWindow === window) settingsWindow = null;
    if (!pairing && !mainWindow) app.quit();
  });
  window.webContents.setWindowOpenHandler(({ url }) => {
    openExternally(url);
    return { action: "deny" };
  });
  window.webContents.on("will-navigate", (event) => event.preventDefault());
  // The mouse's back button: Windows sends it as an app command (the page goes back from a section's page).
  window.on("app-command", (_event, command) => {
    if (command === "browser-backward") window.webContents.send("gateway:settings-back");
  });
  window.webContents.on("before-input-event", (event, input) => {
    if (input.type === "keyDown" && ((IS_WINDOWS ? input.control : input.meta) && input.shift && input.key.toLowerCase() === "i")) {
      window.webContents.toggleDevTools();
      event.preventDefault();
    }
  });
  void window.loadURL(SETTINGS_PAGE);
}

// MARK: - IPC

function fromSettings(event: IpcMainInvokeEvent): void {
  const frame = event.senderFrame;
  if (!settingsWindow || event.sender !== settingsWindow.webContents || !frame || frame.parent || !frame.url.startsWith(SETTINGS_PAGE)) {
    throw new Error("Not allowed.");
  }
}

interface RouteCheck { route: string; ok: boolean; message: string; milliseconds: number }

async function checkRoutes(server: ServerConfig, token: string, accessToken?: AccessServiceToken | null): Promise<RouteCheck[]> {
  const checks: RouteCheck[] = [];
  for (const route of routesFor(server)) {
    const started = Date.now();
    const request: HostRequest = { method: "GET", path: "/api/v1/sessions", headers: { authorization: `Bearer ${token}`, accept: "application/json" } };
    try {
      const response = route.kind === "direct"
        ? await sendOverPSK(route, token, request)
        : await sendOverHTTPS(route.origin, request, net.fetch.bind(net), {
          headersTimeoutMs: 10000,
          extraHeaders: routeAccessHeaders(route, request.path, server, accessToken),
          isFallbackOrAccessScoped: route.kind === "fallback",
        });
      const ok = response.status === 200;
      checks.push({
        route: describeRoute(route), ok, milliseconds: Date.now() - started,
        message: ok ? "Connected" : response.status === 401 ? "The host rejected the pairing token." : `The host answered with HTTP ${response.status}.`,
      });
    } catch (error) {
      checks.push({ route: describeRoute(route), ok: false, message: (error as Error).message, milliseconds: Date.now() - started });
    }
  }
  return checks;
}

function readForm(input: unknown): { server: ServerConfig; token: string; accessToken?: AccessServiceToken | null } {
  const form = (input ?? {}) as Partial<ServerConfig> & {
    token?: string;
    id?: string;
    cfAccessClientId?: string;
    cfAccessClientSecret?: string;
  };
  const server = validateServer({
    name: String(form.name ?? ""),
    url: String(form.url ?? ""),
    directAddress: String(form.directAddress ?? ""),
    fallbackURL: String(form.fallbackURL ?? ""),
    tailscaleOnly: Boolean(form.tailscaleOnly),
  });
  const typed = String(form.token ?? "").trim();
  // An empty token field keeps the saved one when testing a saved Mac.
  const saved = form.id ? store.list().servers.find((item) => item.id === form.id) : undefined;
  const token = typed ? validateToken(typed) : saved ? saved.token : validateToken("");
  const hasAccessInput = Boolean((form.cfAccessClientId ?? "").trim() || (form.cfAccessClientSecret ?? "").trim());
  const accessToken = hasAccessInput
    ? validateAccessToken(form.cfAccessClientId, form.cfAccessClientSecret)
    : (saved && saved.server.fallbackURL === server.fallbackURL ? saved.accessToken ?? null : undefined);
  return { server, token, accessToken };
}

function userError(error: unknown): { error: string } {
  return { error: error instanceof PairingError || error instanceof Error ? error.message : String(error) };
}

function localHostRoutesSummary(): string[] {
  if (!localHost) return ["Local host unavailable"];
  const s = localHost.listenerStatus();
  const routes = [`Local (127.0.0.1:${s.loopbackPort})`];
  if (localHost.configStore.current.remoteAccessEnabled) {
    if (s.lanPort && s.lanAddresses[0]) routes.push(`LAN TLS-PSK (${s.lanAddresses[0]}:${s.lanPort})`);
    if (s.tailscaleURL) routes.push(`HTTPS (${new URL(s.tailscaleURL).host})`);
  }
  return routes;
}

function serverSummaries(): Array<{ id: string; name: string; isLocal: boolean; selected: boolean }> {
  const s = settingsState();
  return s.servers.map((srv) => ({
    id: srv.id,
    name: srv.name,
    isLocal: Boolean(srv.isLocal),
    selected: srv.id === s.selectedID,
  }));
}

function settingsState() {
  const list = store.list();
  const remoteServers = list.servers.map((saved) => ({
    id: saved.id,
    name: displayName(saved.server),
    customName: saved.server.name,
    url: saved.server.url,
    directAddress: saved.server.directAddress,
    fallbackURL: saved.server.fallbackURL ?? "",
    hasAccessToken: Boolean(saved.accessToken),
    tailscaleOnly: saved.server.tailscaleOnly,
    routes: routesFor(saved.server).map(describeRoute),
    tokenSuffix: saved.token.slice(-4),
    isLocal: false,
  }));
  const localEntry = localHost && localHost.loopbackPort
    ? [{
      id: LOCAL_HOST_ID,
      name: `${localHost.configStore.current.hostName} (This PC)`,
      customName: localHost.configStore.current.hostName,
      url: localHost.loopbackOrigin,
      directAddress: "",
      fallbackURL: "",
      hasAccessToken: false,
      tailscaleOnly: false,
      routes: localHostRoutesSummary(),
      tokenSuffix: localHost.token.slice(-4),
      isLocal: true,
    }]
    : [];
  return {
    servers: [...localEntry, ...remoteServers],
    selectedID: selectedIsLocal ? LOCAL_HOST_ID : list.selectedID,
    unreadable: list.unreadable,
    status,
    version: app.getVersion(),
    platform: process.platform,
    macSettings,
  };
}

function pushSettingsState(): void {
  settingsWindow?.webContents.send("gateway:servers", settingsState());
  mainWindow?.webContents.send("gateway:servers-summary", serverSummaries());
}

/** Connects to the selected Mac or local Windows host: the main window starts fresh. */
function activateSelection(source: string): void {
  spaceFrames.clear();
  const next = loadActiveSelection();
  pairing = next.pairing;
  selectedIsLocal = next.isLocal;
  configureRouter();
  mainWindow?.webContents.send("gateway:status", status);
  macSettings = null;
  settingsWindow?.webContents.send("gateway:settings-revision", null);
  log(`${source}: ${selectedIsLocal ? `This PC (127.0.0.1:${localHost?.loopbackPort ?? ""})` : pairing ? `routes ${routesFor(pairing.server).map(describeRoute).join(", ")}` : "no host selected"}`);
  if (pairing) {
    if (mainWindow) {
      mainWindow.setTitle(`Cantrip · ${displayName(pairing.server)}`);
      mainWindow.webContents.reloadIgnoringCache();
    } else {
      createMainWindow();
    }
  } else if (mainWindow) {
    const old = mainWindow;
    mainWindow = null;
    if (!settingsWindow) openSettings();
    old.destroy();
  }
  updateTrayMenu();
  pushSettingsState();
}

function isMainTopFrame(event: IpcMainEvent | IpcMainInvokeEvent): boolean {
  const frame = event.senderFrame;
  return Boolean(mainWindow && event.sender === mainWindow.webContents && frame && !frame.parent && isHostURL(frame.url));
}

function registerIPC(): void {
  ipcMain.on("gateway:hello", (event: IpcMainEvent) => {
    const allowed = isMainTopFrame(event);
    event.returnValue = allowed
      ? {
        key: GATEWAY_KEY, version: app.getVersion(), platform: process.platform, status,
        server: pairing ? displayName(pairing.server) : "", focused: mainWindow?.isFocused() ?? true,
        servers: serverSummaries(),
      }
      : null;
  });
  ipcMain.handle("gateway:register-space-frame", (event, html: unknown) => {
    if (!isMainTopFrame(event)) throw new Error("Not allowed.");
    return spaceFrames.register(html);
  });
  ipcMain.on("gateway:dispose-space-frame", (event: IpcMainEvent, id: unknown) => {
    if (!isMainTopFrame(event)) return;
    spaceFrames.dispose(id);
  });
  ipcMain.on("gateway:notify-approval", (event: IpcMainEvent, input: unknown) => {
    if (!isMainTopFrame(event)) return;
    const notice = approvalNotice(input);
    if (!notice || !Notification.isSupported()) return;
    const shown = new Notification({ title: notice.title, body: notice.body });
    approvalNotices.add(shown);
    const done = (): void => { approvalNotices.delete(shown); };
    shown.on("click", () => { done(); openApproval(notice.id); });
    shown.on("close", done);
    shown.on("failed", done);
    shown.show();
  });
  ipcMain.handle("gateway:switch-server", (event, id: unknown) => {
    const frame = event.senderFrame;
    if (!mainWindow || event.sender !== mainWindow.webContents || !frame || frame.parent || !isHostURL(frame.url)) {
      throw new Error("Not allowed.");
    }
    try {
      store.select(String(id));
      activateSelection("switched server from sidebar");
      return { ok: true, servers: serverSummaries() };
    } catch (error) {
      return userError(error);
    }
  });
  ipcMain.on("gateway:open-settings", (event: IpcMainEvent) => {
    if (mainWindow && event.sender === mainWindow.webContents) openSettings();
  });
  ipcMain.on("gateway:open-external", (event: IpcMainEvent, url: unknown) => {
    const senders = [mainWindow?.webContents, settingsWindow?.webContents];
    if (senders.includes(event.sender) && typeof url === "string") openExternally(url);
  });
  ipcMain.on("gateway:show-log", (event: IpcMainEvent) => {
    if (mainWindow && event.sender === mainWindow.webContents) shell.showItemInFolder(logFile());
  });
  // The main window's tab-list poll: whether the Mac serves its settings and their revision, so an
  // open Settings window reloads them when they change on another device.
  ipcMain.on("gateway:settings-revision", (event: IpcMainEvent, input: unknown) => {
    const frame = event.senderFrame;
    if (!mainWindow || event.sender !== mainWindow.webContents || !frame || frame.parent || !isHostURL(frame.url)) return;
    const info = settingsRevisionInfo(input);
    if (!info) return;
    macSettings = info;
    settingsWindow?.webContents.send("gateway:settings-revision", info);
  });
  ipcMain.handle("gateway:state", (event) => {
    fromSettings(event);
    const link = pendingLink;
    const notice = pendingNotice;
    pendingLink = null;
    pendingNotice = null;
    return { ...settingsState(), link, notice };
  });
  ipcMain.handle("gateway:parse-link", async (event, link: unknown) => {
    fromSettings(event);
    try {
      const parsed = parsePairingLink(String(link ?? ""));
      const token = parsed.ticket ? await redeemPairingTicket(parsed) : parsed.token;
      return {
        server: {
          name: parsed.name,
          url: parsed.url,
          directAddress: parsed.directAddress,
          fallbackURL: parsed.fallbackURL ?? "",
          tailscaleOnly: parsed.tailscaleOnly,
        },
        token,
      };
    } catch (error) {
      return userError(error);
    }
  });
  ipcMain.handle("gateway:test", async (event, form: unknown) => {
    fromSettings(event);
    try {
      const { server, token, accessToken } = readForm(form);
      return { checks: await checkRoutes(server, token, accessToken) };
    } catch (error) {
      return userError(error);
    }
  });
  ipcMain.handle("gateway:probe-servers", async (event) => {
    fromSettings(event);
    const list = store.list();
    const byId = new Map(list.servers.map((saved) => [saved.id, saved]));
    const targets = list.servers
      .filter((saved) => saved.id !== list.selectedID)
      .map((saved) => ({ id: saved.id, routes: routesFor(saved.server), token: saved.token }));
    return probeAllServers(
      targets,
      (route, request, token, targetID) => {
        if (route.kind === "direct") {
          return sendOverPSK(route, token, request, { connectTimeoutMs: 3000, idleTimeoutMs: 3000 });
        }
        const owner = route.kind === "fallback" ? byId.get(targetID) : undefined;
        return sendOverHTTPS(route.origin, request, net.fetch.bind(net), {
          headersTimeoutMs: 3000,
          extraHeaders: owner ? routeAccessHeaders(route, request.path, owner.server, owner.accessToken) : undefined,
          isFallbackOrAccessScoped: route.kind === "fallback",
        });
      },
      (id, result) => {
        settingsWindow?.webContents.send("gateway:server-reachability", { id, ...result });
      },
    );
  });
  ipcMain.handle("gateway:add", async (event, form: unknown) => {
    fromSettings(event);
    try {
      const { server, token, accessToken } = readForm(form);
      const checks = await checkRoutes(server, token, accessToken);
      if (!checks.some((check) => check.ok)) return { checks, error: "Nothing was saved: none of the routes reached the host with this token." };
      const firstMac = store.list().selectedID === null;
      // A selection this account can't decrypt counts as none, so the new Mac takes over.
      const saved = store.add(server, token, { select: firstMac, accessToken });
      log(`saved a server: ${checks.map((check) => `${check.route} ${check.ok ? "ok" : "failed"}`).join("; ")}`);
      if (firstMac || pairing === null) {
        activateSelection("connected to the new server");
        // First pairing: the app replaces the pairing window.
        if (firstMac) settingsWindow?.close();
      } else if (store.list().selectedID === saved.id) {
        // The selected server's own entry changed (new token, fallback URL, or name): reconnect with it.
        activateSelection("updated the selected server");
      }
      pushSettingsState();
      return { checks, saved: true, id: saved.id, selected: store.list().selectedID === saved.id };
    } catch (error) {
      return userError(error);
    }
  });
  ipcMain.handle("gateway:update-fallback", async (event, input: unknown) => {
    fromSettings(event);
    try {
      const data = (input ?? {}) as {
        id?: unknown;
        fallbackURL?: unknown;
        cfAccessClientId?: unknown;
        cfAccessClientSecret?: unknown;
        clearAccessToken?: unknown;
      };
      const id = String(data.id ?? "");
      if (!id || id === LOCAL_HOST_ID) return { error: "Fallback remote settings only apply to paired remote hosts." };
      const fallbackURL = String(data.fallbackURL ?? "");
      const hasAccessInput = Boolean(String(data.cfAccessClientId ?? "").trim() || String(data.cfAccessClientSecret ?? "").trim());
      const accessToken = hasAccessInput
        ? validateAccessToken(String(data.cfAccessClientId ?? ""), String(data.cfAccessClientSecret ?? ""))
        : undefined;
      const updated = store.updateFallback(id, fallbackURL, {
        accessToken,
        clearAccessToken: data.clearAccessToken === true,
      });
      if (!selectedIsLocal && store.list().selectedID === updated.id) {
        activateSelection("updated fallback remote settings");
      } else {
        pushSettingsState();
      }
      return { ok: true, state: settingsState() };
    } catch (error) {
      return userError(error);
    }
  });
  ipcMain.handle("gateway:select", (event, id: unknown) => {
    fromSettings(event);
    try {
      store.select(String(id));
      activateSelection("selected a saved Mac");
      return settingsState();
    } catch (error) {
      return userError(error);
    }
  });
  ipcMain.handle("gateway:remove", async (event, id: unknown) => {
    fromSettings(event);
    try {
      if (String(id) === LOCAL_HOST_ID) return { error: "This PC's local host cannot be removed." };
      const wasSelected = !selectedIsLocal && store.list().selectedID === id;
      store.remove(String(id));
      if (wasSelected) {
        await session.fromPartition(HOST_PARTITION).clearCache();
        activateSelection("removed the selected Mac");
      }
      pushSettingsState();
      return settingsState();
    } catch (error) {
      return userError(error);
    }
  });
  ipcMain.handle("gateway:open-log", (event) => {
    fromSettings(event);
    shell.showItemInFolder(logFile());
  });
  // Settings > Tools & sign-ins: GitHub's device sign-in runs in Cantrip Home, in the main window.
  ipcMain.handle("gateway:github-sign-in", (event) => {
    fromSettings(event);
    if (!mainWindow || !pairing) return { error: "Pair a Mac on Connection first." };
    sendCommand("githubSignIn");
    mainWindow.focus();
    return { ok: true };
  });
  // Artifacts > Save As…: a Save dialog in Downloads, then the Mac's original file (or the folder's
  // zip) streamed to disk over the paired routes. The page names only an artifact ID.
  ipcMain.handle("gateway:save-artifact", async (event, input: unknown) => {
    const frame = event.senderFrame;
    if (!mainWindow || event.sender !== mainWindow.webContents || !frame || frame.parent || !isHostURL(frame.url)) {
      return { error: "Saving isn't available here." };
    }
    const request = artifactSaveRequest(input);
    if ("error" in request) return { error: request.error };
    if (!router || !pairing) return { error: "This PC isn't paired with a Mac yet." };
    const choice = await dialog.showSaveDialog(mainWindow, {
      title: request.folder ? "Save Folder as Zip" : "Save As",
      defaultPath: join(app.getPath("downloads"), request.name),
      filters: request.folder ? [{ name: "Zip archive", extensions: ["zip"] }] : undefined,
    });
    if (choice.canceled || !choice.filePath) return { canceled: true };
    const destination = choice.filePath;
    const partial = `${destination}.cantrip-download`;
    const hostRequest: HostRequest = {
      method: "GET", path: request.path, headers: { accept: "*/*", authorization: `Bearer ${pairing.token}` },
    };
    try {
      const result = await router.perform(true, (access) => downloadRoute(access, hostRequest, partial));
      updateStatus({ connected: true, route: describeRoute(router.current), message: "" });
      if (result.status < 200 || result.status >= 300) {
        discard(partial);
        return { status: result.status, error: downloadError(result) };
      }
      renameSync(partial, destination);
      return { ok: true, name: basename(destination) };
    } catch (error) {
      discard(partial);
      const message = error instanceof Error ? error.message : String(error);
      if (error instanceof LocalFileError) {
        log(`save failed: ${error.code ?? "file error"}`);
        return { error: `Couldn't save ${basename(destination)} on this PC. ${message}` };
      }
      log(`download failed: ${message}`);
      return { status: 502, error: `Couldn't download from your Mac. ${message}` };
    }
  });
  // Settings > Tools & sign-ins: only the shared MCP list and its actions, sent with the token here.
  ipcMain.handle("gateway:mcp", (event, input: unknown) => {
    fromSettings(event);
    return settingsHostRequest("/api/v1/mcp", mcpBridgeRequest(input));
  });
  // Settings > Tools & sign-ins: only the backend status and its actions (check, sign in, cancel, update).
  ipcMain.handle("gateway:backends", (event, input: unknown) => {
    fromSettings(event);
    return settingsHostRequest("/api/v1/backends", backendsBridgeRequest(input));
  });
  ipcMain.handle("gateway:hooks", (event, input: unknown) => {
    fromSettings(event);
    return settingsHostRequest("/api/v1/hooks", hooksBridgeRequest(input));
  });
  // Settings: the Mac's own settings (the manifest, changes, buttons, keep and undo). A replaced pairing
  // token is saved and kept here and never reaches the window.
  ipcMain.handle("gateway:settings", async (event, input: unknown) => {
    fromSettings(event);
    const request = settingsBridgeRequest(input);
    const device = "error" in request ? undefined : request.device;
    const reply = await settingsHostRequest(`/api/v1/settings${device ? `?device=${encodeURIComponent(device)}` : ""}`, request);
    if (reply.body === undefined) return reply;
    const { body, token } = takePairingToken(reply.body);
    return token === null ? { ...reply, body } : adoptPairingToken(token, body);
  });
}

/** Sends a checked Settings request to one fixed API path with the token; the reply carries no token. */
async function settingsHostRequest(
  path: string, request: { method: "GET" | "POST"; body?: string } | { error: string },
): Promise<{ status: number; body?: unknown; error?: string }> {
  if ("error" in request) return { status: 400, error: request.error };
  if (!router || !pairing) return { status: 503, error: "This PC isn't paired with a Mac yet." };
  try {
    const { status, body } = await sendToMac(path, request);
    const error = (body as { error?: unknown } | null)?.error;
    return status < 300 ? { status, body }
      : { status, body, error: typeof error === "string" ? error : `The Mac answered with HTTP ${status}.` };
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    updateStatus({ connected: false, message });
    return { status: 502, error: `Can't reach your Mac. ${message}` };
  }
}

/** One request to the Mac (or local Windows host) with the current token. */
async function sendToMac(path: string, request: { method: "GET" | "POST"; body?: string }): Promise<{ status: number; body: unknown }> {
  if (!router || !pairing) throw new Error("This PC isn't paired with a Mac yet.");
  const headers: Record<string, string> = { accept: "application/json", authorization: `Bearer ${pairing.token}` };
  if (selectedIsLocal && localHost) headers[LOCAL_CLIENT_KEY_HEADER] = localHost.localKey;
  if (request.body) headers["content-type"] = "application/json";
  const response = await router.request({
    method: request.method, path, headers,
    body: request.body ? Buffer.from(request.body) : undefined,
  });
  updateStatus({
    connected: true,
    route: selectedIsLocal && localHost ? `This PC (127.0.0.1:${localHost.loopbackPort})` : describeRoute(router.current),
    message: "",
  });
  let body: unknown = null;
  try { body = JSON.parse(response.body.toString("utf8")); } catch { /* not JSON */ }
  return { status: response.status, body };
}

/**
 * Settings replaced the Mac's pairing token from this PC: save the new one for this Mac (the requests that
 * follow use it), then keep the change with it before the Mac undoes it. When the Mac can't be reached with
 * it, this PC goes back to the old token, which the Mac returns to by itself within a minute.
 */
async function adoptPairingToken(token: string, body: unknown): Promise<{ status: number; body?: unknown; error?: string }> {
  const reply = (body ?? {}) as { pending?: { id?: unknown }; result?: Record<string, unknown> };
  const result = reply.result ?? {};
  const selectedID = store.list().selectedID;
  const previous = pairing;
  try {
    if (!selectedID || !previous) throw new Error("No Mac is selected.");
    store.setToken(selectedID, validateToken(token));
    pairing = { ...previous, token };
    configureRouter();
  } catch (error) {
    log("settings: couldn't save the replaced pairing token");
    const message = error instanceof Error ? error.message : String(error);
    // Not kept: the Mac goes back to the old token by itself.
    return { status: 200, body: { ...reply, pending: undefined, result: { message: `This PC couldn't save the new pairing token (${message}), so the Mac goes back to the old one within a minute.` } } };
  }
  pushSettingsState();
  const pendingID = typeof reply.pending?.id === "string" ? reply.pending.id : null;
  if (!pendingID) return { status: 200, body };
  const outcome = await keepNewToken(pendingID, {
    send: (request) => sendToMac("/api/v1/settings", request),
    sleep: (milliseconds) => new Promise((resolve) => setTimeout(resolve, milliseconds)),
    now: Date.now,
  });
  if (outcome.kept) {
    log("settings: replaced the pairing token and kept it");
    const kept = outcome.manifest && typeof outcome.manifest === "object" ? outcome.manifest : { ...reply, pending: undefined };
    return { status: 200, body: { ...kept, result } };
  }
  log(`settings: the replaced pairing token wasn't kept (${outcome.reason}); back to the previous token`);
  try { store.setToken(selectedID, previous.token); } catch { /* the token in memory still works */ }
  if (pairing?.token === token) {
    pairing = previous;
    configureRouter();
  }
  pushSettingsState();
  const message = outcome.reason === "undone"
    ? "The Mac undid the new pairing token, so this PC still uses the old one."
    : "Cantrip Gateway couldn't reach the Mac with the new pairing token, so this PC kept the old one. The Mac goes back to it within a minute.";
  return { status: 200, body: { ...reply, pending: undefined, result: { message } } };
}

// MARK: - App

function linkFrom(argv: string[]): string | undefined {
  return argv.find((value) => value.toLowerCase().startsWith(`${LINK_SCHEME}://`));
}

/**
 * Windows has no menu bar in the unified toolbar window: the page handles its shortcuts and its
 * More menu holds every command. macOS (development) gets the Mac app's Home menu.
 */
function buildMenu(): void {
  if (process.platform !== "darwin") {
    Menu.setApplicationMenu(null);
    return;
  }
  const command = (label: string, name: GatewayCommand, accelerator?: string): MenuItemConstructorOptions =>
    ({ label, accelerator, click: () => sendCommand(name) });
  const template: MenuItemConstructorOptions[] = [
    {
      role: "appMenu",
      submenu: [
        { role: "about" },
        { type: "separator" },
        { label: "Settings…", accelerator: "Cmd+,", click: () => openSettings() },
        { type: "separator" },
        { role: "hide" }, { role: "hideOthers" }, { role: "unhide" },
        { type: "separator" },
        { role: "quit" },
      ],
    },
    { role: "editMenu" },
    {
      label: "Home",
      submenu: [
        command("Chat", "chat", "Cmd+1"), command("Tasks", "tasks", "Cmd+2"), command("Artifacts", "artifacts", "Cmd+3"),
        command("Background", "background", "Cmd+B"),
        { type: "separator" },
        command("New Tab", "newTab", "Cmd+T"), command("New Message", "newMessage", "Cmd+N"),
        command("Voice Mode", "voiceMode", "Shift+Cmd+V"),
        command("Pause Agent", "togglePause", "Shift+Cmd+P"),
        { type: "separator" },
        command("Model Settings…", "modelSettings", "Cmd+;"), command("Start Fresh", "startFresh"),
        command("Toggle Terminal", "toggleTerminal", "Ctrl+`"),
        command("Usage Limits", "usage"), command("Cantrip Memory", "memory"), command("GitHub Builds", "builds"),
        command("Customize Mascot…", "mascot"),
      ],
    },
    { role: "viewMenu" },
    { role: "windowMenu" },
    {
      role: "help",
      submenu: [
        { label: "Cantrip Gateway on GitHub", click: () => void shell.openExternal(`${GATEWAY_SOURCE}/windows`) },
        { label: "Show Log File", click: () => shell.showItemInFolder(logFile()) },
      ],
    },
  ];
  Menu.setApplicationMenu(Menu.buildFromTemplate(template));
}

function createTray(): void {
  if (tray) return;
  const iconPath = join(__dirname, "../../assets/icon.png");
  const loaded = nativeImage.createFromPath(iconPath);
  const icon = loaded.isEmpty() ? nativeImage.createEmpty() : loaded.resize({ width: 16, height: 16 });
  tray = new Tray(icon);
  tray.setToolTip("Cantrip");
  tray.on("click", () => {
    if (mainWindow) {
      if (mainWindow.isMinimized()) mainWindow.restore();
      mainWindow.show();
      mainWindow.focus();
    } else {
      createMainWindow();
    }
  });
  updateTrayMenu();
}

function toggleMainWindow(): void {
  if (mainWindow && mainWindow.isVisible() && mainWindow.isFocused() && !mainWindow.isMinimized()) {
    mainWindow.hide();
    return;
  }
  if (mainWindow) {
    if (mainWindow.isMinimized()) mainWindow.restore();
    mainWindow.show();
    mainWindow.focus();
  } else {
    createMainWindow();
  }
}

function registerGlobalHotkey(): void {
  globalShortcut.unregisterAll();
  registeredHotkey = null;
  hotkeyConflict = false;
  const preferred = localHost?.configStore.current.globalHotkey ?? "Alt+Space";
  if (preferred === "Off") return;

  const candidates = preferred === "Alt+Space" ? ["Alt+Space", "Control+Space"] : ["Control+Space"];
  for (const accel of candidates) {
    try {
      if (globalShortcut.register(accel, () => toggleMainWindow())) {
        registeredHotkey = accel === "Control+Space" ? "Ctrl+Space" : accel;
        hotkeyConflict = preferred === "Alt+Space" && accel !== "Alt+Space";
        log(`hotkey: registered ${registeredHotkey}${hotkeyConflict ? " (fallback; Alt+Space was taken)" : ""}`);
        return;
      }
    } catch { /* try fallback */ }
  }
  hotkeyConflict = true;
  log(`hotkey: could not register ${preferred}`);
}

function updateTrayMenu(): void {
  if (!tray) return;
  const remoteOn = Boolean(localHost?.configStore.current.remoteAccessEnabled);
  const hostStatusLabel = localHost
    ? remoteOn
      ? `Host active · remote access on (:${localHost.loopbackPort})`
      : `Host active · local only (:${localHost.loopbackPort})`
    : "Host inactive";
  const hotkeyLabel = registeredHotkey
    ? `Shortcut: ${registeredHotkey}`
    : localHost?.configStore.current.globalHotkey === "Off"
      ? "Shortcut: Off"
      : "Shortcut unavailable";
  const items: MenuItemConstructorOptions[] = [
    {
      label: "Open Cantrip",
      click: () => {
        if (mainWindow) {
          if (mainWindow.isMinimized()) mainWindow.restore();
          mainWindow.show();
          mainWindow.focus();
        } else {
          createMainWindow();
        }
      },
    },
    { label: hostStatusLabel, enabled: false },
    { label: hotkeyLabel, enabled: false },
    ...(hotkeyConflict
      ? [{ label: "Retry Alt+Space", click: () => { registerGlobalHotkey(); updateTrayMenu(); } }]
      : []),
    { type: "separator" },
    {
      label: "Switch to This PC",
      enabled: Boolean(localHost) && !selectedIsLocal,
      click: () => {
        store.select(LOCAL_HOST_ID);
        activateSelection("tray switched to This PC");
      },
    },
    {
      label: "Copy Pairing Link",
      enabled: Boolean(localHost && remoteOn),
      click: () => {
        if (localHost) clipboard.writeText(localHost.pairingLink());
      },
    },
    { label: "Settings…", click: () => openSettings() },
    { type: "separator" },
    {
      label: "Quit Cantrip",
      click: () => {
        quitting = true;
        app.quit();
      },
    },
  ];
  tray.setContextMenu(Menu.buildFromTemplate(items));
}

function syncHostLifecycle(): void {
  if (!localHost) return;
  const cfg = localHost.configStore.current;
  if (app.isPackaged && IS_WINDOWS) {
    try {
      app.setLoginItemSettings({ openAtLogin: cfg.launchAtLogin });
    } catch { /* best effort */ }
  }
  registerGlobalHotkey();
  // If local token rotated while connected to This PC, refresh our local in-memory pairing token.
  if (selectedIsLocal && pairing && pairing.token !== localHost.token) {
    pairing = localHostPairing();
    configureRouter();
  }
  updateTrayMenu();
  pushSettingsState();
}

// CLI mode: `Cantrip.exe --cli status|pair|hooks|goal|lease|tab|config` runs without launching windows.
if (process.argv.includes("--cli")) {
  const cliArgs = process.argv.slice(process.argv.indexOf("--cli") + 1);
  void runCantripCli(cliArgs).then((code) => app.exit(code));
} else if (!app.requestSingleInstanceLock()) {
  app.quit();
} else {
  app.on("before-quit", () => {
    quitting = true;
    globalShortcut.unregisterAll();
    void localHost?.stop();
  });
  app.on("window-all-closed", () => {
    if (!localHost?.configStore.current.keepRunningInBackground || quitting) {
      app.quit();
    }
  });
  app.on("second-instance", (_event, argv) => {
    const link = linkFrom(argv);
    if (link) openSettings(link);
    else if (mainWindow) {
      if (mainWindow.isMinimized()) mainWindow.restore();
      mainWindow.show();
      mainWindow.focus();
    } else createMainWindow();
  });
  app.on("open-url", (event, url) => {
    event.preventDefault();
    if (app.isReady()) openSettings(url);
    else pendingLink = url;
  });

  app.whenReady().then(async () => {
    app.setAppUserModelId(APP_ID);
    if (app.isPackaged) app.setAsDefaultProtocolClient(LINK_SCHEME);
    nativeTheme.themeSource = "dark";
    if (earlyMigration.migratedSettings || earlyMigration.migratedHost || earlyMigration.migratedLocalState) {
      log(`migrated legacy Cantrip Gateway userData (settings=${earlyMigration.migratedSettings}, host=${earlyMigration.migratedHost}, localState=${earlyMigration.migratedLocalState})`);
    }
    store = new SettingsStore(join(app.getPath("userData"), "settings.json"), safeStorage);

    // Boot the embedded local Windows Cantrip Host so "This PC" is immediately available alongside remote Macs.
    localHost = new WindowsHostServer({
      dataDir: join(app.getPath("userData"), "host"),
      secretBox: safeStorage,
      appVersion: app.getVersion(),
      isPackaged: app.isPackaged,
      onSettingsChanged: () => syncHostLifecycle(),
      showAdoption,
      showNotice: (title, body) => new Notification({ title, body }).show(),
      onRestart: () => {
        quitting = true;
        globalShortcut.unregisterAll();
        void (localHost?.stop().catch(() => {}) ?? Promise.resolve()).finally(() => {
          app.relaunch();
          app.exit(0);
        });
      },
      onInstallUpdate: (installerPath) => {
        if (!IS_WINDOWS) return;
        quitting = true;
        globalShortcut.unregisterAll();
        void (localHost?.stop().catch(() => {}) ?? Promise.resolve()).finally(() => {
          try {
            const child = spawn(installerPath, ["/S"], { detached: true, stdio: "ignore", windowsHide: true });
            child.unref();
          } catch (err) {
            log(`maintenance: failed to launch update installer: ${err instanceof Error ? err.message : String(err)}`);
          }
          app.exit(0);
        });
      },
      log,
    });
    powerMonitor.on("suspend", () => void localHost?.leaves("sleep").catch(() => {}));
    try {
      await localHost.start();
    } catch (error) {
      log(`host: failed to start local host: ${error instanceof Error ? error.message : String(error)}`);
      localHost = null;
    }

    // Development and automated QA only (ignored in installed builds): pair from a link.
    const qaLink = process.env.CANTRIP_GATEWAY_QA_PAIR_LINK;
    if (qaLink && !app.isPackaged) {
      const parsed = parsePairingLink(qaLink);
      store.add({ name: parsed.name, url: parsed.url, directAddress: parsed.directAddress, tailscaleOnly: parsed.tailscaleOnly }, parsed.token, { select: true });
    }
    const active = loadActiveSelection();
    pairing = active.pairing;
    selectedIsLocal = active.isLocal;
    configureRouter();
    log(`start ${app.getVersion()} on ${process.platform}-${process.arch}; ${selectedIsLocal ? `local host :${localHost?.loopbackPort ?? "?"}` : pairing ? `paired, routes: ${routesFor(pairing.server).map(describeRoute).join(", ")}` : "not paired"}`);

    const hostSession = session.fromPartition(HOST_PARTITION);
    hostSession.protocol.handle(HOST_SCHEME, handleHostRequest);
    // The Gateway page may use the microphone (dictation, Voice Mode; audio only) and read the
    // clipboard (Paste Image). MCP App frames get neither. Settings may only write (Copy code).
    hostSession.setPermissionRequestHandler((contents, permission, callback, details) => {
      const topFrame = contents === mainWindow?.webContents && details.isMainFrame !== false
        && isHostURL(details.requestingUrl ?? "");
      if (permission === "media") {
        const types = (details as Electron.MediaAccessPermissionRequest).mediaTypes ?? [];
        callback(topFrame && types.length > 0 && types.every((type) => type === "audio"));
        return;
      }
      if (permission === "clipboard-read") { callback(topFrame); return; }
      // Settings › Location (off by default): the main window and Settings only, top frame. On
      // Windows, Chromium reads the Windows Location service (LocationProviderManager PlatformOnly).
      if (permission === "geolocation") {
        callback((topFrame || (contents === settingsWindow?.webContents && details.isMainFrame !== false))
          && isHostURL(details.requestingUrl ?? ""));
        return;
      }
      callback(["notifications", "clipboard-sanitized-write", "fullscreen"].includes(permission));
    });
    hostSession.setPermissionCheckHandler((contents, permission, origin) =>
      permission === "geolocation"
        ? (contents === mainWindow?.webContents || contents === settingsWindow?.webContents)
          && origin.startsWith(HOST_ORIGIN.slice(0, -1))
        : ["media", "clipboard-read", "clipboard-sanitized-write"].includes(permission)
          ? (contents === mainWindow?.webContents
            || (permission === "clipboard-sanitized-write" && contents === settingsWindow?.webContents))
            && origin.startsWith(HOST_ORIGIN.slice(0, -1))
          : ["notifications", "fullscreen"].includes(permission));
    registerIPC();
    buildMenu();
    createTray();
    syncHostLifecycle();

    const link = linkFrom(process.argv) ?? pendingLink ?? undefined;
    if (pairing) createMainWindow();
    if (!pairing || link) openSettings(link);
  });
}
