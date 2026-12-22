// The preload's `cantripGateway` object (see src/preload/gateway.ts).
export interface HostStatus {
  /** Selected pairing's opaque ID; independent of route and display name. */
  connectionID?: string;
  connected: boolean;
  /** "Direct, encrypted (203.0.113.10:55331)", "HTTPS (host)", "Fallback HTTPS (host)", or "This PC (127.0.0.1:port)". */
  route: string;
  message: string;
  server: string;
  isLocal?: boolean;
  isFallback?: boolean;
}

export interface HostSummary {
  id: string;
  name: string;
  isLocal: boolean;
  selected: boolean;
}

export type GatewayCommand =
  | "chat" | "tasks" | "artifacts" | "background" | "newTab" | "newMessage" | "voiceMode"
  | "togglePause" | "modelSettings" | "startFresh" | "usage" | "memory" | "builds" | "mascot" | "toggleTerminal"
  | "githubSignIn";

/** The outcome of Artifacts > Save As… (src/main/main.ts `gateway:save-artifact`). */
export interface ArtifactSaveResult {
  ok?: boolean;
  canceled?: boolean;
  /** The saved file's name. */
  name?: string;
  status?: number;
  error?: string;
}

interface Bridge {
  key: string;
  version: string;
  platform: string;
  server: string;
  focused: boolean;
  status: HostStatus;
  servers?: HostSummary[];
  openSettings(): void;
  switchServer?(id: string): Promise<{ ok?: boolean; error?: string; servers?: HostSummary[] }>;
  openExternal(url: string): void;
  showLog(): void;
  /** Tells an open Settings window whether the Mac serves its settings and their revision (from each tab-list poll). */
  reportSettings?(info: { supportsSettings: boolean; settingsRevision: string }): void;
  /** Absent outside the app (browser development): the page downloads the older way. */
  saveArtifact?(request: { id: string; folder: boolean; name: string }): Promise<ArtifactSaveResult>;
  /** Registers rendered Space HTML in Electron's isolated `/space-frame/<id>` route (own offline CSP). */
  registerSpaceFrame?(html: string): Promise<{ id: string; url: string }>;
  /** Frees a previously registered Space frame document from Electron main-process memory. */
  disposeSpaceFrame?(id: string): void;
  /** A Windows notification for a card that now waits for approval; clicking it opens that card. */
  notifyApproval?(notice: { id: string; title: string; body: string }): void;
  onApproval?(callback: (id: string) => void): void;
  onStatus(callback: (status: HostStatus) => void): void;
  onServers?(callback: (servers: HostSummary[]) => void): void;
  onCommand(callback: (command: GatewayCommand) => void): void;
  onActive(callback: (active: boolean) => void): void;
}

declare global {
  interface Window { cantripGateway?: Bridge }
}

const fallback: Bridge = {
  key: "", version: "dev", platform: "browser", server: "", focused: true,
  status: { connected: false, route: "", message: "", server: "" },
  openSettings() {}, openExternal(url) { window.open(url, "_blank", "noopener"); }, showLog() {},
  onStatus() {}, onCommand() {}, onActive() {},
};

export const bridge: Bridge = window.cantripGateway ?? fallback;
export const isWindows = bridge.platform === "win32";
/** Ctrl on Windows, ⌘ on macOS (development builds). */
export const primaryKeyLabel = bridge.platform === "darwin" ? "⌘" : "Ctrl+";
export function shortcut(keys: string): string {
  return bridge.platform === "darwin" ? keys.replace(/Ctrl\+/g, "⌘").replace(/Shift\+/g, "⇧") : keys;
}
