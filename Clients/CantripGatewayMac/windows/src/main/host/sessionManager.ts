import { createHash, randomUUID, type Hash } from "node:crypto";
import { appendFileSync, existsSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { basename, join, resolve, sep } from "node:path";
import { validatePrivateLocalURL, type BackendActivityEvent, type BackendRunHandle, type BackendTurnHistory, type HostBackendRuntime, type PrivateLocalConfig, type ToolDecision } from "./backends";
import {
  CHECKPOINT_TOOL_NAME,
  CheckpointEngine,
  checkpointCarryOnPrompt,
  checkpointContinuationPrompt,
  checkpointPolicyFromEnvironment,
  checkpointRepairPrompt,
  checkpointRequestNote,
  missingCheckpointClose,
  type CheckpointSegmentRecord,
} from "./checkpointEngine";
import { ChildWorktreeCoordinator, type ChildWorktreeInfo } from "./childWorktrees";
import type { HostBackendMonitor } from "./cliDiscovery";
import { HOST_BACKENDS, type HostBackendKind, type HostConfigStore } from "./hostConfig";
import type { AgentPolicyStore, AgentRuntimePolicy, CantripHookEngine, NormalizedToolAction } from "./policyAndHooks";
import { HostRunJournal, runJournalDir } from "./runJournal";
import { HostTerminalSession } from "./terminal";
import { UNSUPPORTED_TURN_CAPABILITIES, turnCapabilities, type CheckpointDecision } from "./turnEvents";

export const HOME_SESSION_ID = "7EAE0CE5-8C8B-4652-9FD0-214867A90E5D";
export const HOME_BG_SESSION_ID = "231C484E-0E50-43E0-9ADF-4295F3AC8956";

export interface ModelSelectionState {
  model: string;
  effort: string;
  contextTier: string;
}

export interface HostMessage {
  id: string;
  role: "user" | "assistant" | "error" | "handoff" | "freshStart";
  text: string;
  thinking: string;
  activities: BackendActivityEvent[];
  runID?: string;
  threadID?: string;
  continuesRunID?: string;
  displayText?: string;
  images?: Array<{ id: string; altText?: string }>;
  replyTo?: { messageID: string; excerpt: string; author?: string; quote?: string; sourceSessionID?: string };
  promptUsage?: {
    modelCalls: number;
    inputTokens: number;
    cachedInputTokens: number;
    outputTokens: number;
    /** A turn that was checkpointed: how often, and each segment's counts (the running one last). */
    checkpoints?: number;
    segments?: CheckpointSegmentRecord[];
  };
  childResult?: HostChildResult;
}

/** What a child (and, prefixed, its parent) shows while its pre-merge gate and merge run. */
export function childChecksDetail(label = "pre-merge gate"): string {
  return `Merging · running checks (${label})`;
}

export interface HostChildResult {
  id: string;
  parentID: string;
  title: string;
  prompt: string;
  parentTitle: string;
  state: "working" | "needsInput" | "merging" | "merged" | "conflict" | "held" | "left" | "discarded" | "failed" | "done";
  statusLine: string;
  summary: string;
  replies: string[];
  files: Array<{ path: string; added: number; removed: number }>;
  added: number;
  removed: number;
  branch?: string;
  baseBranch?: string;
  repoName?: string;
  mergeCommit?: string;
  conflictFiles?: string[];
  conflictExcerpt?: string;
  note?: string;
  lastGateLabel?: string;
  lastGateDiagnostic?: string;
  autoFixTurnsUsed?: number;
  actions: string[];
}

export interface HostQueuedItem {
  id: string;
  text: string;
  displayText?: string;
  images?: Array<{ id: string; altText?: string }>;
  attachmentPaths?: string[];
  replyTo?: HostMessage["replyTo"];
}

/** What a paired phone is told while its app is closed. */
export type HostAlert =
  | { kind: "completion"; id: string; sessionID: string; title: string; summary: string }
  | { kind: "input"; id: string; sessionID: string; expiresAt: number }
  | { kind: "resolved"; id: string };

/** The start of a reply without its Markdown, short enough for an alert. */
export function alertPreview(text: string): string {
  const plain = text.replace(/```[\s\S]*?```/g, "").replace(/\[([^\]]+)\]\([^)]+\)/g, "$1").replace(/^\s{0,3}#{1,6}\s*/gm, "").replace(/[*_`]/g, "").split(/\s+/).filter(Boolean).join(" ");
  if (!plain) return "The response is ready. Open the tab for details.";
  const letters = [...plain];
  return letters.length > 220 ? `${letters.slice(0, 217).join("")}...` : plain;
}

export interface HostInputRequest {
  id: string;
  kind: "approval" | "question" | "secret" | "login" | "localAction";
  source: string;
  title: string;
  detail: string;
  choices: string[];
  allowsFreeform: boolean;
  expiresAt: number;
  scope?: string;
  askEveryTime?: boolean;
  resolve: (answer: { decision: "approve" | "deny" | "submit" | "cancel"; text?: string }) => void;
  timer: ReturnType<typeof setTimeout>;
}

export interface HostTabSection {
  id: string;
  name: string;
}

interface PersistedSessionMetadata {
  id: string;
  title: string;
  customTitle: string;
  isLocked: boolean;
  isLocalPrivate?: boolean;
  privateLocal?: PrivateLocalConfig;
  workdir: string;
  sectionID?: string | null;
  backend?: HostBackendKind | null;
  modelSettings: Partial<Record<HostBackendKind, ModelSelectionState>>;
  backendSessionIDs: Partial<Record<HostBackendKind, string>>;
  lastActivityAt?: number;
  deletedMessageIDs?: string[];
}

interface PersistedIndex {
  version: 1;
  tabOrder: string[];
  sections: HostTabSection[];
}

export interface PendingFileUpload {
  id: string;
  name: string;
  totalBytes: number;
  sha256: string;
  receivedBytes: number;
  claimed: boolean;
  filePath: string;
  hash: Hash;
}

const VALID_UPLOAD_ID = /^[0-9a-fA-F-]{8,64}$/;
const WINDOWS_RESERVED_NAMES = /^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)/i;

function sanitizeUploadName(raw: string): string | null {
  const cleaned = raw.replace(/[\u0000-\u001f\u007f]/g, "").trim();
  if (!cleaned || cleaned.length > 160) return null;
  if (cleaned.includes("/") || cleaned.includes("\\")) return null;
  if (cleaned === "." || cleaned === "..") return null;
  if (WINDOWS_RESERVED_NAMES.test(cleaned)) return null;
  const base = basename(cleaned);
  if (!base || base === "." || base === "..") return null;
  return base;
}

function nowUnix(): number {
  return Date.now() / 1000;
}

function conciseTaskSummary(raw: string): string {
  const trimmed = raw.trim();
  if (trimmed.startsWith("(Automated:")) {
    const breakIdx = trimmed.indexOf("\n\n");
    const head = breakIdx >= 0 ? trimmed.slice(0, breakIdx) : trimmed;
    let depth = 0;
    let close = -1;
    for (let i = 0; i < head.length; i++) {
      if (head[i] === "(") depth += 1;
      else if (head[i] === ")") {
        depth -= 1;
        if (depth === 0) {
          close = i;
          break;
        }
      }
    }
    if (close >= 11) {
      const inner = head.slice(11, close).trim().replace(/\.$/, "").trim();
      if (inner.startsWith("your wait ")) {
        const body = inner.slice(10).trim();
        const sep = body.indexOf(" ended:");
        const title = (sep >= 0 ? body.slice(0, sep) : body).replace(/^["\u201c\u201d\s]+|["\u201c\u201d\s]+$/g, "").trim();
        return (title ? `Automated follow-up after wait: ${title}` : "Automated follow-up after wait").slice(0, 120);
      }
      if (inner.startsWith("the step you scheduled for ")) {
        const body = inner.slice(27).trim();
        const di = body.indexOf(" is due:");
        const title = (di >= 0 ? body.slice(di + 8) : body).trim();
        return (title ? `Scheduled step: ${title}` : "Scheduled step").slice(0, 120);
      }
      if (inner) return `Automated: ${inner}`.slice(0, 120);
    }
  }
  return raw.replace(/^\(Handed off by[^\n]*\)\s*/i, "").replace(/^Goal:\s*/i, "").replace(/\s+/g, " ").trim().slice(0, 120);
}

function cleanTitle(raw: string): string {
  return raw.replace(/\s+/g, " ").trim().slice(0, 80);
}

export class HostSession {
  readonly id: string;
  readonly isCantripHome: boolean;
  readonly isCantripHomeBackground: boolean;
  readonly isLocalPrivate: boolean;
  privateLocal: PrivateLocalConfig;
  agentPolicy: AgentRuntimePolicy | null = null;
  title: string;
  customTitle: string;
  isLocked: boolean;
  workdir: string;
  sectionID: string | null;
  ownBackend: HostBackendKind | null;
  modelSettings: Partial<Record<HostBackendKind, ModelSelectionState>>;
  backendSessionIDs: Partial<Record<HostBackendKind, string>>;
  messages: HostMessage[] = [];
  queued: HostQueuedItem[] = [];
  deletedMessageIDs: string[] = [];
  lastActivityAt?: number;

  isStreaming = false;
  canResume = false;
  queuePaused = false;
  statusText?: string;
  deliveryStatus?: string;

  currentRunID?: string;
  currentRunPrompt?: string;
  currentRunBackend?: HostBackendKind;
  runningBackendKind?: HostBackendKind;
  interruptionAwaitsResume = false;
  private activeHandle: BackendRunHandle | null = null;
  private runGeneration = 0;
  parentID?: string;
  worktreeInfo?: ChildWorktreeInfo;
  /**
   * Checks running (the Mac's `TabChecksState`): Cantrip's own work for this tab outside its conversation (a child
   * tab's pre-merge gate and merge, on the child and on the parent it holds). Sent as additive `checksRunning` +
   * `checksDetail`; clients list the tab under Active with its own dot and label.
   */
  checksDetail?: string;

  setChecks(detail: string | undefined): void {
    if (this.checksDetail === detail) return;
    this.checksDetail = detail;
    this.touch(false);
  }
  private onRunSettled: ((ok: boolean, summary: string) => void) | null = null;
  private pendingInputs = new Map<string, HostInputRequest>();
  private approvedScopes = new Set<string>();
  private uploads = new Map<string, PendingFileUpload>();
  private recentClientMessageIDs = new Map<string, { messageID: string; queued: boolean }>();
  private mutationCounter = 1;
  private modelSettingsRevCounter = 1;
  readonly journal: HostRunJournal;
  readonly terminal: HostTerminalSession;

  constructor(
    meta: PersistedSessionMetadata,
    private readonly hostDataDir: string,
    private readonly configStore: HostConfigStore,
    private readonly policyStore: AgentPolicyStore,
    private readonly hookEngine: CantripHookEngine,
    private readonly backendRuntime: HostBackendRuntime,
    private readonly monitor: HostBackendMonitor,
    private readonly onChanged: () => void,
    flags: { isCantripHome?: boolean; isCantripHomeBackground?: boolean } = {},
    private readonly onAlert: (alert: HostAlert) => void = () => {},
  ) {
    this.id = meta.id;
    this.isCantripHome = Boolean(flags.isCantripHome);
    this.isCantripHomeBackground = Boolean(flags.isCantripHomeBackground);
    this.isLocalPrivate = Boolean(meta.isLocalPrivate);
    this.privateLocal = meta.privateLocal ?? {
      baseURL: configStore.current.localBaseURL || "http://127.0.0.1:11434",
      model: configStore.current.localModel || "",
      contextWindow: 8192,
      systemPrompt: "",
      api: (configStore.current.localBaseURL || "").endsWith("/v1") ? "openai" : "ollama",
    };
    this.title = meta.title || (this.isCantripHome ? "Cantrip Home" : this.isLocalPrivate ? "Private Local" : "New chat");
    this.customTitle = meta.customTitle || "";
    this.isLocked = Boolean(meta.isLocked || this.isCantripHome || this.isCantripHomeBackground);
    this.workdir = meta.workdir || configStore.current.defaultWorkdir || homedir();
    this.sectionID = meta.sectionID ?? null;
    this.ownBackend = meta.backend ?? null;
    this.modelSettings = { ...(meta.modelSettings ?? {}) };
    this.backendSessionIDs = { ...(meta.backendSessionIDs ?? {}) };
    this.lastActivityAt = meta.lastActivityAt;
    this.deletedMessageIDs = [...(meta.deletedMessageIDs ?? [])];

    this.journal = new HostRunJournal(this.id, runJournalDir(hostDataDir));
    this.terminal = new HostTerminalSession(this.workdir);
    this.loadTranscript();
    this.restoreFromJournal();
  }

  get effectiveBackend(): HostBackendKind {
    return this.ownBackend ?? this.configStore.current.backend;
  }

  get modelSettingsRevision(): string {
    return `${this.id.slice(0, 8)}-${this.modelSettingsRevCounter}-${this.configStore.revision}`;
  }

  get historyRevision(): string {
    const hash = createHash("sha256")
      .update(
        JSON.stringify([
          this.mutationCounter,
          this.title,
          this.customTitle,
          this.isLocked,
          this.sectionID,
          this.effectiveBackend,
          this.isStreaming,
          this.canResume,
          this.queuePaused,
          this.statusText ?? "",
          this.deliveryStatus ?? "",
          this.messages.length,
          this.messages[this.messages.length - 1]?.text.length ?? 0,
          this.messages[this.messages.length - 1]?.activities.length ?? 0,
          this.queued.length,
          this.pendingInputs.size,
          this.deletedMessageIDs.length,
          this.terminal.isRunning,
        ]),
      )
      .digest("hex");
    return hash;
  }

  private transcriptPath(): string {
    const dir = join(this.hostDataDir, "chats");
    mkdirSync(dir, { recursive: true, mode: 0o700 });
    return join(dir, `${this.id}.json`);
  }

  private metadataPath(): string {
    const dir = join(this.hostDataDir, "tabs");
    mkdirSync(dir, { recursive: true, mode: 0o700 });
    return join(dir, `${this.id}.json`);
  }

  private touch(persist = true): void {
    this.mutationCounter += 1;
    if (persist) {
      this.saveMetadata();
      this.saveTranscript();
    }
    this.onChanged();
  }

  saveMetadata(): void {
    const payload: PersistedSessionMetadata = {
      id: this.id,
      title: this.title,
      customTitle: this.customTitle,
      isLocked: this.isLocked,
      ...(this.isLocalPrivate ? { isLocalPrivate: true, privateLocal: this.privateLocal } : {}),
      workdir: this.workdir,
      sectionID: this.sectionID,
      backend: this.ownBackend,
      modelSettings: this.modelSettings,
      backendSessionIDs: this.backendSessionIDs,
      lastActivityAt: this.lastActivityAt,
      deletedMessageIDs: this.deletedMessageIDs.slice(-200),
    };
    const path = this.metadataPath();
    const tmp = `${path}.tmp`;
    writeFileSync(tmp, JSON.stringify(payload, null, 2), { mode: 0o600 });
    renameSync(tmp, path);
  }

  saveTranscript(): void {
    const path = this.transcriptPath();
    const tmp = `${path}.tmp`;
    writeFileSync(tmp, JSON.stringify(this.messages.slice(-200), null, 2), { mode: 0o600 });
    renameSync(tmp, path);
  }

  private loadTranscript(): void {
    const path = this.transcriptPath();
    if (!existsSync(path)) return;
    try {
      const parsed = JSON.parse(readFileSync(path, "utf8"));
      if (Array.isArray(parsed)) this.messages = parsed as HostMessage[];
    } catch {
      this.messages = [];
    }
  }

  private restoreFromJournal(): void {
    const state = this.journal.recoveryState();
    if (!state) return;
    if (state.queued.length) {
      this.queued = state.queued.map((q) => ({ id: q.id, text: q.text, replyTo: q.replyTo }));
    }
    if (!state.activeRun) return;
    const run = state.activeRun;
    this.currentRunID = run.id;
    this.currentRunPrompt = run.prompt;
    if (run.backend && HOST_BACKENDS.includes(run.backend as HostBackendKind)) {
      this.currentRunBackend = run.backend as HostBackendKind;
    }
    for (const recovered of run.messages) {
      const idx = this.messages.findIndex((m) => m.id === recovered.id);
      if (idx >= 0) {
        if (recovered.text.length > this.messages[idx].text.length) {
          this.messages[idx].text = recovered.text;
        }
        if (recovered.activities.length > this.messages[idx].activities.length) {
          this.messages[idx].activities = recovered.activities;
        }
      } else {
        this.messages.push({
          id: recovered.id,
          role: recovered.role,
          text: recovered.text,
          thinking: recovered.thinking,
          activities: recovered.activities,
          runID: run.id,
        });
      }
    }
    const notice = "Run interrupted when Cantrip exited. Tap Continue to pick up where it left off.";
    if (!this.messages.some((m) => m.runID === run.id && m.role === "error")) {
      this.messages.push({
        id: randomUUID().toUpperCase(),
        role: "error",
        text: notice,
        thinking: "",
        activities: [],
        runID: run.id,
      });
    }
    this.canResume = true;
    this.interruptionAwaitsResume = true;
  }

  /** Called when the user switches the tab's backend or the host's default backend while paused. */
  recordBackendSwitchIfPaused(nextBackend: HostBackendKind): void {
    if (this.isStreaming || !this.currentRunBackend || this.currentRunBackend === nextBackend) return;
    this.currentRunBackend = nextBackend;
    if (this.currentRunID) {
      this.journal.append({ runID: this.currentRunID, kind: "backend_switched", backend: nextBackend }, true);
    }
    this.touch();
  }

  continuableMessageIDs(): string[] {
    if (this.isStreaming) return [];
    let start = 0;
    for (let i = this.messages.length - 1; i >= 0; i--) {
      if (this.messages[i].role === "freshStart") {
        start = i + 1;
        break;
      }
    }
    const continued = new Set(this.messages.map((m) => m.continuesRunID).filter((v): v is string => Boolean(v)));
    const lastByRun = new Map<string, HostMessage>();
    const lastErrByRun = new Map<string, string>();
    for (const msg of this.messages.slice(start)) {
      if (!msg.runID || continued.has(msg.runID)) continue;
      if (msg.role === "assistant" && !msg.text && !msg.activities.length) continue;
      lastByRun.set(msg.runID, msg);
      if (msg.role === "error") lastErrByRun.set(msg.runID, msg.id);
    }
    const ids: string[] = [];
    for (const [runID, msg] of lastByRun) {
      if (runID === this.currentRunID && this.interruptionAwaitsResume) {
        if (this.canResume && lastErrByRun.has(runID)) ids.push(lastErrByRun.get(runID)!);
      } else if (msg.role === "error") {
        ids.push(msg.id);
      }
    }
    return ids;
  }

  // MARK: - Sending, Queueing, Streaming & Approvals

  sendMessage(input: {
    text: string;
    mode?: "auto" | "queue" | "interrupt" | "inject";
    images?: Array<{ data: string }>;
    fileIDs?: string[];
    inputRequestID?: string;
    replyTo?: { messageID: string; quote?: string; sourceSessionID?: string };
    location?: { latitude: number; longitude: number; timeZone?: string; label?: string };
    clientMessageID?: string;
  }): { queued: boolean; messageID?: string; deduplicated?: boolean; error?: string; status?: number } {
    const clientMsgID = typeof input.clientMessageID === "string" && input.clientMessageID.trim() ? input.clientMessageID.trim() : "";
    if (clientMsgID) {
      const prior = this.recentClientMessageIDs.get(clientMsgID);
      if (prior) {
        return { queued: prior.queued, messageID: prior.messageID, deduplicated: true };
      }
    }
    const recordClientID = (res: { queued: boolean; messageID?: string }): { queued: boolean; messageID?: string } => {
      if (clientMsgID && res.messageID) {
        this.recentClientMessageIDs.set(clientMsgID, { messageID: res.messageID, queued: res.queued });
        if (this.recentClientMessageIDs.size > 256) {
          const first = this.recentClientMessageIDs.keys().next().value;
          if (first) this.recentClientMessageIDs.delete(first);
        }
      }
      return res;
    };

    if (input.inputRequestID) {
      const answered = this.answerInput(input.inputRequestID, { decision: "submit", text: input.text });
      if ("error" in answered) return { queued: false, error: answered.error, status: answered.status };
      return { queued: false };
    }

    const text = input.text.trim();
    const attachmentPaths: string[] = [];
    const imageRefs: Array<{ id: string; altText?: string }> = [];

    if (input.images?.length) {
      const batchID = randomUUID().toUpperCase();
      const dir = join(this.hostDataDir, "attachments", this.id, batchID);
      mkdirSync(dir, { recursive: true, mode: 0o700 });
      for (let i = 0; i < Math.min(4, input.images.length); i++) {
        const raw = Buffer.from(input.images[i].data, "base64");
        if (raw.length > 2 * 1024 * 1024) return { queued: false, error: "Image exceeds 2 MiB limit.", status: 400 };
        const fileName = `image-${i + 1}.jpg`;
        const filePath = join(dir, fileName);
        writeFileSync(filePath, raw, { mode: 0o600 });
        attachmentPaths.push(filePath);
        imageRefs.push({ id: `${batchID}/${fileName}` });
      }
    }

    if (input.fileIDs?.length) {
      for (const fileID of input.fileIDs.slice(0, 5)) {
        const upload = this.uploads.get(fileID);
        if (!upload || upload.receivedBytes !== upload.totalBytes) {
          return { queued: false, error: `File upload ${fileID} is not complete.`, status: 400 };
        }
        upload.claimed = true;
        attachmentPaths.push(upload.filePath);
      }
    }

    if (!text && !attachmentPaths.length) {
      return { queued: false, error: "Message text or attachment is required.", status: 400 };
    }

    // Direct `!command` runs inside the tab's persistent PowerShell / shell session.
    if (text.startsWith("!") && text.length > 1) {
      if (this.agentPolicy && !this.agentPolicy.canAccessCodingProjects) {
        return { queued: false, error: "Shell commands are disabled for non-coding Specialist Agents.", status: 403 };
      }
      const cmd = text.slice(1).trim();
      const userMsg: HostMessage = { id: randomUUID().toUpperCase(), role: "user", text, thinking: "", activities: [] };
      const replyMsg: HostMessage = { id: randomUUID().toUpperCase(), role: "assistant", text: "", thinking: "", activities: [] };
      this.messages.push(userMsg, replyMsg);
      this.lastActivityAt = nowUnix();
      this.isStreaming = true;
      this.statusText = `Running ${cmd.slice(0, 60)}`;
      this.touch();
      const beforeEnd = this.terminal.snapshot().end;
      void this.terminal.run(cmd).then((exitCode) => {
        const snap = this.terminal.snapshot({ from: beforeEnd, epoch: this.terminal.snapshot().epoch });
        replyMsg.text = `\`\`\`\n${snap.text.trim() || `(exited with code ${exitCode})`}\n\`\`\``;
        this.isStreaming = false;
        this.statusText = undefined;
        this.lastActivityAt = nowUnix();
        this.touch();
      });
      return { queued: false, messageID: userMsg.id };
    }

    if (text === "/clear") {
      this.startFresh();
      return { queued: false };
    }

    let replyTo: HostMessage["replyTo"];
    if (input.replyTo?.messageID) {
      const ref = this.messages.find((m) => m.id === input.replyTo!.messageID);
      replyTo = {
        messageID: input.replyTo.messageID,
        excerpt: (input.replyTo.quote ?? ref?.text ?? "").slice(0, 180),
        quote: input.replyTo.quote,
        sourceSessionID: input.replyTo.sourceSessionID,
      };
    }

    let effectivePrompt = text;
    if (input.location) {
      const loc = input.location;
      const locLine = `(Context: user location ${loc.label ? `${loc.label} ` : ""}(${loc.latitude.toFixed(3)}, ${loc.longitude.toFixed(3)})${loc.timeZone ? `, tz ${loc.timeZone}` : ""}.)`;
      effectivePrompt = `${locLine}\n\n${effectivePrompt}`;
    }

    const mode = input.mode ?? "auto";
    if (this.isStreaming || this.queuePaused || this.interruptionAwaitsResume) {
      if (mode === "interrupt" && this.isStreaming) {
        this.cancelRun(true);
      } else {
        const qItem: HostQueuedItem = {
          id: randomUUID().toUpperCase(),
          text: effectivePrompt,
          displayText: text || "(attachment)",
          images: imageRefs.length ? imageRefs : undefined,
          attachmentPaths: attachmentPaths.length ? attachmentPaths : undefined,
          replyTo,
        };
        this.queued.push(qItem);
        this.journal.append({ runID: this.currentRunID ?? randomUUID().toUpperCase(), kind: "queue_added", queueItem: { id: qItem.id, text: qItem.text, replyTo } });
        this.deliveryStatus = "Queued behind the current run.";
        this.touch();
        return recordClientID({ queued: true, messageID: qItem.id });
      }
    }

    const msgID = this.startRun({
      prompt: effectivePrompt,
      displayText: text || undefined,
      images: imageRefs.length ? imageRefs : undefined,
      attachmentPaths,
      replyTo,
    });
    return recordClientID({ queued: false, messageID: msgID });
  }

  private startRun(options: {
    prompt: string;
    displayText?: string;
    images?: Array<{ id: string; altText?: string }>;
    attachmentPaths?: string[];
    replyTo?: HostMessage["replyTo"];
    isResume?: boolean;
    continuingRunID?: string;
    queueItemID?: string;
  }): string {
    const config = this.configStore.current;
    const backend = options.isResume ? (this.currentRunBackend ?? this.effectiveBackend) : this.effectiveBackend;
    const runID = options.isResume && this.currentRunID ? this.currentRunID : randomUUID().toUpperCase();

    if (!options.isResume) {
      this.currentRunID = runID;
      this.currentRunPrompt = options.prompt;
      this.currentRunBackend = backend;
      this.approvedScopes.clear();
      this.journal.append(
        {
          runID,
          kind: "turn_started",
          prompt: options.prompt,
          backend,
          workdir: this.workdir,
          queueItemID: options.queueItemID,
        },
        true,
      );
    } else {
      this.journal.append({ runID, kind: "attempt", backend, reason: "manual-resume" }, true);
    }

    this.runningBackendKind = backend;
    this.isStreaming = true;
    this.canResume = false;
    this.interruptionAwaitsResume = false;
    this.statusText = "Thinking…";
    this.deliveryStatus = undefined;
    this.lastActivityAt = nowUnix();

    if (this.title === "New chat" && !this.isCantripHome) {
      this.title = cleanTitle(options.displayText ?? options.prompt).slice(0, 34) || "New chat";
    }

    const previousTurns: BackendTurnHistory[] = this.messages
      .filter((m) => m.role === "user" || m.role === "assistant")
      .map((m) => ({ role: m.role as "user" | "assistant", text: m.text }));

    const userMsgID = randomUUID().toUpperCase();
    const userMsg: HostMessage = {
      id: userMsgID,
      role: "user",
      text: options.displayText ?? options.prompt,
      thinking: "",
      activities: [],
      runID,
      threadID: userMsgID,
      continuesRunID: options.continuingRunID,
      displayText: options.images?.length ? (options.displayText ?? options.prompt) : undefined,
      images: options.images,
      replyTo: options.replyTo,
    };
    const replyMsgID = randomUUID().toUpperCase();
    const replyMsg: HostMessage = {
      id: replyMsgID,
      role: "assistant",
      text: "",
      thinking: "",
      activities: [],
      runID,
      threadID: userMsgID,
    };
    this.messages.push(userMsg, replyMsg);
    this.journal.append({ runID, kind: "message_started", messageID: userMsgID, role: "user", text: userMsg.text, queueItemID: options.queueItemID });
    this.journal.append({ runID, kind: "message_started", messageID: replyMsgID, role: "assistant", text: "" });
    this.touch();

    const sel = this.effectiveSelection(backend);
    const policyCtx = {
      tabID: this.id,
      workdir: this.workdir,
      backend,
      tabKind: this.parentID ? ("child" as const) : this.isCantripHome ? ("home" as const) : ("regular" as const),
      allowActions: config.allowActions,
      agentPolicy: this.agentPolicy,
    };

    const checkTool = async (action: NormalizedToolAction): Promise<ToolDecision> => {
      const outcome = await this.hookEngine.evaluatePreToolUse(action, policyCtx, this.policyStore);
      if (outcome.kind === "allow") {
        return { allow: true, decidedBy: outcome.by, additionalContext: outcome.additionalContext };
      }
      if (outcome.kind === "deny") {
        this.journal.append({ runID, kind: "approval", tool: action.toolName, decision: "denied", decidedBy: outcome.by });
        return { allow: false, reason: outcome.reason, decidedBy: outcome.by };
      }
      if (!outcome.askEveryTime && this.approvedScopes.has(outcome.scope)) {
        return { allow: true, decidedBy: "Earlier approval" };
      }
      const answer = await this.requestUserApproval({
        kind: "approval",
        source: outcome.source,
        title: outcome.title,
        detail: outcome.detail,
        scope: outcome.scope,
        askEveryTime: outcome.askEveryTime,
      });
      if (answer.decision === "approve") {
        if (!outcome.askEveryTime) this.approvedScopes.add(outcome.scope);
        this.journal.append({ runID, kind: "approval", tool: action.toolName, decision: "approved", decidedBy: "User" });
        this.hookEngine.fireAsyncEvent("OnApproval", policyCtx, `${action.toolName}: approved`);
        return { allow: true, decidedBy: "User" };
      }
      this.journal.append({ runID, kind: "approval", tool: action.toolName, decision: "denied", decidedBy: "User" });
      return { allow: false, reason: "The user denied this action in Cantrip. Skip it and continue if possible.", decidedBy: "User" };
    };

    // Context checkpoints (`checkpointEngine.ts`): the turn's normalized events go to the engine,
    // and a long turn continues in a new backend session from the checkpoint the agent wrote.
    // Home, Private Local and Specialist Agent sessions keep their context, as on the Mac.
    const checkpointExempt = this.isCantripHome || this.isCantripHomeBackground || this.isLocalPrivate || Boolean(this.agentPolicy);
    const clock = () => Date.now() / 1000;
    const engine = new CheckpointEngine(
      checkpointExempt ? UNSUPPORTED_TURN_CAPABILITIES : turnCapabilities(backend),
      checkpointPolicyFromEnvironment(),
      clock(),
    );
    let handle: BackendRunHandle | null = null;

    const tabHoldsActiveLease = (): boolean => {
      try {
        const file = join(this.hostDataDir, "leases.json");
        if (!existsSync(file)) return false;
        const doc = JSON.parse(readFileSync(file, "utf8")) as { leases?: Array<{ ownerTabID?: string | null; expiresAt?: number }> };
        const now = nowUnix();
        return (doc.leases ?? []).some((lease) => lease.ownerTabID === this.id && (lease.expiresAt ?? 0) > now);
      } catch {
        return false;
      }
    };

    const noteCheckpointActivity = (activity: BackendActivityEvent) => {
      if (activity.toolName === CHECKPOINT_TOOL_NAME) return;
      const seen = engine.toolCalls;
      engine.handle({ type: "toolStarted", id: activity.id }, clock());
      const isNew = engine.toolCalls > seen;
      if (activity.state !== "running") {
        engine.handle({ type: "toolEnded", id: activity.id, state: activity.state }, clock());
        return;
      }
      if (!isNew) return;
      // A tool call that just started is the safe point: the agent reads a note after its result.
      const running = handle;
      const decisions = engine.handle(
        { type: "safePoint", pendingInput: this.pendingInputs.size > 0, deliverable: Boolean(running?.steer) },
        clock(),
      );
      for (const decision of decisions) {
        if (decision.type !== "request" || !running?.steer) continue;
        if (tabHoldsActiveLease()) {
          engine.handle({ type: "hold", why: "lease" }, clock());
          continue;
        }
        engine.handle({ type: "noteDelivery", state: "sent" }, clock());
        const generation = this.runGeneration;
        void running.steer(checkpointRequestNote(decision.reason)).then((sent) => {
          if (!sent && this.runGeneration === generation) engine.handle({ type: "noteDelivery", state: "failed" }, clock());
        });
      }
    };

    /** After a checkpoint request the turn's end is not the run's end: true when the run goes on. */
    const continueAfterCheckpoint = (decision: CheckpointDecision | undefined): boolean => {
      if (!decision || (decision.type !== "repair" && decision.type !== "carryOn" && decision.type !== "switch")) return false;
      // Closes a checkpoint fence the agent left open, so what comes next is not shown inside it.
      const ending = `${missingCheckpointClose(replyMsg.text)}\n\n`;
      replyMsg.text += ending;
      this.journal.append({ runID, kind: "output", messageID: replyMsgID, role: "assistant", text: ending });
      if (decision.type === "repair") {
        this.statusText = "Checking the checkpoint…";
        launch(checkpointRepairPrompt(decision.missing));
      } else if (decision.type === "carryOn") {
        // Never drop a context without a usable checkpoint: this run keeps its session.
        this.statusText = "Thinking…";
        launch(checkpointCarryOnPrompt(decision.why));
      } else if (tabHoldsActiveLease()) {
        // A lease taken since the request: keep the session and ask again later in the segment.
        engine.handle({ type: "hold", why: "lease" }, clock());
        this.statusText = "Thinking…";
        launch(checkpointCarryOnPrompt("lease"));
      } else {
        const checkpoint = engine.checkpointText;
        // Each turn is one CLI process, so not resuming its session is the reset.
        delete this.backendSessionIDs[backend];
        this.saveMetadata();
        engine.handle({ type: "sessionReset" }, clock());
        const segment = engine.segmentIndex;
        const marker: BackendActivityEvent = {
          id: `context-checkpoint-${runID.slice(0, 8)}-${segment}`,
          title: `Checkpoint ${segment}: continued in a fresh context`,
          toolName: CHECKPOINT_TOOL_NAME,
          state: "succeeded",
          input: decision.reason,
          output: checkpoint,
        };
        replyMsg.activities.push(marker);
        this.journal.append({ runID, kind: "tool_activity", messageID: replyMsgID, activity: marker });
        this.journal.append({ runID, kind: "context_checkpoint", backend, reason: decision.reason, segment }, true);
        this.statusText = "Continuing in a fresh context…";
        launch(checkpointContinuationPrompt(
          options.prompt, checkpoint, { workdir: this.workdir, queuedMessages: this.queued.length }, segment));
      }
      this.touch(false);
      return true;
    };

    const launch = (prompt: string, attachmentPaths?: string[]) => {
    const generation = ++this.runGeneration;
    handle = null;
    const started = this.backendRuntime.run(
      {
        tabID: this.id,
        backend,
        prompt,
        workdir: this.workdir,
        model: sel.model,
        effort: sel.effort,
        contextTier: sel.contextTier,
        allowActions: config.allowActions,
        resumeSessionID: this.backendSessionIDs[backend],
        attachmentPaths,
        previousTurns,
        config,
        localAPIKey: this.configStore.apiKey,
        hostDataDir: this.hostDataDir,
        ...(this.isLocalPrivate ? { privateLocal: this.privateLocal } : {}),
        checkTool,
      },
      (event) => {
        if (this.runGeneration !== generation) return;
        switch (event.type) {
          case "session":
            this.backendSessionIDs[backend] = event.sessionID;
            this.saveMetadata();
            break;
          case "status":
            this.statusText = event.text;
            this.touch(false);
            break;
          case "thinkingDelta":
            replyMsg.thinking += event.text;
            this.journal.append({ runID, kind: "output", messageID: replyMsgID, role: "assistant", thinking: event.text });
            this.touch(false);
            break;
          case "textDelta":
            replyMsg.text += event.text;
            this.journal.append({ runID, kind: "output", messageID: replyMsgID, role: "assistant", text: event.text });
            if (engine.wantsText) engine.handle({ type: "text", text: event.text }, clock());
            this.touch(false);
            break;
          case "activity": {
            const idx = replyMsg.activities.findIndex((a) => a.id === event.activity.id);
            if (idx >= 0) replyMsg.activities[idx] = event.activity;
            else replyMsg.activities.push(event.activity);
            this.journal.append({ runID, kind: "tool_activity", messageID: replyMsgID, activity: event.activity });
            noteCheckpointActivity(event.activity);
            this.touch(false);
            break;
          }
          case "modelCall":
            engine.handle({ ...event, type: "modelCall" }, clock());
            break;
          case "usage":
            userMsg.promptUsage = {
              modelCalls: (userMsg.promptUsage?.modelCalls ?? 0) + 1,
              inputTokens: (userMsg.promptUsage?.inputTokens ?? 0) + event.inputTokens,
              cachedInputTokens: (userMsg.promptUsage?.cachedInputTokens ?? 0) + (event.cachedInputTokens ?? 0),
              outputTokens: (userMsg.promptUsage?.outputTokens ?? 0) + event.outputTokens,
            };
            this.touch(false);
            break;
          case "done": {
            if (continueAfterCheckpoint(engine.handle({ type: "turnEnded" }, clock())[0])) break;
            this.activeHandle = null;
            this.cancelAllInputs();
            this.isStreaming = false;
            this.statusText = undefined;
            this.lastActivityAt = nowUnix();
            for (const act of replyMsg.activities) {
              if (act.state === "running") act.state = "succeeded";
            }
            const segments = engine.records(clock());
            if (segments) {
              userMsg.promptUsage = {
                ...(userMsg.promptUsage ?? { modelCalls: 0, inputTokens: 0, cachedInputTokens: 0, outputTokens: 0 }),
                checkpoints: engine.checkpoints,
                segments,
              };
            }
            this.journal.append(
              { runID, kind: "result", status: "succeeded", ...(segments ? { checkpoints: engine.checkpoints, segments } : {}) },
              true,
            );
            this.currentRunID = undefined;
            this.currentRunPrompt = undefined;
            this.currentRunBackend = undefined;
            this.runningBackendKind = undefined;
            if (!this.isLocalPrivate) {
              this.hookEngine.fireAsyncEvent("OnDone", policyCtx, replyMsg.text.slice(0, 300));
            }
            this.touch();
            this.onRunSettled?.(true, replyMsg.text);
            if (!this.queued.length) this.alert({ kind: "completion", id: runID.toUpperCase(), sessionID: this.id, title: this.customTitle || this.title, summary: alertPreview(replyMsg.text) });
            this.drainQueueIfReady();
            break;
          }
          case "failure":
            this.activeHandle = null;
            this.cancelAllInputs();
            this.isStreaming = false;
            this.statusText = undefined;
            this.lastActivityAt = nowUnix();
            for (const act of replyMsg.activities) {
              if (act.state === "running") act.state = "failed";
            }
            this.messages.push({
              id: randomUUID().toUpperCase(),
              role: "error",
              text: event.message,
              thinking: "",
              activities: [],
              runID,
              threadID: userMsgID,
            });
            this.journal.append({ runID, kind: "interruption", reason: event.message }, true);
            this.canResume = true;
            this.interruptionAwaitsResume = true;
            this.runningBackendKind = undefined;
            if (!this.isLocalPrivate) {
              this.hookEngine.fireAsyncEvent("OnFailure", policyCtx, event.message);
            }
            this.touch();
            this.onRunSettled?.(false, event.message);
            break;
        }
      },
    );
    handle = started;
    this.activeHandle = this.isStreaming && this.runGeneration === generation ? started : null;
    };
    launch(options.prompt, options.attachmentPaths);
    return userMsgID;
  }

  setOnRunSettled(cb: ((ok: boolean, summary: string) => void) | null): void {
    this.onRunSettled = cb;
  }

  getQueuedItem(promptID: string): HostQueuedItem | undefined {
    return this.queued.find((q) => q.id === promptID);
  }

  upsertChildResult(result: HostChildResult): void {
    const existing = this.messages.find((m) => m.childResult?.id === result.id);
    if (existing) {
      existing.childResult = result;
      existing.text = result.summary || result.statusLine;
    } else {
      this.messages.push({
        id: randomUUID().toUpperCase(),
        role: "assistant",
        text: result.summary || result.statusLine,
        thinking: "",
        activities: [],
        childResult: result,
      });
    }
    this.touch();
  }

  getChildResult(childID: string): HostChildResult | undefined {
    return this.messages.find((m) => m.childResult?.id === childID)?.childResult;
  }

  private requestUserApproval(spec: {
    kind: HostInputRequest["kind"];
    source: string;
    title: string;
    detail: string;
    choices?: string[];
    allowsFreeform?: boolean;
    scope?: string;
    askEveryTime?: boolean;
  }): Promise<{ decision: "approve" | "deny" | "submit" | "cancel"; text?: string }> {
    return new Promise((resolvePromise) => {
      const id = randomUUID().toUpperCase();
      const timeoutSec = 600;
      const expiresAt = nowUnix() + timeoutSec;
      const finish = (answer: { decision: "approve" | "deny" | "submit" | "cancel"; text?: string }) => {
        const entry = this.pendingInputs.get(id);
        if (!entry) return;
        clearTimeout(entry.timer);
        this.pendingInputs.delete(id);
        if (this.pendingInputs.size === 0 && this.statusText === "Waiting for your input") {
          this.statusText = "Thinking…";
        }
        this.touch(false);
        this.alert({ kind: "resolved", id });
        resolvePromise(answer);
      };
      const timer = setTimeout(() => finish({ decision: "cancel" }), timeoutSec * 1000);
      timer.unref();
      this.pendingInputs.set(id, {
        id,
        kind: spec.kind,
        source: spec.source.slice(0, 160),
        title: spec.title.slice(0, 240),
        detail: spec.detail,
        choices: spec.choices ?? [],
        allowsFreeform: spec.allowsFreeform ?? false,
        expiresAt,
        scope: spec.scope,
        askEveryTime: spec.askEveryTime,
        resolve: finish,
        timer,
      });
      this.statusText = "Waiting for your input";
      this.touch(false);
      this.alert({ kind: "input", id, sessionID: this.id, expiresAt });
    });
  }

  pendingInputSnapshots(): Record<string, unknown>[] {
    return [...this.pendingInputs.values()].map((r) => ({
      id: r.id,
      kind: r.kind,
      source: r.source,
      title: r.title,
      detail: r.detail,
      choices: r.choices,
      allowsFreeform: r.allowsFreeform,
      expiresAt: r.expiresAt,
    }));
  }

  answerInput(requestID: string, answer: { decision: string; text?: string }): { accepted: true } | { error: string; status: number } {
    const req = this.pendingInputs.get(requestID.toUpperCase()) ?? this.pendingInputs.get(requestID);
    if (!req) return { error: "That input request is no longer waiting.", status: 404 };
    if (!["approve", "deny", "submit", "cancel"].includes(answer.decision)) {
      return { error: "Decision must be approve, deny, submit, or cancel.", status: 400 };
    }
    req.resolve({ decision: answer.decision as "approve" | "deny" | "submit" | "cancel", text: answer.text });
    return { accepted: true };
  }

  /** For paired phones. A private tab and the background log raise none. */
  private alert(alert: HostAlert): void {
    if (!this.isLocalPrivate && !this.isCantripHomeBackground) this.onAlert(alert);
  }

  private cancelAllInputs(): void {
    for (const req of [...this.pendingInputs.values()]) {
      req.resolve({ decision: "cancel" });
    }
  }

  cancelRun(keepQueue = false): void {
    this.runGeneration += 1;
    const handle = this.activeHandle;
    this.activeHandle = null;
    handle?.cancel();
    this.cancelAllInputs();
    if (this.currentRunID) {
      this.journal.append({ runID: this.currentRunID, kind: "cancelled", reason: "cancelled by user" }, true);
    }
    this.isStreaming = false;
    this.statusText = undefined;
    this.runningBackendKind = undefined;
    if (!keepQueue) {
      this.queued = [];
      this.queuePaused = false;
      this.journal.append({ runID: this.currentRunID ?? randomUUID().toUpperCase(), kind: "queue_cleared" });
    }
    this.touch();
  }

  stopRun(): void {
    const hadQueue = this.queued.length > 0;
    this.cancelRun(true);
    if (hadQueue) {
      this.queuePaused = true;
      this.deliveryStatus = "Queue paused. Click Resume Queue to continue.";
      this.touch();
    }
  }

  private tabPausedReason?: string;
  private tabPausedCheckpoint = false;
  private steeredNote?: string;
  private steeredAt?: number;
  private steeredNoteID?: string;

  pauseQueue(): void {
    if (!this.queued.length) return;
    this.queuePaused = true;
    this.deliveryStatus = this.isStreaming
      ? "Queue paused. Current work continues; click Resume when ready."
      : "Queue paused. Click Resume Queue to continue.";
    this.touch();
  }

  resumeQueue(): void {
    this.queuePaused = false;
    this.tabPausedReason = undefined;
    this.tabPausedCheckpoint = false;
    this.deliveryStatus = undefined;
    this.touch();
    this.drainQueueIfReady();
  }

  /**
   * This host's backends take no user note mid-turn, so a note runs next, ahead of the queue. That
   * also keeps it out of a context checkpoint: it is never inside a session that gets replaced.
   */
  steerActiveTurn(message: string):
    | { ok: true; delivery: string; summary: string; noteID: string; status: "queued"; read: false }
    | { ok: false; status: number; error: string } {
    if (!this.isStreaming) {
      return { ok: false, status: 409, error: `“${this.title}” is idle right now.` };
    }
    const shortNote = message.slice(0, 160);
    this.steeredNote = shortNote;
    this.steeredAt = Date.now() / 1000;
    const noteID = randomUUID().toUpperCase();
    const text = `(Live steering note from Cantrip — apply at your next step without discarding progress so far): ${message}`;
    this.queued.unshift({ id: noteID, text, images: [] });
    // Saved like any queued message, and in its place, so a restart of this host keeps it.
    const runID = this.currentRunID ?? randomUUID().toUpperCase();
    this.journal.append({ runID, kind: "queue_added", queueItem: { id: noteID, text } });
    this.journal.append({ runID, kind: "queue_reordered", queueOrder: this.queued.map((q) => q.id) }, true);
    this.steeredNoteID = noteID;
    this.deliveryStatus = `Steer note queued next: ${shortNote}`;
    this.touch();
    return {
      ok: true,
      delivery: "queued_at_front",
      summary: `Queued next in “${this.title}”; not read yet. It runs when the current turn ends.`,
      noteID,
      status: "queued",
      read: false,
    };
  }

  cleanPauseTab(reason?: string): { ok: true; wasStreaming: boolean; queuedCount: number; paused: true; reason?: string } {
    const wasStreaming = this.isStreaming;
    this.steeredNote = undefined;
    this.steeredAt = undefined;
    this.tabPausedReason = reason || "Paused";
    if (wasStreaming) {
      this.tabPausedCheckpoint = true;
      this.queuePaused = true;
      this.cancelRun(true);
      this.deliveryStatus = reason
        ? `Paused cleanly (${reason}). Click Resume to continue from checkpoint.`
        : "Paused cleanly. Work is checkpointed; click Resume to continue.";
    } else {
      if (this.queued.length) this.queuePaused = true;
      this.deliveryStatus = reason ? `Paused (${reason}). Click Resume to continue.` : "Paused cleanly.";
    }
    this.touch();
    return { ok: true, wasStreaming, queuedCount: this.queued.length, paused: true, ...(reason ? { reason } : {}) };
  }

  resumePausedTab(): { ok: true; resumedTurn: boolean; resumedQueue: boolean; queuedCount: number } {
    const hadCheckpoint = this.tabPausedCheckpoint && !this.isStreaming;
    const hadPausedQueue = this.queuePaused;
    this.tabPausedCheckpoint = false;
    this.tabPausedReason = undefined;
    this.steeredNote = undefined;
    this.steeredAt = undefined;
    if (hadCheckpoint && this.canResume) {
      this.queuePaused = false;
      this.resumeInterrupted();
      this.touch();
      return { ok: true, resumedTurn: true, resumedQueue: hadPausedQueue, queuedCount: this.queued.length };
    }
    this.resumeQueue();
    return { ok: true, resumedTurn: false, resumedQueue: hadPausedQueue, queuedCount: this.queued.length };
  }

  resumeInterrupted(messageID?: string): { error?: string; status?: number } {
    if (this.isStreaming) return { error: "Wait for the current run to finish first.", status: 409 };
    if (messageID) {
      const msg = this.messages.find((m) => m.id === messageID);
      if (!msg || msg.role !== "error") return { error: "That failed run can't be continued anymore.", status: 404 };
      if (msg.runID === this.currentRunID && this.canResume && this.currentRunPrompt) {
        const prompt = `(My previous request was interrupted mid-run. Original request: "${this.currentRunPrompt.slice(0, 1000)}"\nResume from where you left off without redoing completed work.)\n\nContinue from where you left off.`;
        this.startRun({ prompt, displayText: "Continue from where you left off.", isResume: true });
        return {};
      }
      const rootPrompt = this.messages.find((m) => m.runID === msg.runID && m.role === "user")?.text;
      if (!rootPrompt) return { error: "Original request not found.", status: 404 };
      const prompt = `(Continuing an earlier failed run. Original request: "${rootPrompt.slice(0, 1000)}")\n\nContinue from where you left off.`;
      this.startRun({ prompt, displayText: "Continue from where you left off.", continuingRunID: msg.runID });
      return {};
    }
    if (!this.canResume || !this.currentRunPrompt) {
      return { error: "Nothing to resume in this tab.", status: 409 };
    }
    const prompt = `(My previous request was interrupted mid-run. Original request: "${this.currentRunPrompt.slice(0, 1000)}")\n\nContinue from where you left off.`;
    this.startRun({ prompt, displayText: "Continue from where you left off.", isResume: true });
    return {};
  }

  removeQueued(queuedID: string): boolean {
    const idx = this.queued.findIndex((q) => q.id === queuedID);
    if (idx < 0) return false;
    this.queued.splice(idx, 1);
    this.journal.append({ runID: this.currentRunID ?? randomUUID().toUpperCase(), kind: "queue_removed", queueItemID: queuedID });
    this.touch();
    return true;
  }

  editQueued(queuedID: string, text: string): { error?: string; status?: number } {
    const trimmed = text.trim();
    if (!trimmed) return { error: "Queued prompt text can't be empty.", status: 400 };
    if (trimmed.length > 16_000) return { error: "Queued prompt exceeds 16,000 characters.", status: 400 };
    const idx = this.queued.findIndex((q) => q.id === queuedID);
    if (idx < 0) return { error: "Queued message not found.", status: 409 };
    const updated: HostQueuedItem = { ...this.queued[idx], text: trimmed, displayText: trimmed };
    this.queued[idx] = updated;
    this.journal.append({
      runID: this.currentRunID ?? randomUUID().toUpperCase(),
      kind: "queue_added",
      queueItem: { id: updated.id, text: updated.text, replyTo: updated.replyTo },
    }, true);
    this.touch();
    return {};
  }

  mergeQueued(ids: string[], customText?: string): { error?: string; status?: number; mergedID?: string } {
    const unique = Array.from(new Set(ids));
    if (unique.length !== ids.length) return { error: "Duplicate queue item ID in merge request.", status: 400 };
    if (unique.length < 2) return { error: "Merging requires at least two distinct queued items.", status: 400 };
    const indexed: Array<{ index: number; item: HostQueuedItem }> = [];
    for (const id of unique) {
      const index = this.queued.findIndex((q) => q.id === id);
      if (index < 0) return { error: `Queue item ${id} is no longer queued.`, status: 409 };
      indexed.push({ index, item: this.queued[index] });
    }
    indexed.sort((a, b) => a.index - b.index);
    const ordered = indexed.map((e) => e.item);
    const mergedText = customText?.trim()
      ? customText.trim()
      : `Consolidated request (merged from ${ordered.length} queued items — address all parts in one coordinated pass):\n\n` +
        ordered.map((item, idx) => `### Part ${idx + 1}\n${item.text}`).join("\n\n");
    if (mergedText.length > 16_000) return { error: "Merged prompt exceeds 16,000 characters.", status: 400 };
    const mergedItem: HostQueuedItem = {
      ...ordered[0],
      text: mergedText,
      displayText: mergedText,
      replyTo: ordered.find((i) => i.replyTo)?.replyTo,
    };
    const targetIndex = indexed[0].index;
    this.queued[targetIndex] = mergedItem;
    for (const entry of indexed.slice(1).reverse()) {
      this.queued.splice(entry.index, 1);
    }
    const runID = this.currentRunID ?? randomUUID().toUpperCase();
    this.journal.append({
      runID,
      kind: "queue_added",
      queueItem: { id: mergedItem.id, text: mergedItem.text, replyTo: mergedItem.replyTo },
    }, true);
    for (const removed of ordered.slice(1)) {
      this.journal.append({ runID, kind: "queue_removed", queueItemID: removed.id }, true);
    }
    this.touch();
    return { mergedID: mergedItem.id };
  }

  reorderQueued(ids: string[]): { error?: string; status?: number } {
    if (!this.queued.length) return { error: "The queue is empty.", status: 409 };
    const currentIDs = this.queued.map((q) => q.id);
    if (ids.length !== currentIDs.length || new Set(ids).size !== currentIDs.length || !ids.every((id) => currentIDs.includes(id))) {
      return { error: "Queue reorder must list every currently queued item exactly once.", status: 400 };
    }
    const byID = new Map(this.queued.map((q) => [q.id, q]));
    this.queued = ids.map((id) => byID.get(id)!);
    this.journal.append({
      runID: this.currentRunID ?? randomUUID().toUpperCase(),
      kind: "queue_reordered",
      queueOrder: ids,
    }, true);
    this.touch();
    return {};
  }

  sendQueuedNow(queuedID: string): { error?: string; status?: number } {
    const idx = this.queued.findIndex((q) => q.id === queuedID);
    if (idx < 0) return { error: "Queued message not found.", status: 404 };
    const [item] = this.queued.splice(idx, 1);
    if (this.isStreaming) this.cancelRun(true);
    this.queuePaused = false;
    this.interruptionAwaitsResume = false;
    this.startRun({
      prompt: item.text,
      displayText: item.displayText,
      images: item.images,
      attachmentPaths: item.attachmentPaths,
      replyTo: item.replyTo,
      queueItemID: item.id,
    });
    return {};
  }

  private drainQueueIfReady(): void {
    if (this.isStreaming || this.queuePaused || this.interruptionAwaitsResume || !this.queued.length) return;
    const next = this.queued.shift()!;
    if (next.id === this.steeredNoteID) {
      // The note is a message of its own from here on.
      this.steeredNote = undefined;
      this.steeredAt = undefined;
      this.steeredNoteID = undefined;
    }
    this.startRun({
      prompt: next.text,
      displayText: next.displayText,
      images: next.images,
      attachmentPaths: next.attachmentPaths,
      replyTo: next.replyTo,
      queueItemID: next.id,
    });
  }

  newConversation(): void {
    this.cancelRun(false);
    this.messages = [];
    this.backendSessionIDs = {};
    this.currentRunID = undefined;
    this.currentRunPrompt = undefined;
    this.currentRunBackend = undefined;
    this.canResume = false;
    this.interruptionAwaitsResume = false;
    if (!this.isCantripHome) this.title = "New chat";
    this.journal.append({ runID: randomUUID().toUpperCase(), kind: "conversation_reset" }, true);
    this.touch();
  }

  startFresh(): void {
    if (this.isStreaming) return;
    this.backendSessionIDs = {};
    this.currentRunID = undefined;
    this.currentRunPrompt = undefined;
    this.currentRunBackend = undefined;
    this.canResume = false;
    this.interruptionAwaitsResume = false;
    this.messages.push({
      id: randomUUID().toUpperCase(),
      role: "freshStart",
      text: "Started fresh",
      thinking: "",
      activities: [],
    });
    this.touch();
  }

  deleteMessage(messageID: string): { error?: string; status?: number } {
    if (this.isStreaming) return { error: "Wait until the current run finishes before deleting messages.", status: 409 };
    const idx = this.messages.findIndex((m) => m.id === messageID);
    if (idx < 0) return { error: "Message not found.", status: 404 };
    const target = this.messages[idx];
    const idsToDrop = new Set<string>([target.id]);
    if (target.threadID) {
      for (const m of this.messages) {
        if (m.threadID === target.threadID) idsToDrop.add(m.id);
      }
    }
    this.messages = this.messages.filter((m) => !idsToDrop.has(m.id));
    for (const dropped of idsToDrop) {
      if (!this.deletedMessageIDs.includes(dropped)) this.deletedMessageIDs.push(dropped);
    }
    this.backendSessionIDs = {};
    this.touch();
    return {};
  }

  // MARK: - Model Settings

  defaultSelection(backend: HostBackendKind): ModelSelectionState {
    const c = this.configStore.current;
    switch (backend) {
      case "Claude Code": return { model: c.claudeModel, effort: c.claudeEffort, contextTier: "" };
      case "Copilot": return { model: c.copilotModel, effort: c.copilotEffort, contextTier: c.copilotContextTier };
      case "Codex": return { model: c.codexModel, effort: c.codexEffort, contextTier: "" };
      case "Antigravity": return { model: c.agyModel, effort: c.agyEffort, contextTier: "" };
      case "Local Model": return { model: c.localModel, effort: "", contextTier: "" };
    }
  }

  effectiveSelection(backend: HostBackendKind): ModelSelectionState {
    return this.modelSettings[backend] ?? this.defaultSelection(backend);
  }

  modelSettingsSnapshot(previewBackend?: string | null): Record<string, unknown> {
    const runsOn: HostBackendKind = previewBackend === "mac"
      ? this.configStore.current.backend
      : previewBackend && HOST_BACKENDS.includes(previewBackend as HostBackendKind)
        ? (previewBackend as HostBackendKind)
        : this.effectiveBackend;
    const defaults = this.defaultSelection(runsOn);
    const own = this.modelSettings[runsOn];
    const healthSnap = this.monitor.snapshot() as { backends: Array<{ id: string; state: string }> };
    const choices = this.isCantripHome
      ? []
      : HOST_BACKENDS.map((id) => {
        const cliKey = id === "Claude Code" ? "claude" : id === "Copilot" ? "copilot" : id === "Codex" ? "codex" : id === "Antigravity" ? "antigravity" : null;
        const h = cliKey ? healthSnap.backends.find((b) => b.id === cliKey) : null;
        const available = cliKey === null ? Boolean(this.configStore.current.localBaseURL) : h?.state !== "notInstalled";
        return { id, label: id, available, note: available ? null : "Not installed" };
      });
    return {
      backend: runsOn,
      ...(this.ownBackend ? { ownBackend: this.ownBackend } : {}),
      macBackend: this.configStore.current.backend,
      backends: choices,
      ...(this.isStreaming ? { backendUnavailableReason: "Wait for the current run to finish before switching backends." } : {}),
      selection: own ?? defaults,
      defaults,
      usesDefaults: !own,
      revision: this.modelSettingsRevision,
      models: this.monitor.modelsFor(runsOn),
      ...(this.isStreaming ? { unavailableReason: "Wait for the current run to finish before changing models." } : {}),
      isRefreshing: false,
    };
  }

  updateModelSettings(body: Record<string, unknown>): { status: number; body: Record<string, unknown> } {
    if (this.isLocalPrivate) {
      return { status: 400, body: { error: "Private Local tabs use Private Local settings and cannot switch to a cloud backend." } };
    }
    if (body.revision !== this.modelSettingsRevision) {
      return { status: 409, body: { error: "Model settings changed. Reload before saving." } };
    }
    if (this.isStreaming) {
      return { status: 409, body: { error: "Wait for the current run to finish first." } };
    }
    const backendSpecified = "backend" in body;
    let nextOwnBackend = this.ownBackend;
    if (backendSpecified) {
      if (this.isCantripHome) {
        return { status: 409, body: { error: "Cantrip Home follows this PC's default backend. Change it in Settings." } };
      }
      if (body.backend === null) {
        nextOwnBackend = null;
      } else if (typeof body.backend === "string" && HOST_BACKENDS.includes(body.backend as HostBackendKind)) {
        nextOwnBackend = body.backend as HostBackendKind;
      } else {
        return { status: 400, body: { error: `Unknown backend '${String(body.backend)}'.` } };
      }
    }

    const runsOn = nextOwnBackend ?? this.configStore.current.backend;
    if (body.usesDefaults === true) {
      delete this.modelSettings[runsOn];
    } else if (body.usesDefaults === false) {
      this.modelSettings[runsOn] = {
        model: String(body.model ?? "").trim(),
        effort: String(body.effort ?? "").trim(),
        contextTier: String(body.contextTier ?? "").trim(),
      };
    }

    this.ownBackend = nextOwnBackend;
    this.modelSettingsRevCounter += 1;
    this.saveMetadata();
    if (backendSpecified) {
      this.recordBackendSwitchIfPaused(runsOn);
    } else {
      this.touch(false);
    }
    return { status: 200, body: this.modelSettingsSnapshot() };
  }

  // MARK: - Uploads & Attachments

  handleFileChunk(uploadID: string, query: URLSearchParams, body: Buffer): { status: number; body: Record<string, unknown> } {
    if (!VALID_UPLOAD_ID.test(uploadID)) {
      return { status: 400, body: { error: "Invalid upload ID." } };
    }
    const offset = Number(query.get("offset") ?? "-1");
    const totalBytes = Number(query.get("totalBytes") ?? "-1");
    const name = sanitizeUploadName(query.get("name") ?? "file.bin");
    const sha256 = (query.get("sha256") ?? "").toLowerCase();
    if (!name || !Number.isInteger(offset) || offset < 0 || !Number.isInteger(totalBytes) || totalBytes < 1 || totalBytes > 100 * 1024 * 1024 || !/^[a-f0-9]{64}$/.test(sha256)) {
      return { status: 400, body: { error: "Invalid upload parameters." } };
    }
    const dir = resolve(join(this.hostDataDir, "uploads", this.id));
    mkdirSync(dir, { recursive: true, mode: 0o700 });
    let upload = this.uploads.get(uploadID);
    if (!upload) {
      if (offset !== 0) return { status: 409, body: { error: "Upload must start at offset 0." } };
      const filePath = resolve(join(dir, `${uploadID}-${name}`));
      if (!filePath.startsWith(dir + sep)) {
        return { status: 400, body: { error: "Upload path escaped session directory." } };
      }
      upload = { id: uploadID, name, totalBytes, sha256, receivedBytes: 0, claimed: false, filePath, hash: createHash("sha256") };
      writeFileSync(upload.filePath, Buffer.alloc(0), { mode: 0o600 });
      this.uploads.set(uploadID, upload);
    }
    if (offset !== upload.receivedBytes) {
      return { status: 409, body: { error: `Expected offset ${upload.receivedBytes}.` } };
    }
    if (upload.receivedBytes + body.length > upload.totalBytes) {
      return { status: 400, body: { error: "Upload exceeded totalBytes." } };
    }
    appendFileSync(upload.filePath, body, { mode: 0o600 });
    upload.hash.update(body);
    upload.receivedBytes += body.length;
    if (upload.receivedBytes === upload.totalBytes) {
      const actual = upload.hash.digest("hex");
      if (actual !== upload.sha256) {
        rmSync(upload.filePath, { force: true });
        this.uploads.delete(uploadID);
        return { status: 400, body: { error: "Uploaded file SHA-256 mismatch." } };
      }
    }
    return {
      status: 200,
      body: {
        upload: {
          totalBytes: upload.totalBytes,
          name: upload.name,
          sha256: upload.sha256,
          receivedBytes: upload.receivedBytes,
          claimed: upload.claimed,
        },
      },
    };
  }

  getUploadStatus(uploadID: string): PendingFileUpload | undefined {
    return this.uploads.get(uploadID);
  }

  readAttachment(relPath: string): Buffer | null {
    const base = resolve(join(this.hostDataDir, "attachments", this.id));
    const target = resolve(join(base, relPath));
    if (!target.startsWith(base + sep) || !existsSync(target)) return null;
    return readFileSync(target);
  }

  privateSettingsSnapshot(): Record<string, unknown> {
    return {
      revision: this.modelSettingsRevision,
      configuration: { ...this.privateLocal },
    };
  }

  updatePrivateSettings(body: Record<string, unknown>): { status: number; body: Record<string, unknown> } {
    if (!this.isLocalPrivate) return { status: 400, body: { error: "Not a Private Local session." } };
    if (typeof body.revision === "string" && body.revision !== this.modelSettingsRevision) {
      return { status: 409, body: { error: "Private Local settings changed elsewhere.", ...this.privateSettingsSnapshot() } };
    }
    const cfg = (body.configuration && typeof body.configuration === "object" ? body.configuration : body) as Record<string, unknown>;
    const nextBase = typeof cfg.baseURL === "string" ? cfg.baseURL.trim() : this.privateLocal.baseURL;
    const checked = validatePrivateLocalURL(nextBase);
    if (!checked.ok) return { status: 422, body: { error: checked.error } };
    const nextModel = typeof cfg.model === "string" ? cfg.model.trim().slice(0, 200) : this.privateLocal.model;
    const nextAPI = cfg.api === "openai" || cfg.api === "ollama" ? cfg.api : this.privateLocal.api;
    const nextCtx = typeof cfg.contextWindow === "number" && Number.isFinite(cfg.contextWindow)
      ? Math.max(1024, Math.min(262_144, Math.round(cfg.contextWindow)))
      : this.privateLocal.contextWindow;
    const nextSys = typeof cfg.systemPrompt === "string" ? cfg.systemPrompt.slice(0, 8000) : this.privateLocal.systemPrompt;

    this.privateLocal = { baseURL: checked.url, model: nextModel, contextWindow: nextCtx, systemPrompt: nextSys, api: nextAPI };
    this.modelSettingsRevCounter += 1;
    this.saveMetadata();
    this.touch(false);
    return { status: 200, body: this.privateSettingsSnapshot() };
  }

  // MARK: - Snapshots

  summary(): Record<string, unknown> {
    const lastReply = [...this.messages].reverse().find((m) => m.role === "assistant" && m.text.trim());
    const preview = !this.isStreaming && !this.isCantripHome && lastReply
      ? lastReply.text.replace(/\s+/g, " ").trim().slice(0, 140)
      : undefined;
    const continuable = this.continuableMessageIDs();
    return {
      id: this.id,
      title: this.title,
      customTitle: this.customTitle,
      isLocked: this.isLocked,
      isLocalPrivate: this.isLocalPrivate,
      isCantripHome: this.isCantripHome,
      isCantripHomeBackground: this.isCantripHomeBackground,
      workdir: this.workdir,
      isStreaming: this.isStreaming,
      canResume: this.canResume,
      councilMode: false,
      queuedCount: this.queued.length,
      queuePaused: this.queuePaused,
      ...(this.statusText ? { status: this.statusText } : {}),
      ...(this.deliveryStatus ? { deliveryStatus: this.deliveryStatus } : {}),
      ...(this.interruptionAwaitsResume ? { queueHeldByFailedRun: true } : {}),
      ...((this.isStreaming || this.interruptionAwaitsResume) && this.currentRunPrompt
        ? { currentTaskSummary: conciseTaskSummary(this.currentRunPrompt) }
        : {}),
      pendingInputCount: this.pendingInputs.size,
      pendingInputs: this.pendingInputSnapshots(),
      modelSettingsRevision: this.modelSettingsRevision,
      backend: this.isLocalPrivate ? "Private Local" : this.effectiveBackend,
      hasOwnBackend: this.ownBackend !== null,
      historyRevision: this.historyRevision,
      ...(this.lastActivityAt ? { lastActivityAt: this.lastActivityAt } : {}),
      ...(preview ? { preview } : {}),
      ...(this.sectionID ? { sectionID: this.sectionID } : {}),
      ...(this.parentID ? { parentID: this.parentID } : {}),
      ...(this.checksDetail ? { checksRunning: true, checksDetail: this.checksDetail } : {}),
      ...(this.worktreeInfo ? {
        child: {
          parentID: this.parentID ?? "",
          parentTitle: "Parent tab",
          branch: this.worktreeInfo.branch,
          baseBranch: this.worktreeInfo.baseBranch,
          repoName: this.worktreeInfo.repoName,
          state: this.isStreaming ? "working" : "done",
          statusLine: this.isStreaming ? "Working in worktree…" : "Finished",
        },
      } : {}),
      supportsPrivateLocalSettings: this.isLocalPrivate,
      supportsInputRequests: true,
      supportsChatInputReplies: true,
      supportsTabMetadata: !this.isCantripHome && !this.isCantripHomeBackground,
      supportsTabReordering: !this.isCantripHome && !this.isCantripHomeBackground,
      supportsTabSections: !this.isCantripHome && !this.isCantripHomeBackground,
      supportsModelSettings: !this.isCantripHomeBackground,
      supportsImageAttachments: true,
      supportsVideoAttachments: false,
      supportsFileAttachments: true,
      supportsMixedAttachments: true,
      supportsAutoDelivery: true,
      supportsQueuePause: true,
      supportsQueuePauseControl: true,
      supportsQueueRemoval: true,
      supportsQueueSendNow: true,
      supportsQueueEdit: true,
      supportsQueueMerge: true,
      supportsQueueReorder: true,
      supportsTabSteering: true,
      supportsCleanPause: true,
      tabPaused: Boolean(this.tabPausedCheckpoint || this.tabPausedReason || (this.queuePaused && this.queued.length > 0)),
      ...(this.tabPausedReason ? { tabPausedReason: this.tabPausedReason } : {}),
      ...(this.steeredNote ? { steeredNote: this.steeredNote, steeredAt: this.steeredAt } : {}),
      supportsPagedHistory: true,
      supportsStartFresh: !this.isCantripHome && !this.isCantripHomeBackground,
      supportsContinueFromMessage: true,
      ...(continuable.length ? { continuableMessageIDs: continuable } : {}),
      supportsDeleteMessage: true,
      ...(this.deletedMessageIDs.length ? { deletedMessageIDs: this.deletedMessageIDs } : {}),
      supportsTerminal: !this.agentPolicy || this.agentPolicy.canAccessCodingProjects,
      terminalBusy: this.terminal.isRunning,
      supportsBackendCommands: !this.isLocalPrivate,
      supportsChildTabs: !this.isCantripHome && !this.isCantripHomeBackground && !this.parentID && !this.isLocalPrivate && !this.agentPolicy,
      supportsMessageReplies: true,
      supportsClientLocation: true,
      ...(this.isCantripHome ? { supportsBackgroundRuns: true, backgroundActiveCount: 0, backgroundInputCount: 0 } : {}),
    };
  }

  detail(options: { before?: string; recentExchanges?: number } = {}): Record<string, unknown> {
    let slice = this.messages;
    if (options.before) {
      const idx = slice.findIndex((m) => m.id === options.before);
      if (idx >= 0) slice = slice.slice(Math.max(0, idx - 30), idx);
    } else if (options.recentExchanges && options.recentExchanges > 0) {
      let count = 0;
      let startIdx = 0;
      for (let i = slice.length - 1; i >= 0; i--) {
        if (slice[i].role === "user") {
          count += 1;
          if (count >= options.recentExchanges) {
            startIdx = i;
            break;
          }
        }
      }
      slice = slice.slice(startIdx);
    }

    const firstOverall = this.messages[0]?.id ?? "empty";
    const hasOlderMessages = slice.length > 0 && slice[0].id !== firstOverall;
    const firstSliceIdx = slice.length > 0 ? this.messages.findIndex((m) => m.id === slice[0].id) : -1;
    const previousMessageID = firstSliceIdx > 0 ? this.messages[firstSliceIdx - 1].id : undefined;

    return {
      ...this.summary(),
      messages: slice.map((m) => ({
        id: m.id,
        role: m.role,
        text: m.text,
        thinking: m.thinking,
        activities: m.activities,
        isLocalPrivate: this.isLocalPrivate,
        ...(m.threadID ? { threadID: m.threadID } : {}),
        ...(m.displayText ? { displayText: m.displayText } : {}),
        ...(m.images?.length ? { images: m.images } : {}),
        ...(m.replyTo ? { replyTo: m.replyTo } : {}),
        ...(m.promptUsage ? { promptUsage: m.promptUsage } : {}),
        ...(m.childResult ? { childResult: m.childResult } : {}),
      })),
      queued: this.queued.map((q) => {
        const deps = q.text
          .split(/\n\n/)
          .map((p) => p.trim())
          .filter((p) => p.startsWith("Depends on:"))
          .map((p) => p.slice("Depends on:".length).trim())
          .filter(Boolean);
        const mergedMatch = q.text.match(/merged from (\d+) queued items/);
        const mergedCount = mergedMatch ? Number(mergedMatch[1]) : undefined;
        return {
          id: q.id,
          text: q.text,
          displayText: q.displayText ?? q.text,
          images: q.images ?? [],
          ...(deps.length ? { dependsOn: deps } : {}),
          ...(mergedCount && mergedCount >= 2 ? { mergedCount } : {}),
        };
      }),
      historyStartID: firstOverall,
      hasOlderMessages,
      ...(previousMessageID ? { previousMessageID } : {}),
    };
  }

  dispose(): void {
    this.cancelRun(true);
    this.terminal.dispose();
  }
}

export class HostSessionManager {
  readonly homeSession: HostSession;
  readonly homeBackgroundSession: HostSession;
  readonly worktrees: ChildWorktreeCoordinator;
  private tabs: HostSession[] = [];
  private sections: HostTabSection[] = [];
  private readonly agentSessions = new Map<string, HostSession>();
  private readonly archivedChildren = new Map<string, { parentID: string; session: HostSession }>();
  private readonly indexPath: string;
  private onChange: (() => void) | null = null;
  private onAlert: ((alert: HostAlert) => void) | null = null;

  constructor(
    private readonly hostDataDir: string,
    private readonly configStore: HostConfigStore,
    private readonly policyStore: AgentPolicyStore,
    private readonly hookEngine: CantripHookEngine,
    private readonly backendRuntime: HostBackendRuntime,
    private readonly monitor: HostBackendMonitor,
  ) {
    mkdirSync(hostDataDir, { recursive: true, mode: 0o700 });
    this.worktrees = new ChildWorktreeCoordinator(hostDataDir);
    this.indexPath = join(hostDataDir, "sessions-index.json");
    this.homeSession = this.createOrLoadSession(HOME_SESSION_ID, { isCantripHome: true });
    this.homeBackgroundSession = this.createOrLoadSession(HOME_BG_SESSION_ID, { isCantripHomeBackground: true });
    this.loadIndex();
    if (this.tabs.length === 0) {
      this.createTab();
    }
  }

  setOnAlert(cb: (alert: HostAlert) => void): void {
    this.onAlert = cb;
  }

  setOnChange(cb: (() => void) | null): void {
    this.onChange = cb;
  }

  private createOrLoadSession(
    id: string,
    flags: { isCantripHome?: boolean; isCantripHomeBackground?: boolean; isLocalPrivate?: boolean; workdir?: string; sectionID?: string | null; title?: string } = {},
  ): HostSession {
    const metaFile = join(this.hostDataDir, "tabs", `${id}.json`);
    let meta: PersistedSessionMetadata = {
      id,
      title: flags.title ?? (flags.isCantripHome ? "Cantrip Home" : flags.isCantripHomeBackground ? "Background Log" : flags.isLocalPrivate ? "Private Local" : "New chat"),
      customTitle: "",
      isLocked: Boolean(flags.isCantripHome || flags.isCantripHomeBackground),
      ...(flags.isLocalPrivate ? { isLocalPrivate: true } : {}),
      workdir: flags.workdir || this.configStore.current.defaultWorkdir || homedir(),
      sectionID: flags.sectionID ?? null,
      backend: null,
      modelSettings: {},
      backendSessionIDs: {},
    };
    if (existsSync(metaFile)) {
      try {
        const parsed = JSON.parse(readFileSync(metaFile, "utf8")) as Partial<PersistedSessionMetadata>;
        meta = { ...meta, ...parsed, id };
      } catch { /* fallback to defaults */ }
    }
    if (typeof flags.isLocalPrivate === "boolean") meta.isLocalPrivate = flags.isLocalPrivate;
    if (flags.workdir) meta.workdir = flags.workdir;
    return new HostSession(
      meta,
      this.hostDataDir,
      this.configStore,
      this.policyStore,
      this.hookEngine,
      this.backendRuntime,
      this.monitor,
      () => this.onChange?.(),
      flags,
      (alert) => this.onAlert?.(alert),
    );
  }

  private loadIndex(): void {
    if (!existsSync(this.indexPath)) return;
    try {
      const parsed = JSON.parse(readFileSync(this.indexPath, "utf8")) as Partial<PersistedIndex>;
      if (Array.isArray(parsed.sections)) this.sections = parsed.sections;
      if (Array.isArray(parsed.tabOrder)) {
        for (const id of parsed.tabOrder) {
          if (id === HOME_SESSION_ID || id === HOME_BG_SESSION_ID) continue;
          this.tabs.push(this.createOrLoadSession(id));
        }
      }
    } catch {
      this.tabs = [];
      this.sections = [];
    }
  }

  private saveIndex(): void {
    const payload: PersistedIndex = {
      version: 1,
      tabOrder: this.tabs.map((t) => t.id),
      sections: this.sections,
    };
    const tmp = `${this.indexPath}.tmp`;
    writeFileSync(tmp, JSON.stringify(payload, null, 2), { mode: 0o600 });
    renameSync(tmp, this.indexPath);
    this.onChange?.();
  }

  /** Propagates a host default backend change to paused sessions following the host default. */
  notifyDefaultBackendChanged(nextBackend: HostBackendKind): void {
    for (const s of [this.homeSession, ...this.tabs]) {
      if (s.ownBackend === null) s.recordBackendSwitchIfPaused(nextBackend);
    }
  }

  get allTabs(): HostSession[] {
    return [...this.tabs];
  }

  get allSections(): HostTabSection[] {
    return [...this.sections];
  }

  /** Ensures/reconciles a dedicated persistent chat session for a Specialist Agent (not shown in ordinary project tabs). */
  ensureAgentSession(
    sessionID: string,
    title: string,
    isLocalPrivate = false,
    policy?: AgentRuntimePolicy | null,
  ): HostSession {
    const upper = sessionID.toUpperCase();
    const scratchDir = policy && !policy.canAccessCodingProjects
      ? join(this.hostDataDir, "agent-scratch", policy.agentID)
      : undefined;
    if (scratchDir) mkdirSync(scratchDir, { recursive: true, mode: 0o700 });

    const existing = this.agentSessions.get(upper);
    if (existing) {
      if (existing.isLocalPrivate !== isLocalPrivate) {
        existing.dispose();
        this.agentSessions.delete(upper);
      } else {
        if (title && existing.title !== title) existing.title = title;
        existing.agentPolicy = policy ?? null;
        if (scratchDir && existing.workdir !== scratchDir) {
          existing.workdir = scratchDir;
          existing.terminal.setWorkdir(scratchDir);
        }
        existing.saveMetadata();
        return existing;
      }
    }
    const created = this.createOrLoadSession(upper, {
      title: title || "Specialist Agent",
      isLocalPrivate,
      workdir: scratchDir,
    });
    created.agentPolicy = policy ?? null;
    created.saveMetadata();
    this.agentSessions.set(upper, created);
    return created;
  }

  /** Disposes and evicts a deleted Specialist Agent's session so no background runs/terminals linger. */
  disposeAgentSession(sessionID: string): void {
    const upper = sessionID.toUpperCase();
    const existing = this.agentSessions.get(upper);
    if (!existing) return;
    existing.dispose();
    this.agentSessions.delete(upper);
  }

  getSession(id: string): HostSession | null {
    const upper = id.toUpperCase();
    if (upper === HOME_SESSION_ID) return this.homeSession;
    if (upper === HOME_BG_SESSION_ID) return this.homeBackgroundSession;
    const agent = this.agentSessions.get(upper);
    if (agent) return agent;
    return this.tabs.find((t) => t.id.toUpperCase() === upper) ?? null;
  }

  createTab(options: { sectionID?: string | null; workdir?: string; title?: string; isLocalPrivate?: boolean } = {}): HostSession {
    const id = randomUUID().toUpperCase();
    const session = this.createOrLoadSession(id, {
      sectionID: options.sectionID ?? null,
      workdir: options.workdir,
      title: options.title,
      isLocalPrivate: options.isLocalPrivate,
    });
    session.saveMetadata();
    this.tabs.push(session);
    this.saveIndex();
    return session;
  }

  closeTab(id: string): { error?: string; status?: number } {
    const idx = this.tabs.findIndex((t) => t.id.toUpperCase() === id.toUpperCase());
    if (idx < 0) return { error: "Session not found.", status: 404 };
    const tab = this.tabs[idx];
    if (tab.isLocked) return { error: "Unlock this tab before closing it.", status: 409 };
    if (tab.isStreaming) return { error: "Wait for this tab's run to finish before closing it.", status: 409 };
    if (tab.worktreeInfo && !this.archivedChildren.has(tab.id)) {
      const wt = tab.worktreeInfo;
      tab.worktreeInfo = undefined;
      void this.worktrees.cleanupWorktree(wt, true);
    }
    tab.dispose();
    this.tabs.splice(idx, 1);
    if (this.tabs.length === 0) this.createTab();
    else this.saveIndex();
    return {};
  }

  moveTab(id: string, targetID: string, placement: "before" | "after"): { error?: string; status?: number } {
    const fromIdx = this.tabs.findIndex((t) => t.id.toUpperCase() === id.toUpperCase());
    const targetIdx = this.tabs.findIndex((t) => t.id.toUpperCase() === targetID.toUpperCase());
    if (fromIdx < 0 || targetIdx < 0) return { error: "Tab not found.", status: 404 };
    if (fromIdx === targetIdx) return {};
    const [tab] = this.tabs.splice(fromIdx, 1);
    const newTargetIdx = this.tabs.findIndex((t) => t.id.toUpperCase() === targetID.toUpperCase());
    const insertAt = placement === "after" ? newTargetIdx + 1 : newTargetIdx;
    this.tabs.splice(insertAt, 0, tab);
    this.saveIndex();
    return {};
  }

  setTabSection(id: string, sectionID: string | null): { error?: string; status?: number } {
    const tab = this.tabs.find((t) => t.id.toUpperCase() === id.toUpperCase());
    if (!tab) return { error: "Tab not found.", status: 404 };
    if (sectionID !== null && !this.sections.some((s) => s.id === sectionID)) {
      return { error: "Section not found.", status: 404 };
    }
    tab.sectionID = sectionID;
    tab.saveMetadata();
    this.saveIndex();
    return {};
  }

  createSection(name: string): { section?: HostTabSection; error?: string; status?: number } {
    const cleaned = cleanTitle(name);
    if (!cleaned) return { error: "Provide a section name.", status: 400 };
    const section: HostTabSection = { id: randomUUID().toUpperCase(), name: cleaned };
    this.sections.push(section);
    this.saveIndex();
    return { section };
  }

  updateSection(id: string, patch: { name?: string; position?: number }): { error?: string; status?: number } {
    const idx = this.sections.findIndex((s) => s.id === id);
    if (idx < 0) return { error: "Section not found.", status: 404 };
    if (patch.name !== undefined) {
      const cleaned = cleanTitle(patch.name);
      if (!cleaned) return { error: "Section name cannot be empty.", status: 400 };
      this.sections[idx].name = cleaned;
    }
    if (typeof patch.position === "number" && Number.isInteger(patch.position)) {
      const [sec] = this.sections.splice(idx, 1);
      const clamped = Math.max(0, Math.min(this.sections.length, patch.position));
      this.sections.splice(clamped, 0, sec);
    }
    this.saveIndex();
    return {};
  }

  deleteSection(id: string): { error?: string; status?: number } {
    const idx = this.sections.findIndex((s) => s.id === id);
    if (idx < 0) return { error: "Section not found.", status: 404 };
    this.sections.splice(idx, 1);
    for (const tab of this.tabs) {
      if (tab.sectionID === id) {
        tab.sectionID = null;
        tab.saveMetadata();
      }
    }
    this.saveIndex();
    return {};
  }

  listSnapshot(): Record<string, unknown> {
    return {
      sessions: this.tabs.map((t) => t.summary()),
      uiRevision: "windows-host-v1",
      home: this.homeSession.summary(),
      sections: this.sections,
      supportsTabSections: true,
      supportsSettings: true,
      settingsRevision: this.configStore.revision,
    };
  }

  liveStatusSnapshot(): Record<string, unknown> {
    const all = [this.homeSession, ...this.tabs];
    const running = all.filter((s) => s.isStreaming).length;
    const needsInput = all.filter((s) => s.pendingInputSnapshots().length > 0).length;
    return {
      version: 1,
      generatedAt: nowUnix(),
      hostName: this.configStore.current.hostName,
      running,
      needsInput,
      total: all.length,
      tabs: all.slice(0, 8).map((s) => ({
        id: s.id,
        title: (s.customTitle || s.title).slice(0, 48),
        state: s.pendingInputSnapshots().length > 0 ? "input" : s.isStreaming ? "running" : "idle",
        startedAt: s.isStreaming ? (s.lastActivityAt ?? nowUnix()) : null,
        finishedAt: !s.isStreaming ? (s.lastActivityAt ?? null) : null,
        detail: s.statusText?.slice(0, 72) ?? null,
        queued: s.queued.length,
        subagents: 0,
      })),
    };
  }

  // MARK: - Child Tabs & Git Worktrees

  async forkQueuedToChild(parentID: string, promptID: string): Promise<{ childID?: string; session?: Record<string, unknown>; error?: string; status?: number }> {
    const parent = this.getSession(parentID);
    if (!parent || parent.isCantripHome || parent.isCantripHomeBackground || parent.parentID || parent.isLocalPrivate) {
      return { error: "This session does not support child tabs.", status: 400 };
    }
    const item = parent.getQueuedItem(promptID);
    if (!item) return { error: "Queued message not found.", status: 404 };
    parent.removeQueued(promptID);

    const childID = randomUUID().toUpperCase();
    const wt = await this.worktrees.createWorktree(parent.workdir, childID);
    const childWorkdir = wt?.worktreePath ?? parent.workdir;
    const childTitle = cleanTitle(item.displayText || item.text).slice(0, 60) || "Child tab";
    const child = this.createTab({
      workdir: childWorkdir,
      title: childTitle,
      sectionID: parent.sectionID,
    });
    // Place the child tab right after its parent.
    this.moveTab(child.id, parent.id, "after");
    child.parentID = parent.id;
    child.worktreeInfo = wt ?? undefined;

    const parentTitle = parent.customTitle || parent.title;
    const baseResult = (): HostChildResult => ({
      id: child.id,
      parentID: parent.id,
      title: child.title,
      prompt: item.displayText || item.text,
      parentTitle,
      state: "working",
      statusLine: wt ? `Working on ${wt.branch}…` : "Working in child tab…",
      summary: "",
      replies: [],
      files: [],
      added: 0,
      removed: 0,
      branch: wt?.branch,
      baseBranch: wt?.baseBranch,
      repoName: wt?.repoName,
      actions: ["open", "discard"],
    });
    parent.upsertChildResult(baseResult());

    child.setOnRunSettled((ok, text) => {
      void this.onChildRunSettled(parent, child, ok, text);
    });
    child.sendMessage({ text: item.text, mode: "auto", replyTo: item.replyTo });
    return { childID: child.id, session: parent.detail({ recentExchanges: 3 }) };
  }

  private async onChildRunSettled(parent: HostSession, child: HostSession, ok: boolean, summaryText: string): Promise<void> {
    const existing = parent.getChildResult(child.id);
    if (!existing) return;
    const replies = child.messages.filter((m) => m.role === "assistant" && m.text.trim()).map((m) => m.text).slice(-4);
    const summary = summaryText.trim().slice(0, 400);
    if (!ok) {
      parent.upsertChildResult({
        ...existing,
        state: "failed",
        statusLine: "Failed",
        summary,
        replies,
        actions: ["open", "discard"],
      });
      return;
    }
    const wt = child.worktreeInfo;
    if (!wt) {
      parent.upsertChildResult({
        ...existing,
        state: "done",
        statusLine: "Done",
        summary,
        replies,
        actions: ["open", "discard"],
      });
      return;
    }
    const diff = await this.worktrees.inspectDiff(wt.worktreePath, wt.baseCommit);
    parent.upsertChildResult({
      ...existing,
      state: "merging",
      statusLine: "Checking pre-merge gate…",
      summary,
      replies,
      files: diff.files,
      added: diff.added,
      removed: diff.removed,
      actions: ["open"],
    });
    await this.attemptChildMerge(parent, child);
  }

  private async attemptChildMerge(parent: HostSession, child: HostSession): Promise<void> {
    const existing = parent.getChildResult(child.id);
    const wt = child.worktreeInfo;
    if (!existing || !wt) return;

    // Checks running on the child and the parent it holds; a retry's card shows this instead of its last failure.
    const detail = childChecksDetail();
    child.setChecks(detail);
    parent.setChecks(`Child tab “${child.title}” · ${detail}`);
    parent.upsertChildResult({ ...existing, state: "merging", statusLine: detail, note: undefined, actions: ["open"] });
    try {
      await this.mergeChildAfterGate(parent, child, existing, wt);
    } finally {
      child.setChecks(undefined);
      parent.setChecks(undefined);
    }
  }

  private async mergeChildAfterGate(parent: HostSession, child: HostSession, existing: HostChildResult, wt: ChildWorktreeInfo): Promise<void> {
    const gate = await this.worktrees.runPreMergeGate(wt, this.policyStore, this.hookEngine, child.id);
    if (!gate.passed) {
      parent.upsertChildResult({
        ...existing,
        state: "held",
        statusLine: `Held by pre-merge gate${gate.label ? ` (${gate.label})` : ""}`,
        lastGateLabel: gate.label,
        lastGateDiagnostic: gate.diagnostic,
        actions: ["open", "retry", "leave", "discard"],
      });
      return;
    }

    const merged = await this.worktrees.mergeChild(wt, child.title);
    if (merged.status === "merged") {
      child.worktreeInfo = undefined;
      parent.upsertChildResult({
        ...existing,
        state: "merged",
        statusLine: `Merged${merged.mergeCommit ? ` (${merged.mergeCommit})` : ""}`,
        mergeCommit: merged.mergeCommit,
        lastGateLabel: undefined,
        lastGateDiagnostic: undefined,
        actions: ["open"],
      });
      this.archivedChildren.set(child.id, { parentID: parent.id, session: child });
      this.closeTab(child.id);
    } else if (merged.status === "conflict") {
      parent.upsertChildResult({
        ...existing,
        state: "conflict",
        statusLine: "Merge conflict — needs your choice",
        conflictFiles: merged.conflictFiles,
        conflictExcerpt: merged.conflictExcerpt,
        actions: ["keepParent", "keepChild", "leave", "open"],
      });
    } else {
      parent.upsertChildResult({
        ...existing,
        state: "held",
        statusLine: "Merge held",
        note: merged.error,
        actions: ["open", "retry", "leave", "discard"],
      });
    }
  }

  async handleChildAction(
    parentID: string,
    childID: string,
    action: string,
    options: { local?: boolean; sha256?: string } = {},
  ): Promise<{ session?: Record<string, unknown>; error?: string; status?: number }> {
    const parent = this.getSession(parentID);
    if (!parent) return { error: "Parent session not found.", status: 404 };
    const existing = parent.getChildResult(childID);
    if (!existing) return { error: "Child tab record not found.", status: 404 };
    const liveChild = this.tabs.find((t) => t.id === childID);
    const archived = this.archivedChildren.get(childID)?.session;
    const child = liveChild ?? archived;

    if (action === "trust-gate") {
      if (!options.local) return { error: "Approving a repository pre-merge gate is only allowed directly on this Windows PC.", status: 403 };
      if (!child?.worktreeInfo) return { error: "Child worktree is no longer active.", status: 409 };
      const inspected = await this.worktrees.computeGateTrustSHA(child.worktreeInfo);
      if (!inspected || "error" in inspected) {
        return { error: inspected ? inspected.error : "No pre-merge gate found.", status: 400 };
      }
      if (options.sha256 && options.sha256.toLowerCase() !== inspected.sha256) {
        return { error: "Gate SHA-256 mismatch — reload and review the current gate file.", status: 409 };
      }
      this.worktrees.trustGate(child.worktreeInfo.repoRoot, inspected.sha256);
      await this.attemptChildMerge(parent, child);
      return { session: parent.detail({ recentExchanges: 3 }) };
    }

    if (action === "open") {
      if (!liveChild && archived) {
        this.tabs.push(archived);
        this.moveTab(archived.id, parent.id, "after");
        this.saveIndex();
      }
      return { session: parent.detail({ recentExchanges: 3 }) };
    }
    if (action === "discard") {
      if (child?.worktreeInfo) {
        await this.worktrees.cleanupWorktree(child.worktreeInfo, true);
        child.worktreeInfo = undefined;
      }
      if (liveChild) {
        this.archivedChildren.set(liveChild.id, { parentID: parent.id, session: liveChild });
        this.closeTab(liveChild.id);
      }
      parent.upsertChildResult({ ...existing, state: "discarded", statusLine: "Discarded", actions: [] });
      return { session: parent.detail({ recentExchanges: 3 }) };
    }
    if (action === "requeue") {
      if (child?.worktreeInfo) {
        await this.worktrees.cleanupWorktree(child.worktreeInfo, true);
        child.worktreeInfo = undefined;
      }
      if (liveChild) this.closeTab(liveChild.id);
      parent.upsertChildResult({ ...existing, state: "discarded", statusLine: "Moved back to parent", actions: [] });
      parent.sendMessage({ text: existing.prompt, mode: "queue" });
      return { session: parent.detail({ recentExchanges: 3 }) };
    }
    if (action === "merge" || action === "retry" || action === "resolve") {
      if (!child?.worktreeInfo) return { error: "Child worktree is no longer active.", status: 409 };
      await this.attemptChildMerge(parent, child);
      return { session: parent.detail({ recentExchanges: 3 }) };
    }
    if (action === "keepParent" || action === "keepChild" || action === "leave") {
      if (!child?.worktreeInfo) return { error: "Child worktree is no longer active.", status: 409 };
      const outcome = await this.worktrees.resolveConflict(child.worktreeInfo, action, child.title);
      if (outcome.status === "merged") {
        child.worktreeInfo = undefined;
        parent.upsertChildResult({
          ...existing,
          state: "merged",
          statusLine: `Merged${outcome.mergeCommit ? ` (${outcome.mergeCommit})` : ""}`,
          mergeCommit: outcome.mergeCommit,
          conflictFiles: undefined,
          conflictExcerpt: undefined,
          actions: ["open"],
        });
        if (liveChild) {
          this.archivedChildren.set(liveChild.id, { parentID: parent.id, session: liveChild });
          this.closeTab(liveChild.id);
        }
      } else {
        parent.upsertChildResult({
          ...existing,
          state: action === "leave" ? "left" : "held",
          statusLine: action === "leave" ? "Left unmerged on branch" : "Conflict resolution failed",
          note: outcome.error,
          conflictFiles: undefined,
          conflictExcerpt: undefined,
          actions: ["open", "merge", "discard"],
        });
      }
      return { session: parent.detail({ recentExchanges: 3 }) };
    }
    return { error: `Unknown child action '${action}'.`, status: 400 };
  }

  childConversation(parentID: string, childID: string): Record<string, unknown> | null {
    const child = this.tabs.find((t) => t.id === childID && t.parentID === parentID)
      ?? (this.archivedChildren.get(childID)?.parentID === parentID ? this.archivedChildren.get(childID)?.session : undefined);
    if (!child) return null;
    const det = child.detail();
    return {
      id: child.id,
      parentID,
      title: child.title,
      messages: det.messages,
    };
  }

  disposeAll(): void {
    this.homeSession.dispose();
    this.homeBackgroundSession.dispose();
    for (const tab of this.tabs) tab.dispose();
    for (const agent of this.agentSessions.values()) agent.dispose();
    this.agentSessions.clear();
  }
}
