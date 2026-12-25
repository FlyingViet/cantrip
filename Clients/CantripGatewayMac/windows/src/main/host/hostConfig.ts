import { execFile } from "node:child_process";
import { createHash, randomBytes, randomUUID } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { homedir, hostname, networkInterfaces } from "node:os";
import { dirname, join } from "node:path";
import { promisify } from "node:util";
import { cleanName, normalizeURL, validateToken } from "../pairing";
import type { SecretBox } from "../store";

const execFileAsync = promisify(execFile);

export const HOST_BACKENDS = ["Claude Code", "Copilot", "Codex", "Antigravity", "Local Model"] as const;
export type HostBackendKind = (typeof HOST_BACKENDS)[number];

export interface HostUsageFallbackEntry {
  backend: HostBackendKind;
  model: string;
  effort: string;
}

export const HOTKEY_CHOICES = ["Alt+Space", "Ctrl+Space", "Off"] as const;
export type HostGlobalHotkey = (typeof HOTKEY_CHOICES)[number];

export interface HostConfig {
  hostEnabled: boolean;
  remoteAccessEnabled: boolean;
  loopbackPort: number;
  lanPort: number;
  tailscaleURL: string;
  hostName: string;
  keepRunningInBackground: boolean;
  launchAtLogin: boolean;
  globalHotkey: HostGlobalHotkey;
  backend: HostBackendKind;
  allowActions: boolean;
  defaultWorkdir: string;
  memoryDir: string;
  claudePath: string;
  claudeModel: string;
  claudeEffort: string;
  copilotPath: string;
  copilotModel: string;
  copilotEffort: string;
  copilotContextTier: string;
  codexPath: string;
  codexModel: string;
  codexEffort: string;
  agyPath: string;
  agyModel: string;
  agyEffort: string;
  localBaseURL: string;
  localModel: string;
  backendAutoUpdate: boolean;
  usageFallback: HostUsageFallbackEntry[];
}

interface StoredHostConfig {
  version: 1;
  config: HostConfig;
  /** Encrypted via SecretBox (DPAPI on Windows), base64 encoded. Never stored in plaintext. */
  pairingTokenEnc?: string;
  localAPIKeyEnc?: string;
}

/** What a cluster adds to the settings manifest. */
export interface ClusterSettingsView {
  stamp(): string | null;
  decorate(manifest: Record<string, unknown>, local: boolean): Record<string, unknown>;
}

export interface HostListenerStatus {
  loopbackPort: number;
  lanPort: number | null;
  lanAddresses: string[];
  tailscaleURL: string;
}

export interface HostSettingsPending {
  id: string;
  keys: string[];
  summary: string;
  revertsAt: string;
  previous: Partial<HostConfig> & { pairingToken?: string };
  timer: ReturnType<typeof setTimeout>;
}

export function generatePairingToken(): string {
  return randomBytes(32).toString("base64url");
}

export function defaultHostConfig(): HostConfig {
  return {
    hostEnabled: true,
    remoteAccessEnabled: false,
    loopbackPort: 8765,
    lanPort: 0,
    tailscaleURL: "",
    hostName: cleanName(hostname()) || "Windows PC",
    keepRunningInBackground: true,
    launchAtLogin: false,
    globalHotkey: "Alt+Space",
    backend: "Claude Code",
    allowActions: false,
    defaultWorkdir: homedir(),
    memoryDir: join(homedir(), "Cantrip Memory"),
    claudePath: "",
    claudeModel: "",
    claudeEffort: "",
    copilotPath: "",
    copilotModel: "",
    copilotEffort: "",
    copilotContextTier: "",
    codexPath: "",
    codexModel: "",
    codexEffort: "",
    agyPath: "",
    agyModel: "",
    agyEffort: "",
    localBaseURL: "http://127.0.0.1:11434/v1",
    localModel: "",
    backendAutoUpdate: true,
    usageFallback: [],
  };
}

/** Non-loopback IPv4 LAN addresses on this machine (skips link-local 169.254.x.x). */
export function localLANIPv4Addresses(): string[] {
  const result: string[] = [];
  const interfaces = networkInterfaces();
  for (const entries of Object.values(interfaces)) {
    for (const info of entries ?? []) {
      if (info.internal || info.family !== "IPv4") continue;
      if (info.address.startsWith("169.254.")) continue;
      if (!result.includes(info.address)) result.push(info.address);
    }
  }
  return result;
}

/** Builds a `cantripagent://pair?v=1&...` link compatible with Cantrip Agent iOS, macOS, and Windows. */
export function buildPairingLink(options: {
  token: string;
  name?: string;
  tailscaleURL?: string;
  directAddress?: string;
  tailscaleOnly?: boolean;
}): string {
  const token = validateToken(options.token);
  const params = new URLSearchParams();
  params.set("v", "1");
  const name = cleanName(options.name);
  if (name) params.set("name", name);
  params.set("token", token);
  const url = options.tailscaleURL ? normalizeURL(options.tailscaleURL) : "";
  if (url) params.set("url", url);
  const direct = (options.directAddress ?? "").trim();
  if (direct && !options.tailscaleOnly) params.set("direct", direct);
  if (options.tailscaleOnly && url) params.set("tailscaleOnly", "1");
  return `cantripagent://pair?${params.toString()}`;
}

function findTailscaleBinary(): string {
  if (process.platform === "win32") {
    const candidates = [
      join(process.env.ProgramFiles ?? "C:\\Program Files", "Tailscale", "tailscale.exe"),
      join(process.env["ProgramFiles(x86)"] ?? "C:\\Program Files (x86)", "Tailscale", "tailscale.exe"),
    ];
    for (const candidate of candidates) {
      if (existsSync(candidate)) return candidate;
    }
    return "tailscale.exe";
  }
  if (existsSync("/Applications/Tailscale.app/Contents/MacOS/Tailscale")) {
    return "/Applications/Tailscale.app/Contents/MacOS/Tailscale";
  }
  return "tailscale";
}

export async function detectTailscaleDNSName(): Promise<string | null> {
  try {
    const bin = findTailscaleBinary();
    const { stdout } = await execFileAsync(bin, ["status", "--json"], {
      windowsHide: true,
      timeout: 5_000,
      env: { ...process.env, TAILSCALE_BE_CLI: "1" },
    });
    const parsed = JSON.parse(stdout) as { Self?: { DNSName?: string } };
    const raw = parsed.Self?.DNSName?.replace(/\.+$/, "").trim();
    if (!raw || !raw.includes(".")) return null;
    return normalizeURL(`https://${raw}`);
  } catch {
    return null;
  }
}

export async function configureTailscaleServe(loopbackPort: number): Promise<{ ok: boolean; url?: string; message: string }> {
  const bin = findTailscaleBinary();
  try {
    await execFileAsync(bin, ["serve", "--bg", `http://127.0.0.1:${loopbackPort}`], {
      windowsHide: true,
      timeout: 15_000,
      env: { ...process.env, TAILSCALE_BE_CLI: "1" },
    });
    const url = await detectTailscaleDNSName();
    return {
      ok: true,
      url: url ?? undefined,
      message: url
        ? `Tailscale Serve configured: ${url} → http://127.0.0.1:${loopbackPort}`
        : `Tailscale Serve configured for http://127.0.0.1:${loopbackPort}.`,
    };
  } catch (error) {
    const detail = (error as { stderr?: string; message?: string })?.stderr?.trim()
      || (error instanceof Error ? error.message : String(error));
    return {
      ok: false,
      message: `Couldn't run tailscale serve: ${detail.slice(0, 240)}`,
    };
  }
}

export class HostConfigStore {
  private config: HostConfig;
  private pairingToken: string;
  private localAPIKey: string;
  private revisionCounter = 1;
  private revisionHash: string;
  private pending: HostSettingsPending | null = null;
  private onMutate: (() => void) | null = null;
  /** Set only while this PC is in a cluster (cluster/settings.ts): a single device's manifest and revision stay as they are. */
  private clusterView: ClusterSettingsView | null = null;

  constructor(private readonly file: string, private readonly box: SecretBox) {
    const defaults = defaultHostConfig();
    this.config = { ...defaults };
    this.pairingToken = "";
    this.localAPIKey = "";
    this.load();
    if (!this.pairingToken) {
      this.pairingToken = generatePairingToken();
      this.save();
    }
    this.revisionHash = this.computeRevision();
  }

  setOnMutate(callback: (() => void) | null): void {
    this.onMutate = callback;
  }

  get current(): HostConfig {
    return { ...this.config };
  }

  get token(): string {
    return this.pairingToken;
  }

  get apiKey(): string {
    return this.localAPIKey;
  }

  get revision(): string {
    const stamp = this.clusterView?.stamp();
    return stamp ? `${this.revisionHash}-${stamp}` : this.revisionHash;
  }

  setClusterView(view: ClusterSettingsView | null): void {
    this.clusterView = view;
  }

  get pendingChange(): HostSettingsPending | null {
    return this.pending;
  }

  private encryptSecret(value: string): string | undefined {
    if (!value) return undefined;
    if (!this.box.isEncryptionAvailable()) return undefined;
    return this.box.encryptString(value).toString("base64");
  }

  private decryptSecret(enc?: string): string {
    if (!enc || !this.box.isEncryptionAvailable()) return "";
    try {
      return this.box.decryptString(Buffer.from(enc, "base64"));
    } catch {
      return "";
    }
  }

  private load(): void {
    if (!existsSync(this.file)) return;
    try {
      const raw = JSON.parse(readFileSync(this.file, "utf8")) as Partial<StoredHostConfig>;
      if (raw.version === 1 && raw.config && typeof raw.config === "object") {
        const defaults = defaultHostConfig();
        const incoming = raw.config as Partial<HostConfig>;
        this.config = {
          ...defaults,
          ...incoming,
          backend: HOST_BACKENDS.includes(incoming.backend as HostBackendKind)
            ? (incoming.backend as HostBackendKind)
            : defaults.backend,
          loopbackPort: validPort(incoming.loopbackPort, defaults.loopbackPort, false),
          lanPort: validPort(incoming.lanPort, defaults.lanPort, true),
        };
      }
      const token = this.decryptSecret(raw.pairingTokenEnc);
      if (token) {
        try {
          this.pairingToken = validateToken(token);
        } catch {
          this.pairingToken = "";
        }
      }
      this.localAPIKey = this.decryptSecret(raw.localAPIKeyEnc);
    } catch {
      // Corrupt config starts clean while keeping the app bootable.
    }
  }

  private save(): void {
    mkdirSync(dirname(this.file), { recursive: true });
    const pairingTokenEnc = this.encryptSecret(this.pairingToken);
    const localAPIKeyEnc = this.encryptSecret(this.localAPIKey);
    const payload: StoredHostConfig = {
      version: 1,
      config: this.config,
      ...(pairingTokenEnc ? { pairingTokenEnc } : {}),
      ...(localAPIKeyEnc ? { localAPIKeyEnc } : {}),
    };
    const tmp = `${this.file}.tmp`;
    writeFileSync(tmp, JSON.stringify(payload, null, 2), { mode: 0o600 });
    renameSync(tmp, this.file);
  }

  private computeRevision(): string {
    const hash = createHash("sha256")
      .update(JSON.stringify([this.revisionCounter, this.config, Boolean(this.localAPIKey), this.pending?.id ?? ""]))
      .digest("hex")
      .slice(0, 16);
    return `win-${hash}`;
  }

  private bump(): void {
    this.revisionCounter += 1;
    this.revisionHash = this.computeRevision();
    this.save();
    this.onMutate?.();
  }

  update(partial: Partial<HostConfig>, secrets?: { localAPIKey?: string; pairingToken?: string }): void {
    this.config = { ...this.config, ...partial };
    if (secrets?.localAPIKey !== undefined) this.localAPIKey = secrets.localAPIKey;
    if (secrets?.pairingToken !== undefined) this.pairingToken = validateToken(secrets.pairingToken);
    this.bump();
  }

  /** Starts a 60-second guarded change (port or pairing token) that reverts automatically unless kept. */
  beginGuardedChange(
    keys: string[],
    summary: string,
    previous: Partial<HostConfig> & { pairingToken?: string },
    apply: () => void,
    onRevert: () => void,
    timeoutMs = 60_000,
  ): HostSettingsPending {
    this.clearPending();
    const id = randomUUID().toUpperCase();
    const revertsAt = new Date(Date.now() + timeoutMs).toISOString();
    const timer = setTimeout(() => {
      if (this.pending?.id !== id) return;
      this.revertPending(id, onRevert);
    }, timeoutMs);
    timer.unref();
    this.pending = { id, keys, summary, revertsAt, previous, timer };
    apply();
    this.bump();
    return this.pending;
  }

  /** Every pairing token that counts or may count again: a guarded change can still be undone. */
  pairingTokens(): string[] {
    const before = this.pending?.previous.pairingToken;
    return before ? [this.pairingToken, before] : [this.pairingToken];
  }

  /** For good: nothing brings an earlier token back. */
  replacePairingToken(): void {
    if (this.pending?.previous.pairingToken) this.clearPending();
    this.update({}, { pairingToken: generatePairingToken() });
  }

  keepPending(id: string): boolean {
    if (!this.pending || this.pending.id !== id) return false;
    clearTimeout(this.pending.timer);
    this.pending = null;
    this.bump();
    return true;
  }

  revertPending(id: string, onRevert?: () => void): boolean {
    if (!this.pending || this.pending.id !== id) return false;
    const prev = this.pending.previous;
    clearTimeout(this.pending.timer);
    this.pending = null;
    const { pairingToken, ...rest } = prev;
    this.config = { ...this.config, ...rest };
    if (pairingToken) this.pairingToken = pairingToken;
    this.bump();
    onRevert?.();
    return true;
  }

  clearPending(): void {
    if (!this.pending) return;
    clearTimeout(this.pending.timer);
    this.pending = null;
  }

  buildManifest(local: boolean, listener: HostListenerStatus, result?: Record<string, unknown>): Record<string, unknown> {
    const c = this.config;
    const lanIP = listener.lanAddresses[0] ?? "";
    const directAddress = listener.lanPort && lanIP ? `${lanIP}:${listener.lanPort}` : "";
    const effectiveTS = c.tailscaleURL || listener.tailscaleURL || "";

    const hostingFields: Record<string, unknown>[] = [
      {
        key: "remoteAccessEnabled",
        type: "toggle",
        label: "Allow remote connections",
        help: "Accept encrypted LAN (TLS-PSK) and Tailscale HTTPS connections from Cantrip Agent on iPhone, Mac, or another PC.",
        value: c.remoteAccessEnabled,
      },
      {
        key: "hostName",
        type: "text",
        label: "Host name",
        placeholder: "Windows PC",
        value: c.hostName,
        maxLength: 80,
      },
      {
        key: "lanPort",
        type: "port",
        label: "Encrypted LAN port",
        help: "Port for direct TLS-PSK connections on your home network (0 picks one automatically).",
        value: c.lanPort,
        min: 0,
        max: 65535,
        zeroLabel: "Automatic",
        guarded: !local,
        visibleWhen: { key: "remoteAccessEnabled", values: [true] },
      },
      {
        key: "tailscaleURL",
        type: "text",
        label: "Tailscale HTTPS URL",
        placeholder: "https://your-pc.tailnet.ts.net/",
        help: "Optional HTTPS address from `tailscale serve` for access away from home.",
        value: effectiveTS,
        maxLength: 256,
        visibleWhen: { key: "remoteAccessEnabled", values: [true] },
      },
      {
        key: "directStatus",
        type: "info",
        label: "Direct LAN address",
        value: c.remoteAccessEnabled
          ? (directAddress || (listener.lanPort ? `Listening on port ${listener.lanPort}` : "Starting listener…"))
          : "Remote access is off (loopback only for This PC).",
      },
      {
        key: "configureTailscale",
        type: "action",
        label: "Configure Tailscale Serve",
        help: `Runs \`tailscale serve --bg http://127.0.0.1:${listener.loopbackPort}\` so your PC is reachable over Tailscale HTTPS.`,
        visibleWhen: { key: "remoteAccessEnabled", values: [true] },
      },
      {
        key: "showPairingLink",
        type: "action",
        label: "Show Pairing Link & QR",
        help: "Creates a cantripagent://pair link for Cantrip Agent on iPhone/iPad or another computer.",
        readOnly: !local,
        readOnlyReason: "Open Settings on this Windows PC to view or copy its pairing link.",
        visibleWhen: { key: "remoteAccessEnabled", values: [true] },
      },
      {
        key: "rotatePairingToken",
        type: "action",
        label: "Replace Pairing Token",
        help: "Generates a new pairing token. Other devices must re-pair; a remote change reverts after 60 s unless kept.",
        destructive: true,
        guarded: !local,
        confirmation: "Replace this Windows host's pairing token? Other paired devices will lose access until re-paired.",
        visibleWhen: { key: "remoteAccessEnabled", values: [true] },
      },
    ];

    if (local) {
      hostingFields.push(
        {
          key: "keepRunningInBackground",
          type: "toggle",
          label: "Keep hosting in system tray when window closes",
          help: "Closing the window keeps this PC's Cantrip host and active agent runs alive in the system tray.",
          value: c.keepRunningInBackground,
        },
        {
          key: "launchAtLogin",
          type: "toggle",
          label: "Start Cantrip when signing in to Windows",
          value: c.launchAtLogin,
        },
        {
          key: "globalHotkey",
          type: "choice",
          label: "Quick-open global shortcut",
          help: "Opens or hides Cantrip from anywhere on Windows (falls back to Ctrl+Space if Alt+Space is taken).",
          value: c.globalHotkey,
          choices: HOTKEY_CHOICES.map((value) => ({ value, label: value })),
        },
      );
    }

    const pages: Record<string, unknown>[] = [
      {
        id: "macs",
        title: "Host & Pairing",
        sections: [
          {
            id: "windowsHost",
            title: "This Windows Host",
            footer: `Loopback API: http://127.0.0.1:${listener.loopbackPort}. Pairing tokens are encrypted with Windows DPAPI.`,
            fields: hostingFields,
          },
        ],
      },
      {
        id: "models",
        title: "Models",
        sections: [
          {
            id: "defaultBackend",
            title: "Default Backend",
            fields: [
              {
                key: "backend",
                type: "choice",
                label: "Backend",
                value: c.backend,
                choices: HOST_BACKENDS.map((value) => ({ value, label: value })),
              },
              {
                key: "allowActions",
                type: "toggle",
                label: "Act on my behalf",
                help: "Approves tool calls not blocked or asked about by Agent Policy or Cantrip Hooks.",
                value: c.allowActions,
              },
              {
                key: "defaultWorkdir",
                type: "path",
                label: "Default working folder",
                value: c.defaultWorkdir,
              },
              {
                key: "memoryDir",
                type: "path",
                label: "Cantrip Memory folder",
                help: "Read-only Markdown vault surfaced in Cantrip Memory (MEMORY.md, USER.md, notes/, sessions/).",
                readOnly: !local,
                readOnlyReason: "Memory folder path can only be changed directly on this Windows PC.",
                value: c.memoryDir,
                maxLength: 512,
              },
            ],
          },
          {
            id: "claudeSettings",
            title: "Claude Code",
            link: true,
            summary: c.claudeModel || "CLI default",
            fields: [
              { key: "claudeModel", type: "text", label: "Model", placeholder: "CLI default", value: c.claudeModel, maxLength: 120 },
              {
                key: "claudeEffort", type: "choice", label: "Effort", value: c.claudeEffort,
                choices: [
                  { value: "", label: "Default" },
                  { value: "low", label: "Low" },
                  { value: "medium", label: "Medium" },
                  { value: "high", label: "High" },
                  { value: "xhigh", label: "Extra High" },
                ],
              },
              { key: "claudePath", type: "path", label: "CLI path", placeholder: "Auto-detect on PATH", value: c.claudePath, maxLength: 512 },
            ],
          },
          {
            id: "copilotSettings",
            title: "Copilot",
            link: true,
            summary: c.copilotModel || "CLI default",
            fields: [
              { key: "copilotModel", type: "text", label: "Model", placeholder: "CLI default", value: c.copilotModel, maxLength: 120 },
              {
                key: "copilotEffort", type: "choice", label: "Effort", value: c.copilotEffort,
                choices: [
                  { value: "", label: "Default" },
                  { value: "low", label: "Low" },
                  { value: "medium", label: "Medium" },
                  { value: "high", label: "High" },
                  { value: "xhigh", label: "Extra High" },
                ],
              },
              { key: "copilotPath", type: "path", label: "CLI path", placeholder: "Auto-detect on PATH", value: c.copilotPath, maxLength: 512 },
            ],
          },
          {
            id: "codexSettings",
            title: "Codex",
            link: true,
            summary: c.codexModel || "CLI default",
            fields: [
              { key: "codexModel", type: "text", label: "Model", placeholder: "CLI default", value: c.codexModel, maxLength: 120 },
              {
                key: "codexEffort", type: "choice", label: "Effort", value: c.codexEffort,
                choices: [
                  { value: "", label: "Default" },
                  { value: "low", label: "Low" },
                  { value: "medium", label: "Medium" },
                  { value: "high", label: "High" },
                  { value: "xhigh", label: "Extra High" },
                ],
              },
              { key: "codexPath", type: "path", label: "CLI path", placeholder: "Auto-detect on PATH", value: c.codexPath, maxLength: 512 },
            ],
          },
          {
            id: "antigravitySettings",
            title: "Antigravity",
            link: true,
            summary: c.agyModel || "Auto",
            fields: [
              { key: "agyModel", type: "text", label: "Model", placeholder: "Auto", value: c.agyModel, maxLength: 120 },
              {
                key: "agyEffort", type: "choice", label: "Effort", value: c.agyEffort,
                choices: [
                  { value: "", label: "Default" },
                  { value: "low", label: "Low" },
                  { value: "medium", label: "Medium" },
                  { value: "high", label: "High" },
                  { value: "xhigh", label: "Extra High" },
                ],
              },
              { key: "agyPath", type: "path", label: "CLI path", placeholder: "Auto-detect on PATH", value: c.agyPath, maxLength: 512 },
            ],
          },
          {
            id: "localModelSettings",
            title: "Local OpenAI-Compatible Model",
            link: true,
            summary: c.localModel || c.localBaseURL || "Not configured",
            fields: [
              { key: "localBaseURL", type: "text", label: "Base URL", placeholder: "http://127.0.0.1:11434/v1", value: c.localBaseURL, maxLength: 256 },
              { key: "localModel", type: "text", label: "Model", placeholder: "qwen2.5-coder:32b", value: c.localModel, maxLength: 120 },
              { key: "localAPIKey", type: "secret", label: "API Key (optional)", isSet: Boolean(this.localAPIKey), maxLength: 512 },
            ],
          },
        ],
      },
      {
        id: "tools",
        title: "Tools & sign-ins",
        sections: [
          {
            id: "backendUpdates",
            title: "CLI Updates",
            fields: [
              {
                key: "backendAutoUpdate",
                type: "toggle",
                label: "Keep backend CLIs up to date",
                help: "Checks installed CLIs every 6 hours between 9 AM and 9 PM while idle.",
                value: c.backendAutoUpdate,
              },
            ],
          },
        ],
      },
      {
        id: "about",
        title: "About",
        sections: [
          {
            id: "hostInfo",
            title: "Cantrip Windows Host",
            fields: [
              { key: "platformInfo", type: "info", label: "Platform", value: `${process.platform} (${process.arch}) · Node ${process.versions.node}` },
              { key: "hostNameInfo", type: "info", label: "Hostname", value: c.hostName },
            ],
          },
        ],
      },
    ];

    const manifest: Record<string, unknown> = {
      version: 1,
      revision: this.revision,
      mac: c.hostName,
      local,
      pages,
    };
    if (this.pending) {
      const secondsLeft = Math.max(0, Math.ceil((Date.parse(this.pending.revertsAt) - Date.now()) / 1000));
      manifest.pending = {
        id: this.pending.id,
        keys: this.pending.keys,
        summary: this.pending.summary,
        secondsLeft,
        revertsAt: this.pending.revertsAt,
      };
    }
    if (result) manifest.result = result;
    return this.clusterView ? this.clusterView.decorate(manifest, local) : manifest;
  }

  /** The manifest without what a cluster adds. */
  plainManifest(listener: HostListenerStatus): Record<string, unknown> {
    const view = this.clusterView;
    this.clusterView = null;
    try {
      return this.buildManifest(false, listener);
    } finally {
      this.clusterView = view;
    }
  }

  /** Validates and applies `changes`, returning field errors if any key is invalid. */
  validateChanges(changes: Record<string, unknown>, local: boolean): {
    updates: Partial<HostConfig>;
    localAPIKey?: string;
    errors: Record<string, string>;
    guardedKeys: string[];
  } {
    const updates: Partial<HostConfig> = {};
    let localAPIKey: string | undefined;
    const errors: Record<string, string> = {};
    const guardedKeys: string[] = [];

    for (const [key, raw] of Object.entries(changes)) {
      switch (key) {
        case "remoteAccessEnabled":
          if (typeof raw !== "boolean") errors[key] = "Expected true or false.";
          else updates.remoteAccessEnabled = raw;
          break;
        case "keepRunningInBackground":
          if (!local) errors[key] = "Only changeable directly on this Windows PC.";
          else if (typeof raw !== "boolean") errors[key] = "Expected true or false.";
          else updates.keepRunningInBackground = raw;
          break;
        case "launchAtLogin":
          if (!local) errors[key] = "Only changeable directly on this Windows PC.";
          else if (typeof raw !== "boolean") errors[key] = "Expected true or false.";
          else updates.launchAtLogin = raw;
          break;
        case "allowActions":
          if (typeof raw !== "boolean") errors[key] = "Expected true or false.";
          else updates.allowActions = raw;
          break;
        case "backendAutoUpdate":
          if (typeof raw !== "boolean") errors[key] = "Expected true or false.";
          else updates.backendAutoUpdate = raw;
          break;
        case "backend":
          if (typeof raw !== "string" || !HOST_BACKENDS.includes(raw as HostBackendKind)) {
            errors[key] = `Choose one of: ${HOST_BACKENDS.join(", ")}.`;
          } else {
            updates.backend = raw as HostBackendKind;
          }
          break;
        case "globalHotkey":
          if (typeof raw !== "string" || !HOTKEY_CHOICES.includes(raw as HostGlobalHotkey)) {
            errors[key] = `Choose one of: ${HOTKEY_CHOICES.join(", ")}.`;
          } else {
            updates.globalHotkey = raw as HostGlobalHotkey;
          }
          break;
        case "hostName":
          if (typeof raw !== "string" || !cleanName(raw)) errors[key] = "Enter a host name (1–80 characters).";
          else updates.hostName = cleanName(raw);
          break;
        case "lanPort":
          if (typeof raw !== "number" || !Number.isInteger(raw) || (raw !== 0 && (raw < 1024 || raw > 65535))) {
            errors[key] = "Use 0 (Automatic) or a port between 1024 and 65535.";
          } else {
            updates.lanPort = raw;
            if (!local && raw !== this.config.lanPort) guardedKeys.push(key);
          }
          break;
        case "tailscaleURL":
          if (typeof raw !== "string") {
            errors[key] = "Expected a URL string.";
          } else {
            try {
              updates.tailscaleURL = raw.trim() ? normalizeURL(raw) : "";
            } catch (error) {
              errors[key] = error instanceof Error ? error.message : "Invalid HTTPS URL.";
            }
          }
          break;
        case "localBaseURL":
          if (typeof raw !== "string") {
            errors[key] = "Expected a URL string.";
          } else if (!raw.trim()) {
            updates.localBaseURL = "";
          } else {
            try {
              const parsed = new URL(raw.trim());
              if (parsed.username || parsed.password || parsed.search || parsed.hash) {
                errors[key] = "URL cannot contain credentials, query parameters, or fragments.";
              } else if (!["http:", "https:"].includes(parsed.protocol)) {
                errors[key] = "Use http:// (loopback) or https://.";
              } else if (parsed.protocol === "http:" && !["127.0.0.1", "localhost", "::1", "[::1]"].includes(parsed.hostname.toLowerCase())) {
                errors[key] = "Plain http:// is allowed only for loopback addresses; use https:// for remote hosts.";
              } else {
                updates.localBaseURL = raw.trim().replace(/\/+$/, "");
              }
            } catch {
              errors[key] = "Enter a valid URL (e.g. http://127.0.0.1:11434/v1).";
            }
          }
          break;
        case "localAPIKey":
          if (typeof raw !== "string" || raw.length > 512) errors[key] = "API key must be at most 512 characters.";
          else if (raw && !this.box.isEncryptionAvailable()) errors[key] = "OS secret encryption (DPAPI) is unavailable on this account, so API keys cannot be saved.";
          else localAPIKey = raw;
          break;
        case "memoryDir":
          if (!local) {
            errors[key] = "Memory folder path can only be changed directly on this Windows PC.";
          } else if (typeof raw !== "string" || raw.length > 512) {
            errors[key] = "Expected a folder path (at most 512 characters).";
          } else {
            updates.memoryDir = raw.trim();
          }
          break;
        case "defaultWorkdir":
        case "claudePath":
        case "claudeModel":
        case "claudeEffort":
        case "copilotPath":
        case "copilotModel":
        case "copilotEffort":
        case "copilotContextTier":
        case "codexPath":
        case "codexModel":
        case "codexEffort":
        case "agyPath":
        case "agyModel":
        case "agyEffort":
        case "localModel":
          if (typeof raw !== "string" || raw.length > 512) {
            errors[key] = "Expected text (at most 512 characters).";
          } else {
            (updates as Record<string, string>)[key] = raw.trim();
          }
          break;
        default:
          errors[key] = `Unknown setting '${key}'.`;
      }
    }

    return { updates, localAPIKey, errors, guardedKeys };
  }
  // MARK: - Usage Fallback Chain (/api/v1/usage-fallback)

  usageFallbackSnapshot(): Record<string, unknown> {
    const c = this.config;
    const entries = (c.usageFallback ?? []).map((e) => ({
      backend: e.backend,
      model: e.model,
      effort: e.effort,
      label: [e.backend, e.model, e.effort].filter(Boolean).join(" · "),
    }));
    const choices = HOST_BACKENDS
      .filter((b) => b !== c.backend)
      .map((id) => ({ id, label: id }));
    return {
      backend: entries[0]?.backend ?? "",
      backends: entries.map((e) => e.backend),
      entries,
      primary: c.backend,
      choices,
      primaryChoice: { id: c.backend, label: c.backend },
      limited: [],
      limitedModels: [],
      revision: this.revision,
    };
  }

  updateUsageFallback(body: Record<string, unknown>): { status: number; body: Record<string, unknown> } {
    if (typeof body.revision !== "string" || body.revision !== this.revision) {
      return { status: 409, body: { error: "Usage fallback changed elsewhere. Reloaded latest.", ...this.usageFallbackSnapshot() } };
    }
    if (body.resetLimits === true) {
      return { status: 200, body: this.usageFallbackSnapshot() };
    }
    let nextEntries: HostUsageFallbackEntry[] | null = null;
    if (Array.isArray(body.entries)) {
      nextEntries = [];
      for (const raw of body.entries as Array<Record<string, unknown>>) {
        const b = String(raw?.backend ?? "") as HostBackendKind;
        if (!HOST_BACKENDS.includes(b)) {
          return { status: 422, body: { error: `Unknown fallback backend '${b}'.` } };
        }
        nextEntries.push({
          backend: b,
          model: typeof raw.model === "string" ? raw.model.trim().slice(0, 128) : "",
          effort: typeof raw.effort === "string" ? raw.effort.trim().slice(0, 32) : "",
        });
      }
    } else if (Array.isArray(body.backends)) {
      nextEntries = [];
      for (const raw of body.backends) {
        const b = String(raw ?? "") as HostBackendKind;
        if (!HOST_BACKENDS.includes(b)) return { status: 422, body: { error: `Unknown fallback backend '${b}'.` } };
        nextEntries.push({ backend: b, model: "", effort: "" });
      }
    } else if (typeof body.backend === "string") {
      if (!body.backend) nextEntries = [];
      else if (HOST_BACKENDS.includes(body.backend as HostBackendKind)) {
        nextEntries = [{ backend: body.backend as HostBackendKind, model: "", effort: "" }];
      } else {
        return { status: 422, body: { error: `Unknown fallback backend '${body.backend}'.` } };
      }
    } else {
      return { status: 400, body: { error: "Provide entries, backends, backend, or resetLimits." } };
    }
    this.update({ usageFallback: nextEntries.slice(0, 8) });
    return { status: 200, body: this.usageFallbackSnapshot() };
  }
}

function validPort(value: unknown, fallback: number, allowZero: boolean): number {
  if (typeof value !== "number" || !Number.isInteger(value)) return fallback;
  if (value === 0 && allowZero) return 0;
  if (value >= 1024 && value <= 65535) return value;
  return fallback;
}
