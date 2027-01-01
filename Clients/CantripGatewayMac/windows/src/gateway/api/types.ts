/**
 * Cantrip host remote-control HTTP API: request and response shapes.
 *
 * Authoritative sources (Swift):
 * - Server (what the host encodes): Cantrip/Sources/Cantrip/RemoteControlServer.swift and its
 *   models (RemoteHistory, CantripHome*, Remote*, ChatSession, GitHubBuildMonitor, CopilotUsage...).
 * - Mac/iOS client (what Cantrip Gateway sends/decodes): Clients/CantripIOS/Sources/CantripRemote.swift
 *   and related Cantrip*.swift files.
 * Where they disagree, these types follow the server and say so.
 *
 * Conventions
 * - Every `/api/v1/...` route requires `Authorization: Bearer <pairing token>`; otherwise 401.
 * - Errors are JSON `{ "error": string }` ({@link ApiErrorResponse}) with a 4xx/5xx status.
 * - UUIDs are emitted as uppercase `UUID.uuidString`; the server parses them case-insensitively.
 * - An optional (`?`) field is OMITTED when absent. The server never sends `null` except where a
 *   type says `| null` (live-status tabs).
 * - Dates use three encodings. Each date field's doc comment names its encoding:
 *   - {@link UnixSeconds}: seconds since 1970-01-01Z (fractional).
 *   - {@link AppleReferenceSeconds}: seconds since 2001-01-01Z (Swift `JSONEncoder`'s default `Date`
 *     encoding). Convert with `new Date((v + 978307200) * 1000)`.
 *   - {@link ISO8601String}: an RFC 3339 string.
 * - Binary payloads are standard base64 strings ({@link Base64String}) inside JSON, never raw bodies.
 *   The exception is chunk uploads (PUT .../files/<id> and .../videos/<id>), whose body is raw bytes.
 *
 * This file declares types only. Its runtime values are string-literal `const` arrays.
 */

// MARK: - Primitives

/** Hyphenated UUID string. The server emits uppercase; accepts any case. */
export type UUIDString = string;
/** Seconds since 1970-01-01T00:00:00Z (may be fractional). `new Date(v * 1000)`. */
export type UnixSeconds = number;
/**
 * Seconds since 2001-01-01T00:00:00Z (Apple reference date; Swift `JSONEncoder` default for `Date`).
 * `new Date((v + 978307200) * 1000)`. The host's web client does the same for Home task times.
 */
export type AppleReferenceSeconds = number;
/** ISO-8601 / RFC 3339 timestamp string, e.g. "2026-10-23T07:48:03Z". */
export type ISO8601String = string;
/** Standard (RFC 4648, padded) base64. */
export type Base64String = string;
/** 64 lowercase hex characters (SHA-256 digest). */
export type HexSHA256 = string;
/** Integer (the server rejects non-integers where this is used in a request). */
export type Int = number;

// MARK: - Enumerations

/** How a sent message is delivered (`MessageDeliveryMode`). UI titles: Auto, Queue, Redirect, Inject. */
export const DELIVERY_MODES = ['auto', 'queue', 'interrupt', 'inject'] as const;
export type DeliveryMode = (typeof DELIVERY_MODES)[number];

/** `ChatMessage.Role`. `handoff` = Home result card; `freshStart` = Start Fresh divider. */
export const MESSAGE_ROLES = ['user', 'assistant', 'error', 'handoff', 'freshStart'] as const;
export type MessageRole = (typeof MESSAGE_ROLES)[number];

/** Tool activity / subagent step state (`ToolActivityState`). */
export const ACTIVITY_STATES = ['running', 'succeeded', 'failed', 'cancelled'] as const;
export type ActivityState = (typeof ACTIVITY_STATES)[number];

/**
 * `SubagentInfo.Status`. Live (still working): queued, running, idle. The Mac client maps any
 * unknown value to an internal "working" (live, not cancellable) state.
 */
export const SUBAGENT_STATUSES = ['queued', 'running', 'idle', 'completed', 'failed', 'cancelled'] as const;
export type SubagentStatus = (typeof SUBAGENT_STATUSES)[number];

/** Home handoff (`CantripHomeDelegation.Status`). Active: queued, running. */
export const DELEGATION_STATUSES = ['queued', 'running', 'completed', 'failed', 'cancelled'] as const;
export type DelegationStatus = (typeof DELEGATION_STATUSES)[number];

/** Home handoff result card state (`CantripHomeHandoffResult.State`). The Mac maps unknown values to "other". */
export const HANDOFF_RESULT_STATES = ['working', 'needsInput', 'completed', 'failed', 'cancelled'] as const;
export type HandoffResultState = (typeof HANDOFF_RESULT_STATES)[number];

/** `InputRequestSnapshot.Kind`. */
export const INPUT_REQUEST_KINDS = ['approval', 'question', 'secret', 'login', 'localAction'] as const;
export type InputRequestKind = (typeof INPUT_REQUEST_KINDS)[number];

/**
 * `InputRequestAnswer.Decision`. Valid combinations (Backend.swift `respond`):
 * - `deny` / `cancel`: any kind, `text` must be absent.
 * - `approve`: approval, login, localAction; `text` absent.
 * - `submit`: question (non-empty text; must be one of `choices` unless `allowsFreeform`) and
 *   secret (non-empty, no CR/LF/NUL). `text` at most 8192 UTF-8 bytes.
 */
export const INPUT_DECISIONS = ['approve', 'deny', 'submit', 'cancel'] as const;
export type InputDecision = (typeof INPUT_DECISIONS)[number];

/** Tab move placement. */
export const PLACEMENTS = ['before', 'after'] as const;
export type Placement = (typeof PLACEMENTS)[number];

/**
 * `CantripHomeSchedule.Kind`. Macs send `monthly` as `weekdays` plus `monthDay` (clients from before
 * monthly schedules reject kinds they don't know): a schedule with `monthDay` is monthly.
 */
export const HOME_SCHEDULE_KINDS = ['once', 'interval', 'weekdays', 'monthly'] as const;
export type HomeScheduleKind = (typeof HOME_SCHEDULE_KINDS)[number];

/** `CantripHomeTask.State`. `ready` = an unscheduled (manual) task that is not running. */
export const HOME_TASK_STATES = ['scheduled', 'running', 'succeeded', 'failed', 'paused', 'ready'] as const;
export type HomeTaskState = (typeof HOME_TASK_STATES)[number];

/** Workspace field kinds (`CantripHomeTaskField.Kind`) and the string format each record value uses. */
export const HOME_FIELD_KINDS = ['text', 'longText', 'number', 'boolean', 'date', 'dateTime', 'choice', 'url'] as const;
export type HomeFieldKind = (typeof HOME_FIELD_KINDS)[number];

/** Background run kind (`CantripHomeBackgroundRun.Kind`). */
export const HOME_RUN_KINDS = ['task', 'incident'] as const;
export type HomeRunKind = (typeof HOME_RUN_KINDS)[number];

/** Background run route: its own hidden session, or handed to a project tab. */
export const HOME_RUN_ROUTES = ['hidden', 'tab'] as const;
export type HomeRunRoute = (typeof HOME_RUN_ROUTES)[number];

/**
 * Known background-run / task-run status strings (field type is `string`; treat others as finished).
 * `running` is live; `interrupted` = the Mac app quit mid-run; `skipped` = de-duplicated or resolved.
 */
export const HOME_RUN_STATUSES = ['running', 'succeeded', 'failed', 'cancelled', 'interrupted', 'skipped'] as const;
export type HomeRunStatus = (typeof HOME_RUN_STATUSES)[number];

/** `CantripHomeArtifact.kind` values derived from the file extension (Home may also supply its own). */
export const HOME_ARTIFACT_KINDS = ['image', 'video', 'audio', 'document'] as const;
export type HomeArtifactKind = (typeof HOME_ARTIFACT_KINDS)[number];

/** `RemoteMaintenanceAction`. */
export const MAINTENANCE_ACTIONS = ['check', 'update', 'rebuild', 'restart'] as const;
export type MaintenanceAction = (typeof MAINTENANCE_ACTIONS)[number];

/** Maintenance job phases. Finished: succeeded, failed (`finishedAt` set). */
export const MAINTENANCE_PHASES = ['starting', 'checking', 'updating', 'building', 'restarting', 'succeeded', 'failed'] as const;
export type MaintenancePhase = (typeof MAINTENANCE_PHASES)[number];

/** `LiveStatusTabState`. */
export const LIVE_TAB_STATES = ['input', 'running', 'done', 'failed', 'stopped', 'idle'] as const;
export type LiveTabState = (typeof LIVE_TAB_STATES)[number];

/** Memory catalog categories, in server sort order. */
export const MEMORY_CATEGORIES = ['core', 'notes', 'sessions'] as const;
export type MemoryCategory = (typeof MEMORY_CATEGORIES)[number];

/** `MacPermission`. */
export const MAC_PERMISSIONS = [
  'screenRecording', 'accessibility', 'microphone', 'speechRecognition', 'fullDiskAccess', 'keychain', 'authentication',
] as const;
export type MacPermission = (typeof MAC_PERMISSIONS)[number];

/** `MacPermissionStatus.state` values. */
export const MAC_PERMISSION_STATES = [
  'granted', 'notGranted', 'restartRequired', 'manualCheck', 'needsAttention', 'checkedWhenUsed',
  'localBiometricsAvailable', 'localPasswordRequired',
] as const;
export type MacPermissionState = (typeof MAC_PERMISSION_STATES)[number];

/** Desktop input command kinds (`DesktopCommand.kind`). */
export const DESKTOP_COMMAND_KINDS = ['click', 'rightClick', 'doubleClick', 'text', 'key', 'scroll'] as const;
export type DesktopCommandKind = (typeof DESKTOP_COMMAND_KINDS)[number];

/** Keys accepted by a `key` desktop command. */
export const DESKTOP_KEYS = ['return', 'tab', 'escape', 'delete', 'left', 'right', 'down', 'up'] as const;
export type DesktopKey = (typeof DESKTOP_KEYS)[number];

/** Session actions under POST /api/v1/sessions/<id>/<action> that take no body. */
export const SESSION_ACTIONS = ['cancel', 'resume', 'new-conversation', 'start-fresh', 'close'] as const;
export type SessionAction = (typeof SESSION_ACTIONS)[number];

/** MCP App server methods a view may call through POST .../apps/<appID>/request. */
export const MCP_APP_METHODS = ['tools/call', 'tools/list', 'resources/read'] as const;
export type MCPAppMethod = (typeof MCP_APP_METHODS)[number];

/** Model context tiers known to the client ("default" = Standard, "long_context" = Long). */
export const CONTEXT_TIERS = ['default', 'long_context'] as const;
export type ContextTier = (typeof CONTEXT_TIERS)[number];

/** GitHub build job assignment: only "assigned" means GitHub picked this runner. */
export const BUILD_JOB_ASSIGNMENTS = ['assigned', 'eligible', 'workflow'] as const;
export type BuildJobAssignment = (typeof BUILD_JOB_ASSIGNMENTS)[number];

// MARK: - Generic responses

/** Every non-2xx JSON body. */
export interface ApiErrorResponse {
  error: string;
}

/** Conditional fetch hit: the client's `revision` still matches. */
export interface UnchangedResponse {
  unchanged: true;
}

/** `{ "accepted": true }` (input answer, desktop input, MCP context). */
export interface AcceptedResponse {
  accepted: true;
}

/** `{ "deleted": true }` (Home task and artifact DELETE). */
export interface DeletedResponse {
  deleted: true;
}

/** Image and preview reads: `{ data }` with base64 JPEG bytes. */
export interface ImageDataResponse {
  /** Base64 JPEG. Mac client limits: 1 MiB for attachments, 4 MiB for generated previews. */
  data: Base64String;
}

/** GET /health (no auth). */
export interface HealthResponse {
  status: 'ok';
}

// MARK: - Conversation models

/** One tool call in a reply (`RemoteHistory.message` → `activities[]`). */
export interface RemoteActivity {
  id: string;
  title: string;
  toolName: string;
  state: ActivityState;
  /** Tool input text; omitted when none. */
  input?: string;
  /** Tool output text; omitted when none. */
  output?: string;
  detailBytes?: Int;
  /** From the Mac's `browser` MCP server (agent-only Chrome): the reply shows a live preview card. */
  browser?: boolean;
  startedAt?: UnixSeconds;
  finishedAt?: UnixSeconds;
}

/** `GET /api/v1/browser/frame`: a JPEG (base64) of the tab the agent-only Chrome is working in. */
export interface BrowserFrame {
  data: string;
  width: number;
  height: number;
  url: string;
  title: string;
  /** The agent used the browser in the last two minutes. */
  active: boolean;
  capturedAt: string;
  /** Grows with each new picture; pass it back as `after` to wait for the next one. Older Macs leave it out. */
  seq?: number;
}

/** A recent step of a subagent (last 6). The Mac client derives an id from title+toolName+state. */
export interface RemoteSubagentStep {
  title: string;
  toolName: string;
  state: ActivityState;
}

/** One titled reasoning step. */
export interface RemoteReasoningStep {
  title: string;
  /** Text after the title (the whole text when the title was shortened). */
  text: string;
  /** 1-based position in the whole reply or subagent run (stable across dropped steps). */
  number: Int;
  timestamp?: UnixSeconds;
}

export interface RemoteBuildRun {
  id: string;
  title: string;
  verb: string;
  project?: string;
  state: string;
  startedAt?: UnixSeconds;
  finishedAt?: UnixSeconds;
  duration?: number;
  exitCode?: Int;
  expectedSeconds?: number;
  timedRuns?: Int;
  isTransfer?: boolean;
  queue?: string;
  step?: { current: Int; total: Int };
  logText?: string;
}

export interface RemoteTurnActivityEvent {
  id: string;
  kind: "reasoning" | "step" | "build" | "consultation" | "subagent" | "note";
  title: string;
  detail?: string;
  state: string;
  startedAt?: UnixSeconds;
  finishedAt?: UnixSeconds;
  timelineAt: UnixSeconds;
  sequence: Int;
  durationSeconds?: number;
  toolName?: string;
  exitCode?: Int;
  project?: string;
  isTransfer?: boolean;
  agentName?: string;
  agentAccent?: string;
  delegationID?: string;
  tabID?: string;
  isAsk?: boolean;
  fullOutput?: string;
  logText?: string;
  stepNumber?: Int;
  activityID?: string;
  detailBytes?: Int;
}

/** Subagent monitor card (`RemoteHistory.subagent`). */
export interface RemoteSubagent {
  /** Activity (tool-call) ID. */
  id: string;
  /** Backend agent/task ID; the cancel target in POST .../subagents/<agentID>/cancel. */
  agentID: string;
  name: string;
  agentType: string;
  summary: string;
  model?: string;
  effort?: string;
  /** Detached/background agent (counts toward Home's background badge while live). */
  background: boolean;
  status: SubagentStatus;
  /** UnixSeconds. */
  startedAt: UnixSeconds;
  /** UnixSeconds; omitted while active. */
  finishedAt?: UnixSeconds;
  intent?: string;
  /** Title of the running (else latest) step. */
  currentStep?: string;
  latestMessage?: string;
  /** Tool calls made. */
  steps: Int;
  tokens: Int;
  error?: string;
  /** True only when the backend can stop this agent alone AND it is still active. */
  canCancel: boolean;
  recentSteps: RemoteSubagentStep[];
  /** Latest ≤8 reasoning steps; omitted when none. */
  reasoning?: RemoteReasoningStep[];
  /** Finished cards only: the card follows this many reply blocks (0 = before the text). */
  textBlock?: Int;
}

/** Work Cantrip Home handed to a project tab (`CantripHomeDelegation.snapshot`). */
export interface RemoteDelegation {
  id: UUIDString;
  tabID: UUIDString;
  tabTitle: string;
  summary: string;
  prompt: string;
  status: DelegationStatus;
  /** UnixSeconds. */
  startedAt: UnixSeconds;
  /** UnixSeconds. */
  finishedAt?: UnixSeconds;
  batchIndex?: number;
  batchTotal?: number;
  dependsOnHandoffID?: UUIDString;
  onCompleteSummary?: string;
  latestStatus?: string;
  /** Present (true) only while the tab waits on the user. */
  needsInput?: true;
  /** What the tab asks while waiting (untrusted tab text). */
  question?: string;
  result?: string;
  /** One- or two-sentence outcome (untrusted tab text). */
  outcome?: string;
  error?: string;
  /** True when this delegation targets a Specialist Agent rather than a coding project tab. */
  isAgent?: boolean;
  agentIcon?: string;
  agentAccent?: string;
  consultedAgents?: string[];
}

/** Approval-Gated Action Broker card (`ActionBrokerCard.snapshot`). */
export interface RemoteActionCard {
  id: string;
  kind: string;
  symbol: string;
  verbTitle: string;
  title: string;
  headline: string;
  targetSummary: string;
  previewLines: string[];
  revision: number;
  payloadDigest: string;
  approvalNonce?: string;
  state: "pending" | "held" | "approved" | "executing" | "succeeded" | "failed" | "cancelled" | "expired" | string;
  isHighRisk: boolean;
  riskLabel: string;
  requiresConfirm: boolean;
  statusLine: string;
  expiresAt: number;
  updatedAt: number;
  actions: string[];
  privacyNotice?: string;
  findings?: string[];
  detail?: string;
  resultReference?: string;
  executor?: string;
  edited?: boolean;
  /** What came of asking on the Mac, while the card is open. */
  confirmation?: string;
  confirming?: boolean;
  payload?: Record<string, unknown>;
  createdAt?: number;
  /** What Cancel means for this card, when it is more than "not now". */
  cancelNote?: string;
  /** Where it was raised ("Cantrip Home" or a tab's title), in the open list. */
  originSessionID?: string;
  originTitle?: string;
}

/**
 * Something else that waits for the user (`WaitingPrompts`): what its card in the chat is drawn from,
 * under the key its `type` names. `sessionID` is the chat that shows it and whose routes answer it.
 */
export type WaitingPrompt = { id: string; sessionID: string; originTitle?: string } & (
  | { type: "input"; input: InputRequest }
  | { type: "child"; child: RemoteChildResult }
  | { type: "muse"; muse: RemoteMuseRequest }
  | { type: "handoff"; handoff: RemoteHandoffResult }
);

/** GET /api/v1/actions/open: cards waiting for approval, newest first, without their one-time value, and every other waiting prompt. */
export interface OpenActionsResponse {
  actions: RemoteActionCard[];
  /** Missing from an older Mac. */
  prompts?: WaitingPrompt[];
  revision: string;
}

/** A Muse request Home wrote (`MuseRequestCard.snapshot`), sent only when the user taps Send. */
export interface RemoteMuseRequest {
  id: string;
  title: string;
  /** Exactly what Send delivers. */
  text: string;
  chat?: string;
  state: "waiting" | "held" | "sending" | "sent" | "replied" | "noReply" | "cancelled" | "failed" | string;
  statusLine?: string;
  /** Seconds since 1970. */
  expiresAt?: number;
  /** "send", "edit", "cancel" while it's open; empty after. */
  actions?: string[];
  /** "Send", or "Send anyway" when the Privacy Gate held it. */
  sendLabel?: string;
  findings?: string[];
  edited?: boolean;
  demo?: boolean;
}

/** One step before a handoff's current run (`CantripHomeHandoffRunEvent.snapshot`): `failed` or `resumed`. */
export interface RemoteHandoffRunEvent {
  /** UnixSeconds. */
  at: UnixSeconds;
  /** `failed`, `resumed`, or a kind from a newer Mac (shown as it is). */
  event: string;
}

/** Home result card carried by a message with role `handoff` (`CantripHomeHandoffResult.snapshot`). */
export interface RemoteHandoffResult {
  delegationID: UUIDString;
  tabID: UUIDString;
  tabTitle: string;
  summary: string;
  state: HandoffResultState;
  /** Outcome, question or error as plain text (render as data, never as Markdown from Home). */
  detail: string;
  /** Complete formatted Markdown output from a Specialist Agent (protocol blocks stripped). */
  fullOutput?: string;
  /** UnixSeconds. */
  startedAt: UnixSeconds;
  /** UnixSeconds. */
  finishedAt?: UnixSeconds;
  /** UnixSeconds. */
  updatedAt: UnixSeconds;
  /** "ask": a `tab ask` question another tab answers (`summary` is the question, `detail` the reply). */
  kind?: string;
  /** Earlier failed runs and the tab's resumes after them, oldest first; `state` is the latest run's. */
  history?: RemoteHandoffRunEvent[];
  /** True when the handoff or ask targeted a Specialist Agent. */
  isAgent?: boolean;
  agentIcon?: string;
  agentAccent?: string;
  consultedAgents?: string[];
}

// MARK: - Child tabs

/**
 * Where a child tab's work stands (`ChildTab.State`): running, then merging back into the parent's
 * branch. Unknown strings come from newer Macs; treat them like `stopped`.
 */
export type ChildTabState =
  | 'working' | 'needsInput' | 'finished' | 'merging' | 'merged' | 'conflict'
  | 'unmerged' | 'noChanges' | 'failed' | 'stopped' | 'discarded'
  /** Run in the parent instead: the request went back to the front of its queue. */
  | 'requeued';

/** A card action (`POST /sessions/<parentID>/children/<childID>/<action>`). */
export type ChildTabAction = 'open' | 'requeue' | 'discard' | 'resolve' | 'keepParent' | 'keepChild' | 'leave' | 'retry' | 'merge' | 'moveToBase';

/** A child tab's own listing (`parentID` + `child` on a running or merging child). */
export interface RemoteChildTab {
  /** Its merge waits for the owner to approve the repository's merge checks, on a card. */
  waitsForApproval?: boolean;
  state: ChildTabState | string;
  title: string;
  parentTitle: string;
  /** "Working", "Merging into main", … as the Mac words it. */
  statusLine: string;
  branch?: string;
  baseBranch?: string;
  repoName?: string;
  stackedOnID?: UUIDString;
  stackedOnTitle?: string;
  stackedOnBranch?: string;
  stackedBaseLost?: boolean;
  stackedBaseLostReason?: string;
}

/** A child tab's card in its parent (`ChildTab.snapshot`), on a message with role `assistant`. */
export interface RemoteChildResult {
  /** Its merge waits for the owner to approve the repository's merge checks, on a card. */
  waitsForApproval?: boolean;
  /** The child tab's session ID. */
  id: UUIDString;
  parentID: UUIDString;
  title: string;
  /** The queued request, as written. */
  prompt: string;
  parentTitle: string;
  state: ChildTabState | string;
  statusLine: string;
  summary: string;
  /** A few of the child's replies, for the expanded thread. */
  replies: string[];
  files: { path: string; added: Int; removed: Int }[];
  added: Int;
  removed: Int;
  branch?: string;
  stackedOnID?: UUIDString;
  stackedOnTitle?: string;
  stackedOnBranch?: string;
  stackedBaseLost?: boolean;
  stackedBaseLostReason?: string;
  baseBranch?: string;
  repoName?: string;
  /** Short hash. */
  mergeCommit?: string;
  /** Last pre-merge verification gate label, failure diagnostic, and auto-fix count (Autonomy Phase 2). */
  lastGateLabel?: string;
  lastGateDiagnostic?: string;
  autoFixTurnsUsed?: Int;
  conflictFiles: string[];
  /** Lines starting with a space are context, "child " the child's side, others the parent's. */
  conflictExcerpt?: string;
  cleanFileCount: Int;
  /** Why a merge is waiting or stopped. */
  note?: string;
  /** What the card offers now. */
  actions: (ChildTabAction | string)[];
  /** Started by auto-fork (its summary says so while it works). */
  autoStarted?: boolean;
  createdAt: UnixSeconds;
  updatedAt: UnixSeconds;
  finishedAt?: UnixSeconds;
}

export type QueuePlanKind = 'fork' | 'batch' | 'wait' | 'queue';

/** The Mac's suggestion for a queued message while its tab works (`QueuePlan.snapshot`). */
export interface QueuePlan {
  kind: QueuePlanKind | string;
  /** Shown on the queue row ("Independent: can run in a child tab"). */
  reason: string;
  /** A short name for the child tab. */
  title: string;
  repo?: string;
}

/** POST /api/v1/sessions/<id>/queue/<queuedID>/fork. */
export interface ForkQueuedResponse<S extends RemoteSessionDetail = PagedRemoteSessionDetail> {
  /** The parent. */
  session: S;
  childID: UUIDString;
}

/** Context size and token use for a prompt (user messages only). Absent keys are unknown. */
export interface PromptUsage {
  modelCalls: Int;
  inputTokens: Int;
  cachedInputTokens: Int;
  outputTokens: Int;
  contextTokens?: Int;
  contextLimit?: Int;
  systemTokens?: Int;
  toolTokens?: Int;
  conversationTokens?: Int;
  /** Estimated (chars/4) tokens of the message as sent, including what Cantrip added. */
  messageTokens?: Int;
  addedTokens?: Int;
  latestContextTokens?: Int;
}

/** Where the Privacy Gate sent a prompt, or would have while observing. "offline": the privacy check couldn't run. */
export type PrivacyRoute = "local" | "cloud" | "redactApprove" | "offline";

/**
 * A prompt's Privacy Gate route (`PrivacyBadge` on the Mac; user messages only). It's decided beside the send, so it can
 * arrive a moment after the message; older Macs never send it.
 */
export interface PrivacyBadge {
  route: PrivacyRoute | string;
  mode: "observe" | "enforce" | string;
  /** Enforce mode acted on it; false while observing. */
  applied: boolean;
  /** Short text for the badge ("Would run locally · secrets"). */
  label: string;
  /** The reason, rule or classifier probabilities and timing. */
  detail: string;
}

/**
 * Image reference in a message, queued prompt or input request.
 * - User attachments: `"<UUID>/image-<1..4>.jpg"` → GET /sessions/<sid>/attachments/<id>[/thumbnail].
 * - Generated previews: `"previews/<messageUUID>/<64 hex>.jpg"` → GET /sessions/<sid>/<id>[/thumbnail].
 * Markdown in `displayText` refers to previews as `cantrip-preview://image/<id>`.
 */
export interface MessageImageRef {
  id: string;
  /** Previews only. */
  altText?: string;
}

/** Interactive MCP App view summary on a reply (only when MCP Apps are enabled on the Mac). */
export interface MCPAppSummary {
  id: string;
  serverName: string;
  toolName: string;
  title?: string;
  prefersBorder?: boolean;
}

/** Public web link preview card attached to an assistant reply (`LinkPreviewCard.snapshot`). */
export interface RemoteLinkPreview {
  id: string;
  url: string;
  title: string;
  domain: string;
  siteName?: string;
  /** Hex image ID (16-64 chars) for `GET /api/v1/link-previews/image?id=<imageID>`. */
  imageID?: HexSHA256;
  /** The site's icon: a small PNG the Mac re-encoded and cached, fetched the same way. Newer Macs only. */
  iconID?: HexSHA256;
}

/** One resolved place pin on an inline map card (`PlacePin.snapshot`). */
export interface RemotePlacePin {
  id: string;
  name: string;
  latitude: number;
  longitude: number;
  category?: string;
  address?: string;
  phone?: string;
  website?: string;
  rating?: number;
  reviewCount?: Int;
  priceLevel?: string;
  isOpenNow?: boolean;
  hoursSummary?: string;
  /** The name Apple Maps or OpenStreetMap lists it under, when it differs from the reply's. */
  listedName?: string;
  /** No listing matched confidently; the pin is near where the place should be. */
  approximate?: boolean;
  /** The Mac's SF Symbol for the pin, and an emoji for clients without SF Symbols. */
  symbol?: string;
  glyph?: string;
  appleMapsURL?: string;
}

/** Inline map card with resolved place pins (`PlaceCard.snapshot`). */
export interface RemotePlaceCard {
  query: string;
  regionName?: string;
  centerLatitude: number;
  centerLongitude: number;
  latitudeDelta: number;
  longitudeDelta: number;
  places: RemotePlacePin[];
}

/** Forecast card for a reply's `weather` block (`WeatherCard.snapshot`): Open-Meteo data the Mac fetched. */
export interface RemoteWeatherCard {
  place: string;
  /** Whose location it is: "Your iPhone's location", "The Mac's location". */
  placeNote?: string;
  status: "ok" | "unavailable";
  /** status === "unavailable": why there's no forecast. */
  message?: string;
  unit: "F" | "C";
  attribution: string;
  attributionURL: string;
  timeZone?: string;
  /** ISO 8601. */
  updatedAt?: string;
  current?: { temperature: number; feelsLike?: number; condition: string; symbol: string; code: number; isDay: boolean; precipitationChance?: number };
  today?: { high: number; low: number; precipitationChance?: number };
  /** Now plus the next 12 hours, labeled in the place's time zone. */
  hourly?: { time: string; label: string; temperature: number; condition: string; symbol: string; precipitationChance?: number }[];
  /** 10 days from today. */
  daily?: { date: string; label: string; high: number; low: number; condition: string; symbol: string; precipitationChance?: number }[];
}

// MARK: - Card documents (`CardDocument.snapshot`, docs/cards.md)
//
// Every card under a reply, made of building blocks each client draws once. Symbols are SF Symbol
// names; clients draw the ones they know and otherwise `glyph` (an emoji). Clients skip block types
// they don't know and show `fallbackText` for a card with nothing they can draw.

/** "positive" green, "negative" red, "warning" amber, "accent" blue, "neutral" muted. */
export type RemoteCardTone = "positive" | "negative" | "warning" | "accent" | "neutral";

/** Opens `url` (https, http or tel only). `kind` picks the icon: "open", "directions", "call" or "website". */
export interface RemoteCardAction {
  kind: string;
  label: string;
  url: string;
}

export interface RemoteCardSource {
  /** "resolver", "tool" or "preview". */
  kind: string;
  name?: string;
  attribution?: string;
  url?: string;
  /** ISO 8601. */
  updatedAt?: ISO8601String;
}

export interface RemoteCardBadge {
  text: string;
  /** A {@link RemoteCardTone}; anything else draws neutral. */
  tone?: string;
  symbol?: string;
}

export interface RemoteCardStat {
  value: string;
  label?: string;
  symbol?: string;
  detail?: string;
  accessibilityLabel?: string;
}

export interface RemoteCardRow {
  key: string;
  value: string;
  symbol?: string;
}

/** An entry in a strip, chart or list; each block uses the fields it needs. */
export interface RemoteCardItem {
  id?: string;
  label?: string;
  title?: string;
  subtitle?: string;
  detail?: string;
  symbol?: string;
  glyph?: string;
  value?: string;
  note?: string;
  /** Tints `note` ({@link RemoteCardTone}). */
  tone?: string;
  low?: number;
  high?: number;
  lowText?: string;
  highText?: string;
  trailing?: string;
  /** A mapLinked list's row: the previous map block's pin. */
  pinID?: string;
  /** Optional rounded thumbnail cached on the Mac (`GET /api/v1/link-previews/image?id=`). */
  imageID?: string;
  badges?: RemoteCardBadge[];
  actions?: RemoteCardAction[];
  accessibilityLabel?: string;
}

export interface RemoteCardPin {
  id: string;
  title: string;
  latitude: number;
  longitude: number;
  glyph?: string;
  symbol?: string;
}

/** table: a column's heading; `align` "leading" (default), "trailing" or "center". */
export interface RemoteCardColumn {
  title: string;
  align?: string;
}

/** table: one cell; its text is tinted by `tone` ({@link RemoteCardTone}). */
export interface RemoteCardCell {
  text: string;
  tone?: string;
  symbol?: string;
}

/** table: one row, a cell per column; screen readers read `accessibilityLabel`. */
export interface RemoteCardTableRow {
  id?: string;
  cells: RemoteCardCell[];
  accessibilityLabel?: string;
}

/** tabs: the next `count` blocks after the tabs block belong to this tab (each tab in turn). */
export interface RemoteCardTab {
  title: string;
  symbol?: string;
  count: Int;
}

/**
 * actions (views only, docs/views.md): a button the client confirms, then posts to
 * `POST /api/v1/home/views/<id>/actions/<button id>`. `kind`: "open", "runTask", "refresh", "openRecord" or "ask".
 */
export interface RemoteCardButton {
  id: string;
  kind: string;
  label: string;
  symbol?: string;
  /** "prominent": a filled accent button. */
  style?: string;
  confirmTitle?: string;
  confirmMessage?: string;
}

/**
 * `type`: header, stat, keyValue, strip, chart, list, map, image, badges, notice, progress, section, table, tabs or
 * actions (others are skipped).
 */
export interface RemoteCardBlock {
  type: string;
  title?: string;
  subtitle?: string;
  subtitleSymbol?: string;
  /** header: a small image before the subtitle (a link card's site icon), from `GET /api/v1/link-previews/image?id=`. */
  subtitleImageID?: HexSHA256;
  symbol?: string;
  lines?: string[];
  stat?: RemoteCardStat;
  value?: string;
  label?: string;
  detail?: string;
  text?: string;
  tone?: string;
  /** chart: "range", "bar", "line" or "pie". */
  kind?: string;
  rows?: RemoteCardRow[];
  /** table: its columns and rows. */
  columns?: RemoteCardColumn[];
  tableRows?: RemoteCardTableRow[];
  /** tabs: each tab owns the next `count` blocks. */
  tabs?: RemoteCardTab[];
  /** actions: a view's buttons. */
  buttons?: RemoteCardButton[];
  items?: RemoteCardItem[];
  badges?: RemoteCardBadge[];
  min?: number;
  max?: number;
  pins?: RemoteCardPin[];
  latitude?: number;
  longitude?: number;
  latitudeDelta?: number;
  longitudeDelta?: number;
  /** list: right after a map, its items are that map's pins (`pinID`), shown as its legend. */
  mapLinked?: boolean;
  /** list: starts collapsed to its title and `subtitle` (tinted by `tone`); the title opens it. */
  collapsed?: boolean;
  attribution?: string;
  /** image: `GET /api/v1/link-previews/image?id=<imageID>` (only images the Mac cached). */
  imageID?: HexSHA256;
  beforeImageID?: HexSHA256;
  afterImageID?: HexSHA256;
  beforeLabel?: string;
  afterLabel?: string;
  aspectRatio?: number;
  accessibilityLabel?: string;
  /** progress (build cards): "running", "succeeded", "failed", "stopped" or "ended" (result unknown). */
  status?: string;
  /** progress: ISO-8601 times; the client counts the elapsed time from `startedAt` itself. */
  startedAt?: string;
  finishedAt?: string;
  /** progress: how long it usually takes (earlier runs on the Mac), for the time left. */
  expectedSeconds?: number;
  /** progress: 0-1 from the tool's own step counter. */
  fraction?: number;
}

export interface RemoteCardDocument {
  version: number;
  id: string;
  /** What it is ("weather", "places", "link", "flights", …): for logs and tests; never branched on. */
  type: string;
  /** "panel" (default) or "link" (compact; the whole card opens `action.url`). */
  style?: string;
  accessibilityLabel?: string;
  action?: RemoteCardAction;
  source?: RemoteCardSource;
  /** The card as plain text, for a client that can't draw it. */
  fallbackText?: string;
  blocks: RemoteCardBlock[];
  /** A task's latest-run card the Mac keeps current, sent as stored (`liveCards=separate`); see state/liveCards. */
  live?: boolean;
  /** Client-only: a live card past `staleAfter` while the Mac rebuilds it; its footer says "Updating…". */
  updating?: boolean;
}

/** One transcript message (`RemoteHistory.message` + `messageSnapshot`). */
/** Where a reply's progress notes end and its answer begins. Absent from older Macs and replies without notes. */
export interface RemoteWork {
  /** Leading reply blocks (blank-line separated, fences whole) that are notes. */
  noteBlocks: number;
  /** Runs of notes between tool calls. */
  notes: number;
  /** Tool calls the reply made. */
  steps: number;
  /** Whether any answer text follows the last tool call yet. */
  hasAnswer: boolean;
}

/** A child tab's full conversation fetched inline without restoring closed tabs (`GET .../children/<id>/conversation`). */
export interface RemoteChildConversation {
  childID: UUIDString;
  parentID: UUIDString;
  title: string;
  isOpen: boolean;
  messages: RemoteMessage[];
}

export interface ChildConversationResponse {
  conversation: RemoteChildConversation;
}

/** A user message's quote-reply reference to an earlier response (or a message inside a child tab). */
export interface RemoteMessageReply {
  messageID: UUIDString;
  excerpt: string;
  author?: string;
  sourceSessionID?: UUIDString;
  quote?: string;
}

/** Wire payload sent in `POST /api/v1/sessions/<id>/messages` under `replyTo`. */
export interface SendMessageReplyRef {
  messageID: UUIDString;
  quote?: string;
  sourceSessionID?: UUIDString;
}

export interface RemoteAutomatedNotice {
  kind: "wait" | "scheduledStep" | "automated";
  title: string;
  detail?: string;
  exitCode?: number;
  timedOut?: boolean;
  stopped?: boolean;
  duration?: string;
  scheduledFor?: string;
  logPath?: string;
  earlierCount?: number;
  late?: boolean;
  waitID?: string;
}

/** The host's structured reason for a turn's end; `reason` may be one this build doesn't know. */
export interface RemoteTurnEnd {
  reason: string;
  label?: string;
  code?: string;
}

export interface RemoteMessage {
  id: UUIDString;
  role: MessageRole;
  /** Raw text. For Home assistant replies, Cantrip's protocol blocks are already stripped. */
  text: string;
  /** Raw streamed reasoning ("" when none). */
  thinking: string;
  activities: RemoteActivity[];
  /** Always present: true only in the Private Local tab. */
  isLocalPrivate: boolean;
  /** Explicit quote-reply to a specific earlier response; absent from older Macs. */
  replyTo?: RemoteMessageReply;
  /** Council mode: the model that wrote it. */
  author?: string;
  /** User messages with usage only. */
  promptUsage?: PromptUsage;
  /** User messages only, when the Mac's Privacy Gate decided a route (possibly a moment after the message). */
  privacy?: PrivacyBadge;
  /** Additive metadata for automated wake-up prompts (`cantrip schedule wait` / `add`). */
  automatedNotice?: RemoteAutomatedNotice;
  /** Why the turn ended when it didn't simply finish. Show `label`; `text` keeps the backend's words. Absent from older Macs. */
  turnEnd?: RemoteTurnEnd;
  delegations?: RemoteDelegation[];
  /** role === 'handoff' only. */
  handoffResult?: RemoteHandoffResult;
  /** role === 'handoff' only: a Muse request Home wrote, waiting for the user's Send. */
  museRequest?: RemoteMuseRequest;
  /** role === 'handoff' only: an approval-gated Action Broker card awaiting human Approve/Edit/Cancel. */
  actionCard?: RemoteActionCard;
  /** A child tab's card in its parent (role `assistant`; `text` is a plain fallback). */
  childResult?: RemoteChildResult;
  reasoning?: RemoteReasoningStep[];
  /** Set when `reasoning` holds step titles only (`reasoning=summary`): the reasoning's size. Its text loads when
   * it's opened (`GET …/messages/<id>/reasoning`). Absent from older Macs. */
  reasoningBytes?: number;
  createdAt?: UnixSeconds;
  completedAt?: UnixSeconds;
  activityOwnerMessageID?: UUIDString;
  builds?: RemoteBuildRun[];
  activityTimeline?: RemoteTurnActivityEvent[];
  /** Assistant replies: text before the last tool call is notes, folded above the answer. */
  work?: RemoteWork;
  subagents?: RemoteSubagent[];
  apps?: MCPAppSummary[];
  /**
   * Show instead of `text` when present. User messages: attachment markers removed and files shown
   * as "📎 name" lines. Assistant messages: Mac image paths rewritten to preview links.
   */
  displayText?: string;
  /** Present together with `displayText` when images were found. */
  images?: MessageImageRef[];
  /** Legacy: read by the web client; the current server never sets it. */
  isPreview?: boolean;
  /** The prompt that started this message's thread (a prompt's own ID for prompts). All sessions. */
  threadID?: UUIDString;
  /**
   * Home only: set on a message that needs a thread tag (it belongs to a different thread from the
   * message just above it). Show the tag when present, except on role `user`.
   */
  thread?: RemoteThreadTag;
  /** Public web link preview cards resolved on the Mac; omitted when none or disabled. */
  linkPreviews?: RemoteLinkPreview[];
  /** Interactive map card with place pins resolved on the Mac; omitted when none. */
  placeCard?: RemotePlaceCard;
  /** Forecast card for the reply's `weather` block; omitted when none. */
  weatherCard?: RemoteWeatherCard;
  /**
   * Every card under the reply as generic blocks: the main card first, then link cards. When
   * present, draw these instead of `weatherCard`, `placeCard` and `linkPreviews` (kept for older clients).
   */
  cards?: RemoteCardDocument[];
}

/** A Home message's thread tag: the prompt that started its thread. */
export interface RemoteThreadTag {
  /** The prompt's message ID (= `threadID`). */
  id: UUIDString;
  /** The start of the prompt on one line (at most 121 characters; may end with "…"). */
  prompt: string;
}

/** One message in a thread. `user` entries are the user's answers to questions in it. */
export interface RemoteThreadMessage {
  id: UUIDString;
  role: 'assistant' | 'user' | 'handoff' | 'error' | string;
  /** Markdown, at most 4000 characters (may end with "…"). */
  text: string;
  /** Council mode: the model that wrote it. */
  author?: string;
  /** The tab's side of a handoff made in this thread: the tab (or child tab) that did the work. */
  tabID?: UUIDString;
  tabTitle?: string;
}

/** A thread: its prompt, then the messages in it (unrelated ones skipped). */
export interface RemoteThread {
  id: UUIDString;
  /** The full prompt (at most 4000 characters). */
  prompt: { id: UUIDString; text: string };
  /** Oldest first, up to 50 (before `before` when given), each handoff's work in its tab
   * included; the prompt isn't repeated. */
  messages: RemoteThreadMessage[];
  /** Older messages in the thread were left out. */
  hasEarlier: boolean;
  /** Home's own replies, as the prompt's "N Replies" counts them; absent from older Macs. */
  replyCount?: number;
}

/** A queued prompt (session detail only). */
export interface QueuedPrompt {
  id: UUIDString;
  text: string;
  /**
   * Paged responses (`history=recent`): always present (equals `text` without attachments).
   * Full responses: only when attachments replaced the text.
   */
  displayText?: string;
  /** Paged: always present (may be []). Full: only with `displayText`. */
  images?: MessageImageRef[];
  /** The Mac's suggestion while the tab works (`supportsQueuePlans`). */
  plan?: QueuePlan;
  handoffID?: UUIDString;
  handoffSummary?: string;
  dependsOn?: string[];
  isWaitNotice?: boolean;
  waitNoticeTitle?: string;
  mergedCount?: number;
  batchedWithCount?: number;
}

/** Image in a question's `detail` rewritten to a preview (`InputRequestSnapshot.PreviewImage`). */
export interface InputRequestImage {
  id: string;
  altText: string;
}

/**
 * A pending approval, question, secret, login or local action (`InputRequestSnapshot`).
 * Identical shape in session snapshots (`pendingInputs`), GET .../input and background `inputs`.
 */
export interface InputRequest {
  id: UUIDString;
  kind: InputRequestKind;
  /** Who asks (≤160 chars). */
  source: string;
  /** ≤240 chars. */
  title: string;
  /** Markdown for questions. */
  detail: string;
  /** Suggested answers (question). Always present, may be []. */
  choices: string[];
  /** Question accepts text other than `choices`. */
  allowsFreeform: boolean;
  /** Login/local action URL. */
  url?: string;
  /** Device/login code. */
  code?: string;
  /** UnixSeconds. Requests last 600 s by default; expired ones are cancelled by the Mac. */
  expiresAt: UnixSeconds;
  /** Questions with Mac images only: `detail` with previews linked. Sent together with `images`. */
  displayText?: string;
  images?: InputRequestImage[];
}

// MARK: - Sessions (tabs)

/** One active `cantrip schedule wait` owned by a tab, exposed additively on session summaries. */
export interface ActiveWait {
  id: UUIDString;
  title: string;
  detail?: string;
  /** Optional wait deadline (UnixSeconds). */
  until?: UnixSeconds;
  createdAt?: UnixSeconds;
}

/**
 * Session summary: one tab in GET /api/v1/sessions, `home`, POST .../move, GET /ready.
 * Detail responses ({@link RemoteSessionDetail}) carry all of these plus messages and queue.
 */
export interface RemoteSessionSummary {
  id: UUIDString;
  /** Auto title. */
  title: string;
  /** User's name for the tab; "" when none (always present). Show it instead of `title` when non-empty. */
  customTitle: string;
  isLocked: boolean;
  /** The saved Private Local (self-hosted model) tab. */
  isLocalPrivate: boolean;
  /** The Muse tab: the user's Muse chat; everything sent there goes to Muse. Absent from older Macs. */
  isMuse?: boolean;
  isCantripHome: boolean;
  /** Home's background log or one of its hidden runs. */
  isCantripHomeBackground: boolean;
  workdir: string;
  isStreaming: boolean;
  /** An interrupted run can be resumed (POST .../resume). */
  canResume: boolean;
  councilMode: boolean;
  queuedCount: Int;
  /** Stop paused the queue; it waits for POST .../resumeQueue. Missing from Macs whose Stop clears it. */
  queuePaused?: boolean;
  /** Live status line (statusText), e.g. "Waiting for your input"; omitted when none. */
  status?: string;
  /** Delivery notice for the last sent/queued message; omitted when none. */
  deliveryStatus?: string;
  /** Why this tab's queue is held (e.g. waiting on an active wait); omitted when not held. */
  queueHoldReason?: string;
  /** Number of running tab-owned `cantrip schedule wait` waiters; omitted when 0. */
  activeWaitCount?: Int;
  /** Titles of active tab-owned waits holding this tab's queue. */
  activeWaitTitles?: string[];
  /** Structured active `cantrip schedule wait` entries (with optional detail & deadline). */
  activeWaits?: ActiveWait[];
  /** Earliest wait deadline (UnixSeconds) among active tab-owned waits, if any. */
  activeWaitUntil?: UnixSeconds;
  /** True when the host considers this tab in the passive Waiting state (idle with active wait). */
  isWaiting?: boolean;
  /** True while a child tab's branch is merging into this tab's checkout. */
  childMergeHold?: boolean;
  /**
   * Cantrip's own work runs for this tab outside its conversation (a child tab's merge and its pre-merge
   * gates, on the child and the parent it holds; the post-turn gate). Absent from older Macs.
   */
  checksRunning?: boolean;
  /** One short line for it: "Merging · running checks (make check)". */
  checksDetail?: string;
  /** True while an interrupted/failed run holds the queue. */
  queueHeldByFailedRun?: boolean;
  /** Concise 1-line summary of the currently running or interrupted task. */
  currentTaskSummary?: string;
  /** The latest message when it's an error repeating the previous one with no reply between. */
  repeatedErrorMessageID?: UUIDString;
  pendingInputCount: Int;
  /** Always present (may be []). */
  pendingInputs: InputRequest[];
  modelSettingsRevision: string;
  /** The backend this tab runs on: its own (Model Settings → Backend) or the Mac's. Absent on older hosts. */
  backend?: string;
  /** The tab chose its own backend instead of following the Mac's. Absent on older hosts. */
  hasOwnBackend?: boolean;
  /** SHA-256 hex over the summary fields + message/queue mutation tokens. Use as `?revision=`. */
  historyRevision: string;
  /** UnixSeconds. Current run's start while working, else when the latest run finished (or transcript mtime). Omitted for Home/background sessions and tabs that never ran. */
  lastActivityAt?: UnixSeconds;
  /** One line (≤140) about the latest reply; omitted while streaming and for Home/background sessions. */
  preview?: string;

  // Capability flags (all always present on current hosts; absent means an older host).
  supportsPrivateLocalSettings: boolean;
  supportsInputRequests: true;
  supportsChatInputReplies: true;
  /** False for Home/background sessions. */
  supportsTabMetadata: boolean;
  supportsTabReordering: boolean;
  /** The tab can be filed under a section. Absent on hosts without sections. */
  supportsTabSections?: boolean;
  /** The section the tab is filed under; absent shows it under Tabs. */
  sectionID?: string;
  /** Where the tab runs when that isn't the paired Mac, and how a move goes. Absent otherwise. */
  device?: TabDevice;
  /** False for Private Local and Home background sessions. */
  supportsModelSettings: boolean;
  /** True when the backend is Claude, Copilot or Codex. */
  supportsImageAttachments: boolean;
  supportsVideoAttachments: boolean;
  supportsFileAttachments: boolean;
  /** Images, a video and files together in one message. */
  supportsMixedAttachments: true;
  supportsAutoDelivery: true;
  supportsQueuePause?: boolean;
  supportsQueuePauseControl?: boolean;
  supportsQueueRemoval: true;
  supportsQueueSendNow: true;
  supportsQueueEdit?: boolean;
  supportsQueueMerge?: boolean;
  supportsQueueReorder?: boolean;
  supportsTabSteering?: boolean;
  supportsCleanPause?: boolean;
  tabPaused?: boolean;
  tabPausedReason?: string;
  steeredNote?: string;
  steeredAt?: number;
  /** Seatbelt workspace sandbox state (absent on older hosts). */
  supportsSandbox?: boolean;
  sandboxMode?: string;
  sandboxOverride?: string;
  sandboxInherited?: boolean;
  sandboxProjectDefault?: string;
  sandboxVerified?: boolean;
  sandboxViolationCount?: number;
  supportsPagedHistory: true;
  /** False for Home-reserved sessions. */
  supportsStartFresh: boolean;
  /** POST .../resume takes {"messageID"} to continue a failed run from its error message. Absent on older hosts. */
  supportsContinueFromMessage?: boolean;
  /** Failed runs' error messages that offer Continue. */
  continuableMessageIDs?: string[];
  /** POST .../delete-message ({@link DeleteMessageRequest}) is offered on prompts, replies and errors. Absent on older hosts. */
  supportsDeleteMessage?: boolean;
  /**
   * Messages deleted from this tab (from any device). Clients drop them from every cached page and thread.
   * Absent when none.
   */
  deletedMessageIDs?: UUIDString[];
  /** The tab's persistent shell is open to paired clients (…/terminal); false for Private Local. */
  supportsTerminal?: boolean;
  /** A command (the user's or the agent's) is running in that shell. */
  terminalBusy?: boolean;
  /** GET .../commands lists the backend's slash commands and skills. Absent on older hosts: never call it. */
  supportsBackendCommands?: boolean;
  /** Queued messages can run in child tabs (POST .../queue/<id>/fork). Absent on older hosts. */
  supportsChildTabs?: boolean;
  /** Full inline child tab conversations (GET .../children/<id>/conversation). Absent on older hosts. */
  supportsChildConversation?: boolean;
  /** Quote-replying to specific responses (POST .../messages with replyTo). Absent on older hosts. */
  supportsMessageReplies?: boolean;
  /** Queued messages carry `plan`. Absent on older hosts. */
  supportsQueuePlans?: boolean;
  /** Why this tab can't start a child tab now (caps full, a child itself, …). */
  childTabsUnavailableReason?: string;
  /**
   * "@" in this session's composer suggests tabs; a picked one is sent inside `text` as
   * `@[Label](cantrip-tab:<UUID>)` (state/tabMentions). False for Private Local and Home background
   * sessions; absent on older hosts (no mention UI).
   */
  supportsTabMentions?: boolean;
  /** Other tabs' and Home's composers may suggest this tab. Absent: never suggested. */
  mentionable?: boolean;
  /** A running or merging child tab: its parent (listed right before it). */
  parentID?: UUIDString;
  child?: RemoteChildTab;

  // Cantrip Home session only.
  /** Home only: always true there. */
  supportsBackgroundRuns?: true;
  /** Home only: queued jobs + running hidden runs + running tab handoffs. */
  backgroundActiveCount?: Int;
  /** Home only: total pending input requests across live hidden runs. */
  backgroundInputCount?: Int;
  /** Background agents (watchers, parallel requests) still running in this tab; absent when none. */
  backgroundTaskCount?: Int;
  /**
   * Their `subagents[].id`s (`[]` when none); every tab but Home's, absent from older Macs. A cached older reply can
   * still show a finished background agent running, so clients settle any not listed (state/backgroundAgents.ts).
   */
  backgroundTaskIDs?: string[];
  /** Home only: builds holding a slot in the Mac's build queue; absent while the queue is off. */
  buildsRunning?: Int;
  /** Home only: builds waiting for a slot. */
  buildsWaiting?: Int;
}

/** Session with transcript and queue (GET /sessions/<id>, actions, /home). */
export interface RemoteSessionDetail extends RemoteSessionSummary {
  messages: RemoteMessage[];
  queued: QueuedPrompt[];
  /** Paged responses only: ID of the session's first message overall, or "empty". */
  historyStartID?: string;
  /** Paged responses only: older messages exist before `messages[0]`. */
  hasOlderMessages?: boolean;
  /**
   * Paged responses only: UUID of the message immediately preceding `messages[0]` on the host
   * (omitted when `messages[0]` is index 0). Allows gapless stitching even when a large reply
   * causes `recentExchanges` to drop prior exchanges.
   */
  previousMessageID?: string;
  /**
   * Home only: "N Replies" for each prompt whose thread other messages split up, by prompt ID, for the whole
   * conversation (so prompts in older pages stay current). Absent on older hosts.
   */
  threadReplies?: Record<UUIDString, Int>;
}

/** Detail as returned with `history=recent` (what Cantrip Gateway should always request). */
export interface PagedRemoteSessionDetail extends RemoteSessionDetail {
  historyStartID: string;
  hasOlderMessages: boolean;
}

/** `{ session }` wrapper used by every single-session response. */
export interface SessionResponse<S extends RemoteSessionDetail = PagedRemoteSessionDetail> {
  session: S;
}

/** GET /api/v1/sessions/<id>?revision=… and GET /api/v1/home?revision=… (paged mode). */
export type SessionUpdateResponse<S extends RemoteSessionDetail = PagedRemoteSessionDetail> =
  | SessionResponse<S>
  | UnchangedResponse;

/** A hidden Home background run waiting on the user (listed because it is never a tab). */
export interface HomeInputGroup {
  runID: UUIDString;
  /** The run's hidden session; answer via POST /sessions/<sessionID>/input/<requestID>. */
  sessionID: UUIDString;
  label: string;
  requests: InputRequest[];
}

export interface HostMascotProfile {
  name: string;
  activeMascotID: string;
  updatedAt: number;
  revision: string;
}

export interface HostMascotPalette {
  bgTop: string;
  bgBottom: string;
  primary: string;
  secondary: string;
  accent: string;
  eye: string;
  cheek: string;
  ink: string;
}

export interface HostMascotVectorSpec {
  archetype: string;
  earStyle: string;
  eyeStyle: string;
  tailStyle: string;
  markStyle: string;
  accessory: string;
}

export interface HostMascotSummary {
  id: string;
  title: string;
  summary: string;
  kind: string;
  builtIn: boolean;
  revision: string;
  aspectMode: string;
  sparkX: number;
  sparkY: number;
  palette?: HostMascotPalette | null;
  vectorSpec?: HostMascotVectorSpec | null;
  availableStates: string[];
  prompt?: string | null;
}

export interface HostMascotCatalog {
  profile: HostMascotProfile;
  catalogRevision: string;
  packs: HostMascotSummary[];
}

/** GET /api/v1/sessions. */
export interface SessionsListResponse {
  /** Moves when a card starts or stops waiting for approval. Absent on older Macs. */
  approvalsRevision?: string;
  /** Optional private artwork is fetched separately and kept only in memory. */
  privateMascotRevision?: string | null;
  privateMascotError?: string;
  /** Host-synced mascot profile & catalog revision shared across Cantrip & Watch. */
  mascotProfile?: HostMascotProfile | null;
  mascotCatalogRevision?: string | null;
  /** Visible tabs in Mac order (Home and background sessions are not included). */
  sessions: RemoteSessionSummary[];
  /** Hash of the host's embedded web app; browser clients reload when it changes. */
  uiRevision: string;
  /** Present only when Cantrip Home is enabled on the Mac. */
  home?: RemoteSessionSummary;
  /** Present only when non-empty and Home is enabled. Not decoded by the Mac client. */
  homeInputs?: HomeInputGroup[];
  /** Named groups for the tab list, in order. Absent on hosts without sections. */
  sections?: TabSection[];
  supportsTabSections?: boolean;
  /** The cluster's Macs a tab can run on. Absent with a single one. */
  devices?: ClusterDevice[];
  /** The Mac serves its settings manifest (`GET/POST /api/v1/settings`); absent on older Macs. */
  supportsSettings?: boolean;
  /** Moves whenever a Mac setting changes: an open Settings screen reloads the manifest when it differs. */
  settingsRevision?: string;
  /** Mac apps agents use in background windows; absent on older Macs. */
  agentWindows?: number;
}

/** GET /api/v1/ready. */
export interface ReadyResponse {
  status: 'ready';
  sessions: RemoteSessionSummary[];
  supportsSettings?: boolean;
  settingsRevision?: string;
}

/** POST /api/v1/sessions/<id>/move response. */
export interface MoveTabResponse {
  sessions: RemoteSessionSummary[];
  sections?: TabSection[];
}

/** A named group of tabs (the Mac keeps them; `/api/v1/sections`). */
export interface TabSection {
  id: string;
  name: string;
}

export interface TabSectionsResponse {
  sections: TabSection[];
  section?: TabSection;
  sessions?: RemoteSessionSummary[];
}

/** GET /api/v1/sessions/<id>/messages/<messageID>. */
export interface FullMessageResponse {
  message: RemoteMessage;
}

/** GET /api/v1/sessions/<id>/threads/<threadID>?before=<taggedMessageID>. 404 when the prompt is gone. */
export interface ThreadResponse {
  thread: RemoteThread;
}

/** GET /api/v1/sessions/<id>/input. */
export interface InputRequestsResponse {
  requests: InputRequest[];
}

/** POST /api/v1/sessions/<id>/subagents/<agentID>/cancel. */
export interface SubagentCancelResponse {
  cancelled: boolean;
}

// MARK: - Backend slash commands

/** `BackendCommand.kind`. Unknown values are shown like "custom". */
export const BACKEND_COMMAND_KINDS = ['builtin', 'custom', 'skill', 'cantrip'] as const;
export type BackendCommandKind = (typeof BACKEND_COMMAND_KINDS)[number];

/** "runs": the backend runs it; "cantrip": Cantrip's own equivalent (see `note`); "unavailable": can't run from Cantrip. */
export const BACKEND_COMMAND_AVAILABILITIES = ['runs', 'cantrip', 'unavailable'] as const;
export type BackendCommandAvailability = (typeof BACKEND_COMMAND_AVAILABILITIES)[number];

/** One slash command, custom command or skill of the tab's backend. Unlike most types here, absent values may be `null`. */
export interface BackendCommand {
  /** Without the leading slash: what the user types after "/". */
  name: string;
  /** One line (may be long). */
  description: string;
  kind: BackendCommandKind | string;
  /** Short display label ("Copilot", "Project", "Personal", "System", …). */
  source: string;
  /** Argument hint shown after the name, e.g. "prompt" or "[on|off]". */
  inputHint?: string | null;
  /** The command needs text after it. */
  requiresInput: boolean;
  aliases?: string[] | null;
  /** Exact composer text when chosen (usually "/name ", Codex skills "$name "). Never build it. */
  insert: string;
  availability: BackendCommandAvailability | string;
  /** Why it's unavailable, or how Cantrip handles it. */
  note?: string | null;
  /** Client action for "cantrip" rows: "modelSettings" opens the tab's model settings. Unknown: insert. */
  action?: string | null;
}

/** GET /api/v1/sessions/<id>/commands[?refresh=true] (sessions with `supportsBackendCommands`; 404 for unknown sessions). */
export interface BackendCommandsResponse {
  /** Cantrip backend label of the tab ("Copilot", "Claude Code", "Codex", …). Display only. */
  backend: string;
  /** The tab folder the list was discovered for. */
  workdir: string;
  /** Changes whenever the list changes. */
  revision: string;
  /** One line to show when the list is empty or partial. */
  status?: string | null;
  /** Host order (kept for equal match scores). */
  commands: BackendCommand[];
}

// MARK: - Session requests

/** Query parameters understood by session-returning routes. */
export interface HistoryQuery {
  /** Enables paged history, `{unchanged:true}` and `recentExchanges`. The Mac sends it on EVERY request. */
  history?: 'recent';
  /** 1–3 (400 otherwise): return complete last N user→reply exchanges. The Mac sends 3 on session reads and mutations. Ignored with `before`. */
  recentExchanges?: 1 | 2 | 3;
  /** GET /sessions/<id> and /home: the cached `historyRevision`; match → `{unchanged:true}`. Ignored with `before`. */
  revision?: string;
  /** GET /sessions/<id>: older page ending before this message UUID. 409 if the message is gone. */
  before?: UUIDString;
}

/** One inline image (`CantripMessageBody.ImageUpload`): base64 JPEG ≤1 MiB, 1–2048 px per side. */
export interface ImageUpload {
  data: Base64String;
}

/**
 * POST /api/v1/sessions/<id>/messages body (`CantripMessageBody`). Absent optionals are omitted.
 * Rules (server): `text` required (may be "" when images/video/files are attached); ≤4 images;
 * ≤5 unique `fileIDs`; attachments refused for prompts starting with "!" or "/"; `inputRequestID`
 * requires mode "auto" and a pending, unexpired `question` of this session.
 */
export interface SendMessageRequest {
  text: string;
  /** Defaults to "auto" when omitted. The Mac always sends it. */
  mode: DeliveryMode;
  images?: ImageUpload[];
  /** A completed (and prepared) video upload ID. */
  videoID?: UUIDString;
  /** Completed file upload IDs. Omit (never []) when none. */
  fileIDs?: UUIDString[];
  /** Answer this pending question in chat instead of sending a new prompt. */
  inputRequestID?: UUIDString;
  /** Explicit quote-reply to a specific earlier response. */
  replyTo?: SendMessageReplyRef;
  /** Where this PC is (Settings › Location); omitted while sharing is off. */
  location?: ClientLocation;
  /** Client-generated UUID for weak-signal idempotent sends (retrying the same prompt never duplicates it). */
  clientMessageID?: UUIDString;
}

/** POST …/messages `location` (sessions with `supportsClientLocation`). */
export interface ClientLocation {
  latitude: number;
  longitude: number;
  label?: string;
  accuracy?: number;
  precise: boolean;
  timeZone: string;
  /** Seconds since the fix; the Mac ignores one older than 15 minutes. */
  age: number;
  device: string;
}

/**
 * POST /api/v1/sessions/<id>/delete-message body (sessions with `supportsDeleteMessage`). The Mac deletes the whole
 * exchange: the prompt and its reply/replies. 200 → {@link SessionResponse}; `{error}` with 400, 404 (no longer in
 * the conversation) or 409 (the tab is working).
 */
export interface DeleteMessageRequest {
  messageID: UUIDString;
}

export interface TabDevice {
  /** Absent while a tab of the paired Mac is moving or couldn't move. */
  id?: string;
  name?: string;
  online?: boolean;
  state?: "moving" | "failed";
  /** The device it is moving to, or couldn't move to. */
  to?: string;
  message?: string;
}

export interface ClusterDevice {
  id: string;
  name: string;
  /** In the tab list: the paired Mac. In a tab's choices: where the tab runs. */
  current?: boolean;
  eligible?: boolean;
  reason?: string;
}

/** GET /api/v1/sessions/<id>/placement. */
export interface TabPlacementResponse {
  devices: ClusterDevice[];
  moving?: boolean;
  /** It still works where it is, until its next step: choosing that device calls the move off. */
  canStay?: boolean;
  /** Why the tab stays where it is, whichever device is picked. */
  reason?: string;
}

/** POST /api/v1/sessions/<id>/metadata. At least one key; no other keys. */
export interface TabMetadataUpdateRequest {
  /** Whitespace-collapsed, ≤80 chars; "" clears the custom title. */
  customTitle?: string;
  isLocked?: boolean;
}

/** POST /api/v1/sessions/<id>/move. Exactly these keys. */
export interface MoveRequest {
  targetID: UUIDString;
  placement: Placement;
}

/** POST /api/v1/sessions/<id>/input/<requestID>. Keys ⊆ {decision, text}; `decision` required. */
export interface InputAnswerRequest {
  decision: InputDecision;
  /** Only with `submit`. ≤8192 UTF-8 bytes. Body ≤12000 bytes. */
  text?: string;
}

// MARK: - Uploads (files and videos)

/** Query for PUT /api/v1/sessions/<id>/files/<uploadID> (all required; values percent-encoded). */
export interface FileChunkQuery {
  /** Byte offset of this chunk; must equal the Mac's `receivedBytes` (or repeat an identical earlier chunk). */
  offset: Int;
  /** 1 … 104857600 (100 MiB). */
  totalBytes: Int;
  /** Display name, 1–160 chars, no control characters. */
  name: string;
  /** SHA-256 of the whole file, lowercase hex. */
  sha256: HexSHA256;
}

/** Query for PUT /api/v1/sessions/<id>/videos/<uploadID> (all required). */
export interface VideoChunkQuery extends FileChunkQuery {
  /** "mov" or "mp4". */
  format: 'mov' | 'mp4';
}

/** `RemoteFileUpload` manifest (GET/PUT .../files/<uploadID>). */
export interface FileUploadStatus {
  totalBytes: Int;
  name: string;
  sha256: HexSHA256;
  receivedBytes: Int;
  /** Claimed by a sent message. */
  claimed: boolean;
}

/** `RemoteVideoUpload` manifest (GET/PUT .../videos/<uploadID>). */
export interface VideoUploadStatus extends FileUploadStatus {
  format: 'mov' | 'mp4';
}

export interface FileUploadResponse {
  upload: FileUploadStatus;
}

export interface VideoUploadResponse {
  upload: VideoUploadStatus;
}

/** POST /api/v1/sessions/<id>/videos/<uploadID>/prepare. */
export interface VideoPrepareResponse {
  ready: true;
}

// MARK: - Model settings and Private Local

/** Empty strings mean "use default". */
export interface ModelSelection {
  model: string;
  effort: string;
  /** "", "default" or "long_context" (or another tier listed by the model). */
  contextTier: string;
}

/** `CopilotModelInfo`. */
export interface ModelOption {
  id: string;
  /** What to show for it: an ACP profile's name, or Claude Code's "opus — Opus 5.5". Missing = show the id. */
  displayName?: string;
  contextWindow?: Int;
  maxOutputTokens?: Int;
  /** Omitted = unknown; [] = effort unsupported. */
  reasoningEfforts?: string[];
  contextTiers?: string[];
  defaultContextPromptTokens?: Int;
  longContextPromptTokens?: Int;
}

/** GET/POST /api/v1/usage-fallback (`UsageFallbackSnapshot`): the Mac-wide backups a run moves through, in
 * order, at a usage limit. Each is a backend with the model and effort it runs; a backend can be listed
 * again with another model (the Mac's own backend too, with a model other than its own). */
export interface UsageFallbackSnapshot {
  /** The chain's first entry, "" when off; all a Mac from before the chain sends. */
  backend: string;
  /** The chain's backends in the order tried (a backend twice when it's listed twice); missing from Macs before the chain. */
  backends?: string[];
  /** The chain with each backup's model and effort ("" = default); missing from Macs before backup models. */
  entries?: UsageFallbackEntry[];
  /** The Mac's own backend. */
  primary: string;
  /** Backends to add, never the Mac's own (see `primaryChoice`). */
  choices: UsageFallbackChoice[];
  /** The Mac's own backend, to list it again with another of its models; null or missing when it has no model
   * picker, and missing from Macs before per-model backups. */
  primaryChoice?: UsageFallbackChoice | null;
  /** Whole backends at their limit. */
  limited: UsageFallbackLimited[];
  /** Model quotas at their limit, whose backend's other models still run; missing from Macs before per-model backups. */
  limitedModels?: UsageFallbackLimitedModel[];
  revision: string;
}

/** A backup: "" model or effort = the backend's default. The other fields are read-only (Macs from before
 * per-model backups don't send them, nor take them back). */
export interface UsageFallbackEntry {
  backend: string;
  model: string;
  effort: string;
  /** "Antigravity · Gemini 4 Argon (High) · high", as the run's notes name it. */
  label?: string;
  /** ISO-8601, when this backup's backend or model is at its limit. */
  limitedUntil?: ISO8601String;
  /** "8:00 PM". */
  limitedUntilLabel?: string;
}

/** What POST `entries` sends for each backup. */
export type UsageFallbackEntryChange = Pick<UsageFallbackEntry, "backend" | "model" | "effort">;

/** Efforts the model accepts: [] when it takes none, missing (or null) when unknown. */
export interface UsageFallbackModel { id: string; label: string; efforts?: string[] | null }

export interface UsageFallbackChoice {
  id: string;
  label: string;
  /** Models a backup on this backend can use; missing (or null) when it always runs its default. */
  models?: UsageFallbackModel[] | null;
  /** Efforts for its default model. */
  defaultEfforts?: string[] | null;
  /** The Mac's own model for this backend, which "Default" means, as the pickers name it. */
  defaultModel?: string | null;
  /** The ID of the model "" (default) runs, to tell a backend's entries apart; missing when only the CLI knows it. */
  defaultModelID?: string | null;
}

export interface UsageFallbackLimited { backend: string; until: ISO8601String; untilLabel: string }

/** One model quota at its limit (Claude's weekly Opus limit, an Antigravity model group). */
export interface UsageFallbackLimitedModel {
  backend: string;
  /** "opus", "argon", "gemini", "claude-gpt", … */
  scope: string;
  /** "Opus models", "Gemini 4 Argon". */
  label: string;
  until: ISO8601String;
  untilLabel: string;
}

/** POST /api/v1/usage-fallback, always with the revision loaded (stale → 409). `entries` replaces the chain;
 * `backends` (Macs before backup models) its order, `backend` (Macs before the chain) its first entry. */
export type UsageFallbackRequest =
  | { revision: string; entries: UsageFallbackEntryChange[] }
  | { revision: string; backends: string[] }
  | { revision: string; backend: string }
  | { revision: string; resetLimits: true };

/** A backend a tab can run on instead of the Mac's (`TabBackendChoice`). */
export interface TabBackendChoice {
  /** The backend's name, as the usage-fallback API spells it ("Claude Code"). */
  id: string;
  label: string;
  /** False when its CLI isn't installed on the Mac. */
  available: boolean;
  /** Why it may not run now: not installed, signed out, at its usage limit. */
  note?: string | null;
}

/** GET/POST /api/v1/sessions/<id>/model-settings (`SessionModelSettingsSnapshot`); GET `?backend=<id>` (or `mac`)
 * returns the settings the tab would have on that backend, saving nothing (its `revision` stays the tab's). The
 * backend fields are missing from Macs before tab backends. */
export interface ModelSettingsSnapshot {
  /** The backend these settings are for: the tab's, or the one asked about. */
  backend?: string;
  /** The tab's own backend; missing when it follows the Mac's. */
  ownBackend?: string;
  /** The Mac-wide backend. */
  macBackend?: string;
  /** What the tab can run on besides the Mac's backend; empty when it can't choose (Cantrip Home). */
  backends?: TabBackendChoice[];
  /** Why the backend can't change now (the tab is working, Council mode). */
  backendUnavailableReason?: string;
  /** Effective selection (override or defaults). */
  selection: ModelSelection;
  /** Mac defaults. */
  defaults: ModelSelection;
  usesDefaults: boolean;
  /** Echo back in POST; mismatch → 409. */
  revision: string;
  /** Who chooses the model: "pinned", "inherited", "tier" or "default" (newer Macs). */
  routing?: string;
  /** Smart tier routing chooses this tab's model per turn. */
  routed?: boolean;
  /** "Pinned by you", "Routed · Mac default", for the picker. */
  routingLabel?: string;
  models: ModelOption[];
  fileDefaultModel?: string;
  fileDefaultContextTier?: string;
  /** Why changes are refused now (busy, non-Copilot backend, Council mode). */
  unavailableReason?: string;
  catalogError?: string;
  /** Catalog refresh in flight; the Mac re-reads every 1 s (≤30 times). */
  isRefreshing: boolean;
}

/** A tab's backend in a model settings POST: a `TabBackendChoice` id, or null to follow the Mac's. Omitted keeps it. */
export type TabBackendChange = string | null;

/** POST model-settings to use Mac defaults: exactly these keys (`backend` only to change it). */
export interface ModelSettingsUseDefaultsRequest {
  revision: string;
  usesDefaults: true;
  backend?: TabBackendChange;
}

/** POST model-settings with an override: exactly these keys (strings, may be ""; `backend` only to change it),
 * checked against the models of the backend the tab then runs on. */
export interface ModelSettingsOverrideRequest extends ModelSelection {
  revision: string;
  usesDefaults: false;
  backend?: TabBackendChange;
}

/** POST model-settings with only a backend: the tab runs the model it last picked there (or the Mac's). */
export interface ModelSettingsBackendRequest {
  revision: string;
  backend: TabBackendChange;
}

export type ModelSettingsUpdateRequest = ModelSettingsUseDefaultsRequest | ModelSettingsOverrideRequest | ModelSettingsBackendRequest;

/** `PrivateLocalAPI`: the wire API the self-hosted server speaks. */
export type PrivateLocalAPI = "ollama" | "openai";

/** `PrivateLocalConfiguration`. */
export interface PrivateLocalConfiguration {
  /** Ollama's base, e.g. "http://127.0.0.1:11434", or an OpenAI-compatible base ending in /v1. */
  baseURL: string;
  model: string;
  /** Integer tokens (sent to Ollama only; OpenAI-compatible servers set their own). */
  contextWindow: Int;
  systemPrompt: string;
  /** Absent from Macs that predate the choice (they speak Ollama); omit it when saving to them. */
  api?: PrivateLocalAPI;
  /** Read-only tools; absent from Macs that predate them (omit it when saving to them). */
  tools?: PrivateLocalTools;
}

/** `PrivateLocalToolSettings`: `servers` absent means every available server. */
export interface PrivateLocalTools {
  enabled: boolean;
  servers?: string[];
}

/** `PrivateLocalToolServer`: one server's read-only tools (GET …/private-tools). */
export interface PrivateLocalToolServer {
  name: string;
  tools: string[];
  excluded: string[];
  onDemand: boolean;
  tokens: Int;
  service?: string;
  problem?: string;
  blocked: boolean;
}

/** GET /api/v1/sessions/<privateLocalID>/private-tools[?refresh=1] */
export interface PrivateLocalToolsResponse {
  servers: PrivateLocalToolServer[];
}

/** GET/POST /api/v1/sessions/<privateLocalID>/private-settings. */
export interface PrivateLocalSettingsSnapshot {
  configuration: PrivateLocalConfiguration;
  revision: string;
  unavailableReason?: string;
}

/** POST private-settings: exactly {revision, configuration} with all four configuration keys, plus `api` and `tools` when the Mac sent them. */
export interface PrivateLocalUpdateRequest {
  revision: string;
  configuration: PrivateLocalConfiguration;
}

/** GET /api/v1/sessions/<privateLocalID>/private-models?baseURL=…[&api=…] */
export interface PrivateLocalModelsResponse {
  models: string[];
}

// MARK: - Cantrip Home: tasks

/** Wall-clock time `{hour, minute}` (decoder also accepts "HH:mm"). */
export interface HomeScheduleTime {
  hour: Int;
  minute: Int;
}

/** `CantripHomeSchedule`. */
export interface HomeSchedule {
  /** A kind newer than this client may arrive; show `summary`, which covers every kind. */
  kind: HomeScheduleKind;
  /** Human summary written by the Mac, e.g. "Weekdays at 9:00 AM", "Last day of every month at 9:30 PM". */
  summary: string;
  /** IANA zone ID. */
  timeZone: string;
  /** AppleReferenceSeconds. `once`: when; `interval`: baseline. */
  startAt?: AppleReferenceSeconds;
  /** `interval`: 5 … 525600. */
  intervalMinutes?: Int;
  /** `weekdays`: 1 = Sunday … 7 = Saturday (Gregorian `weekday`). */
  weekdays?: Int[];
  /** Earliest daily run time (kept for older clients). */
  hour?: Int;
  minute?: Int;
  /** `weekdays`/`monthly`: every daily run time, earliest first (newer hosts; not decoded by the Mac client). */
  times?: HomeScheduleTime[];
  /**
   * `monthly`: the day of the month, or `'last'`. Days a month doesn't have (29–31) run on its last day.
   * Present only on monthly schedules, which arrive with `kind: 'weekdays'`.
   */
  monthDay?: Int | 'last';
}

/** A finished run in a task's history (newest first, ≤20). */
export interface HomeTaskRun {
  id: UUIDString;
  /** AppleReferenceSeconds. */
  startedAt: AppleReferenceSeconds;
  /** AppleReferenceSeconds. */
  finishedAt: AppleReferenceSeconds;
  /** "succeeded" | "failed" | "cancelled" | … */
  status: string;
  summary: string;
  /** The model the run used (newer hosts). */
  model?: string;
  /** Cards the run's reply ended with, resolved on the Mac (newer hosts; omitted when none). */
  cards?: RemoteCardDocument[];
}

export interface HomeTaskField {
  key: string;
  label: string;
  kind: HomeFieldKind;
  required: boolean;
  /** `choice` options. JSON may carry this key absent. */
  options?: string[];
}

export interface HomeTaskListGroup {
  title: string;
  /** `groupField` choice values in this section. */
  values: string[];
  /** Starts collapsed (per-device expansion). */
  collapsed?: boolean;
}

export interface HomeTaskListPresentation {
  titleField: string;
  subtitleFields: string[];
  badgeField?: string;
  /** A `date`/`dateTime` field shown on rows. */
  dateField?: string;
  /** A `choice` field that splits the list into sections. */
  groupField?: string;
  groups?: HomeTaskListGroup[];
}

export interface HomeTaskDetailSection {
  title?: string;
  fields: string[];
}

/**
 * A workspace record. `values` are strings keyed by field key; by kind:
 * number → decimal text; boolean → "true"/"false"; date → "YYYY-MM-DD"; dateTime → ISO-8601;
 * choice → one of `options`; url → http(s) URL; text/longText → any (≤4000 chars).
 */
export interface HomeTaskRecord {
  id: UUIDString;
  values: Record<string, string>;
  /** AppleReferenceSeconds. */
  createdAt: AppleReferenceSeconds;
  /** AppleReferenceSeconds. */
  updatedAt: AppleReferenceSeconds;
}

/**
 * A card the Mac builds from a workspace's records (`CantripHomeTaskCardSpec`, newer hosts): `list` cards
 * arrive in {@link HomeTasksSnapshot.workspaceCards}; `weather` and `map` cards from
 * `GET /api/v1/home/tasks/<task>/records/<record>/cards`. Clients only read `kind`.
 */
export interface HomeTaskCardSpec {
  /** "list", "weather" or "map" (others may come later). */
  kind: string;
  title?: string;
  dateField?: string;
  endDateField?: string;
  placeField?: string;
  nearField?: string;
  trailingField?: string;
  withinDays?: Int;
  includeOverdue?: boolean;
  filter?: Record<string, string[]>;
  limit?: Int;
}

export interface HomeTaskWorkspace {
  /** Singular noun, e.g. "Package". */
  recordLabel: string;
  recordLabelPlural?: string;
  /** SF Symbol name. */
  icon: string;
  fields: HomeTaskField[];
  list: HomeTaskListPresentation;
  detailSections: HomeTaskDetailSection[];
  records: HomeTaskRecord[];
  /** Cards built from the records (newer hosts; omitted when none). */
  cards?: HomeTaskCardSpec[];
}

/** `CantripHomeTask`. */
export interface HomeTask {
  id: UUIDString;
  title: string;
  prompt: string;
  schedule: HomeSchedule;
  /** `false` = manual task (schedule is a placeholder). Omitted means scheduled. */
  hasSchedule?: boolean;
  workspace?: HomeTaskWorkspace;
  /** false = paused. */
  enabled: boolean;
  /** AppleReferenceSeconds. */
  createdAt: AppleReferenceSeconds;
  /** AppleReferenceSeconds. */
  updatedAt: AppleReferenceSeconds;
  /** AppleReferenceSeconds. */
  nextRunAt?: AppleReferenceSeconds;
  /** AppleReferenceSeconds. */
  lastRunAt?: AppleReferenceSeconds;
  state: HomeTaskState;
  activeRunID?: UUIDString;
  runs: HomeTaskRun[];
  /** Task IDs whose due runs finish first. */
  runsAfter?: UUIDString[];
  /** Wait limit for `runsAfter` (default 30). */
  runsAfterTimeoutMinutes?: Int;
  /** The task's own Copilot model and effort; omitted runs on Home's model. */
  model?: string;
  effort?: string;
}

/** GET /api/v1/home/tasks (changed) and POST .../tasks/<id>/move. */
export interface HomeTasksSnapshot {
  tasks: HomeTask[];
  /** Store revision; shared with the artifacts list. */
  revision: string;
  /** Mac storage problem; when set, the server never answers `unchanged`. */
  error?: string;
  supportsReordering: true;
  /** Task ID → the `list` cards built from its workspace's records (newer hosts; omitted when none). */
  workspaceCards?: Record<UUIDString, RemoteCardDocument[]>;
  /** The Mac answers `GET /api/v1/home/tasks/<task>/records/<record>/cards`. */
  supportsRecordCards?: true;
  /** The Mac serves Views (`/api/v1/home/views`); clients show them only then. */
  supportsViews?: true;
}

// MARK: - Cantrip Home: views (docs/views.md)

/** A view's summary: the list's rows and the `view` of a view answer. Times are ISO 8601 (Apple reference seconds are read too). */
export interface HomeViewSummary {
  id: string;
  name: string;
  subtitle?: string | null;
  /** SF Symbol name. */
  icon?: string | null;
  pinned: boolean;
  /** Reads a private server: shown with a lock. */
  private: boolean;
  /** Its source kinds ("records", "tasks", "tool", "run", "checked"). */
  sources?: string[];
  createdAt?: ISO8601String | number;
  updatedAt?: ISO8601String | number;
  /** When its data was last read. */
  refreshedAt?: ISO8601String | number | null;
  refreshing?: boolean;
  problems?: string[];
}

/** GET /api/v1/home/views (changed): pinned first, then newest. */
export interface HomeViewsSnapshot {
  views: HomeViewSummary[];
  revision: string;
  supportsViewActions?: boolean;
}

/** GET /api/v1/home/views?revision=<same>. */
export interface HomeViewsUnchanged {
  unchanged: true;
  revision: string;
}

export type HomeViewsResponse = HomeViewsSnapshot | HomeViewsUnchanged;

/** GET /api/v1/home/views/<id> and POST …/<id>/refresh: the view resolved into an ordinary card. */
export interface HomeViewResponse {
  view: HomeViewSummary;
  card: RemoteCardDocument;
  /** Seconds until the client fetches it again while it stays open. */
  refreshAfter?: Int;
}

/** POST /api/v1/home/views/<id>/actions/<action id> `{"confirmed": true}`. */
export interface HomeViewActionResponse {
  /** "open" (open `url`), "record" (show `taskID`/`recordID`), "started" (`message`), "refreshed" (`view`, `card`) or "sent" (Home's chat). */
  result: string;
  url?: string;
  taskID?: string;
  recordID?: string;
  message?: string;
  view?: HomeViewSummary;
  card?: RemoteCardDocument;
}

/** GET /api/v1/home/tasks/<taskID>/records/<recordID>/cards: a record's live weather and map cards. */
export interface HomeTaskRecordCardsResponse {
  /** Empty when the workspace has no weather or map card, or the record names no place. */
  cards: RemoteCardDocument[];
  /** Seconds until the client should ask again while the record stays open. */
  refreshAfter?: Int;
}

/** GET /api/v1/home/tasks?revision=<same>. */
export interface HomeTasksUnchanged {
  unchanged: true;
  revision: string;
}

export type HomeTasksResponse = HomeTasksSnapshot | HomeTasksUnchanged;

/** PATCH /api/v1/home/tasks/<id>: non-empty subset of these keys (body ≤16 KiB). Returns {@link HomeTask}. */
export interface HomeTaskUpdateRequest {
  title?: string;
  prompt?: string;
  /** false pauses, true resumes. */
  enabled?: boolean;
}

/** POST/PATCH /api/v1/home/tasks/<id>/records[/<recordID>] (body ≤64 KiB). Returns {@link HomeTask}. */
export interface HomeTaskRecordUpdateRequest {
  values: Record<string, string>;
}

// MARK: - Cantrip Home: upcoming (docs/cantrip-home.md "Upcoming")

/** One thing set to run later (`HomeUpcoming.Item.json`). */
export interface HomeUpcomingItem {
  /** Opaque ("step:…", "task:…", "mac:…"): sent back as-is to cancel or resume. */
  id: string;
  kind: "task" | "step" | "wait" | "job" | "macJob" | string;
  title: string;
  detail?: string;
  /** Unix seconds (since 1970, not Apple's epoch). */
  nextRunAt?: number;
  /** "Once", "Daily at 3:00 AM", "Every 15 minutes", "Waiting, until Fri Nov 20, 9:50 AM", "Running for 8 h". */
  schedule: string;
  /** Who set it up: a tab's title, "Cantrip Home", "This Mac". */
  owner: string;
  ownerTabID?: string;
  state: "scheduled" | "waiting" | "paused" | string;
  group: "next" | "waiting" | "repeating" | "paused" | string;
  /** "Cancel", "Stop" or "Pause"; absent when it can't be cancelled from here. */
  cancelLabel?: string;
  /** The question to ask first, naming what will stop. */
  confirm?: string;
  canResume: boolean;
}

/** GET /api/v1/home/upcoming (changed), and POST …/cancel or …/resume with the `message` saying what happened. */
export interface HomeUpcomingSnapshot {
  items: HomeUpcomingItem[];
  revision: string;
  message?: string;
}

// MARK: - Cantrip Home: artifacts

/** `CantripHomeArtifact`. */
export interface HomeArtifact {
  id: UUIDString;
  title: string;
  /** Path under Home's artifacts folder (use its extension for saved files). */
  relativePath: string;
  /** Usually a {@link HomeArtifactKind}; Home may supply another lowercase string. */
  kind: string;
  mimeType: string;
  /** Bytes (≤20 MiB). */
  size: Int;
  /** AppleReferenceSeconds (file modification time when saved). */
  createdAt: AppleReferenceSeconds;
}

/** GET /api/v1/home/artifacts (changed). */
export interface HomeArtifactsSnapshot {
  artifacts: HomeArtifact[];
  /** Same store revision as the tasks list. */
  revision: string;
  /** The Mac streams original files (`…/<id>/file`) and folder zips (`…/<id>/folder`). */
  supportsDownloads?: boolean;
}

export interface HomeArtifactsUnchanged {
  unchanged: true;
  revision: string;
}

export type HomeArtifactsResponse = HomeArtifactsSnapshot | HomeArtifactsUnchanged;

/** GET /api/v1/home/artifacts/<id>. */
export interface HomeArtifactDataResponse {
  artifact: {
    id: UUIDString;
    title: string;
    mimeType: string;
  };
  /** Base64 file bytes (≤20 MiB decoded). */
  data: Base64String;
}

/** GET /api/v1/home/artifacts/<id>/thumbnail (images and videos only; 404 otherwise). */
export interface HomeArtifactThumbnailResponse {
  /** Base64 JPEG, ≤600 px per side, ≤512 KiB. */
  data: Base64String;
  width: Int;
  height: Int;
  /** Videos only. */
  durationSeconds?: number;
}

// MARK: - Cantrip Home: background runs

/** A handoff inside a background run (`CantripHomeBackgroundSnapshot.Handoff`). */
export interface HomeBackgroundHandoff {
  id: UUIDString;
  tabID: UUIDString;
  tabTitle: string;
  summary: string;
  /** ≤600 chars. */
  prompt: string;
  status: DelegationStatus;
  /** UnixSeconds (unlike the run's own dates). */
  startedAt: UnixSeconds;
  /** UnixSeconds. */
  finishedAt?: UnixSeconds;
  latestStatus?: string;
  result?: string;
  error?: string;
}

/** `CantripHomeBackgroundSnapshot.Run`. */
export interface HomeBackgroundRun {
  id: UUIDString;
  kind: HomeRunKind;
  label: string;
  taskID?: UUIDString;
  /** AppleReferenceSeconds. */
  startedAt: AppleReferenceSeconds;
  /** AppleReferenceSeconds. */
  finishedAt?: AppleReferenceSeconds;
  /** See {@link HomeRunStatus}; "running" is live. */
  status: string;
  summary: string;
  /** Live hidden run's session (only while stoppable and not routed to a tab). */
  sessionID?: UUIDString;
  incidentID?: UUIDString;
  route: HomeRunRoute;
  /** Duplicate triggers folded into this run. */
  repeats?: Int;
  handoffs: HomeBackgroundHandoff[];
  /** This run's live status, e.g. "Needs your input", "Waiting on a background task", "Working in <tab>". */
  activity?: string;
  canStop: boolean;
  /** Pending requests of a live hidden run (omitted when none). */
  inputs?: InputRequest[];
  /** The model a hidden run used (newer hosts). */
  model?: string;
  /** Cards the finished run's reply ended with, resolved on the Mac (newer hosts; omitted when none). */
  cards?: RemoteCardDocument[];
}

/** A job waiting to start. */
export interface HomeBackgroundQueuedRun {
  id: UUIDString;
  kind: HomeRunKind;
  label: string;
  taskID?: UUIDString;
  /** Why it waits (e.g. for `runsAfter` or parallel limit). */
  reason?: string;
  /** AppleReferenceSeconds. */
  dueAt?: AppleReferenceSeconds;
  repeats?: Int;
}

/** GET /api/v1/home/background and POST /api/v1/home/background/<runID>/stop. */
export interface HomeBackgroundSnapshot {
  /** Home's background log session ID (openable via GET /sessions/<id>, never listed). */
  sessionID: UUIDString;
  runs: HomeBackgroundRun[];
  queued: HomeBackgroundQueuedRun[];
  /** Legacy: the one hidden run's activity when exactly one runs. */
  activity?: string;
  revision: string;
  /** Default 3. */
  maxParallel: Int;
  runningCount: Int;
  supportsStop: true;
  /** The Mac's long jobs: the build queue ("Heavy builds take turns") and other long work; absent while the queue is off and nothing runs. */
  builds?: BuildQueueSnapshot;
  /** Tabs with background agents still running, in tab order; absent when none. */
  tabTasks?: TabBackgroundTasks[];
  /** Multi-device compute fleet telemetry; absent when no fleet workers are configured. */
  fleet?: FleetSnapshot;
}

export interface FleetWorkerSnapshot {
  id: string;
  label: string;
  transport: "local" | "ssh";
  os: "macos" | "windows" | "linux";
  arch: string;
  state: "online" | "offline" | "busy-protected" | "saturated" | "disabled";
  capabilities: string[];
  maxSlots: Int;
  activeSlots: Int;
  cores: Int;
  totalRAMGB: number;
  freeRAMGB: number;
  freeDiskGB: number;
  cpuIdlePct: number;
  headroomScore: number;
  protectedProcess?: string;
  backoffUntil?: UnixSeconds;
  note?: string;
  probedAt: UnixSeconds;
}

export interface FleetSnapshot {
  workers: FleetWorkerSnapshot[];
  generatedAt: UnixSeconds;
  onlineCount: Int;
  totalCount: Int;
}

/** A tab's running background agents, each as its replies list them. */
export interface TabBackgroundTasks {
  tabID: UUIDString;
  tabTitle: string;
  tasks: RemoteSubagent[];
}

/** One of the Mac's long jobs: a build in the build queue, or other long work (`kind` "job", source
 * "other" when no tab started it). `since` is UnixSeconds: when it got its slot, started waiting or started. */
export interface BuildQueueBuild {
  pid: Int;
  title: string;
  source: "tab" | "child" | "ci" | "background" | "other";
  since: number;
  tabID?: UUIDString;
  tabTitle?: string;
  /** A CI job's "repo · workflow". */
  job?: string;
  kind?: "job";
  state?: "running" | "waitingOnDisk" | "idle" | "paused";
  project?: string;
  /** What it's doing now. */
  step?: string;
  logFile?: string;
  logLine?: string;
  logUpdatedAt?: number;
  /** Percent of the whole Mac, memory in bytes, processes in its group. */
  cpu?: number;
  memory?: number;
  processes?: Int;
  /** Its steps and the one it's on, when the Mac knows them (its log's `[3/6] Name` lines, or the
   * commands its shell runs one after another). */
  pipeline?: BuildQueuePipeline;
}

/** A job's steps: names in order ("" for one it hasn't named yet), the one it's on (from 1; those
 * before it are done) and how far that one is (0...1) when its log prints a percentage. */
export interface BuildQueuePipeline {
  steps: string[];
  current: Int;
  fraction?: number;
}

export interface BuildQueueSnapshot {
  enabled: boolean;
  /** The Builds at once setting. */
  slots: Int;
  /** Builds that may run now: 1 while the Mac is busy or short of memory. */
  limit: Int;
  /** Why `limit` is below `slots`. */
  reason?: string;
  running: BuildQueueBuild[];
  waiting: BuildQueueBuild[];
}

// MARK: - Cantrip Home: OTA builds

/** One published iOS build on the Mac's install page. */
export interface OTABuild {
  /** "<bundle id>/<build folder>"; icon at GET /home/builds/<part0>/<part1>/icon. */
  id: string;
  bundleID: string;
  title: string;
  version: string;
  build: string;
  note?: string;
  hasIcon: boolean;
  size?: Int;
  sizeLabel?: string;
  profileName?: string;
  profileKind?: string;
  /** Free-form string from build metadata. */
  profileExpires?: string;
  /** AppleReferenceSeconds. */
  publishedAt: AppleReferenceSeconds;
  publishedLabel?: string;
  sourceCommit?: string;
  /** https manifest (tailnet-only). */
  manifestURL: string;
  /** itms-services:// link (iOS only). */
  installURL: string;
}

export interface OTAApp {
  /** Page key the builds share. */
  id: string;
  title: string;
  bundleID: string;
  /** Newest first. */
  builds: OTABuild[];
}

/** GET /api/v1/home/builds. */
export interface OTABuildsSnapshot {
  apps: OTAApp[];
  pageURL?: string;
  /** False when the Mac has no install page folder. */
  available: boolean;
  /** Unreadable build folders. */
  skipped: Int;
  revision: string;
}

/** GET /api/v1/home/builds/<bundle>/<folder>/icon (404 when none). */
export interface OTABuildIconResponse {
  /** Base64 PNG, ≤2 MiB. */
  data: Base64String;
  mimeType: 'image/png';
}

// MARK: - MCP Apps

/** Network origins declared by a view (plain scheme://host[:port] sources only). */
export interface MCPAppCSP {
  connectDomains: string[];
  resourceDomains: string[];
  frameDomains: string[];
  baseUriDomains: string[];
}

/** GET /api/v1/sessions/<id>/apps/<appID> (`MCPAppPayload`). */
export interface MCPAppPayload {
  /** Tool call ID. */
  id: string;
  serverName: string;
  toolName: string;
  title?: string;
  /** "ui://…". */
  resourceURI: string;
  /** View HTML (≤1 MiB). */
  html: string;
  csp: MCPAppCSP;
  /** Granted sandbox permissions; clients honor only "clipboardWrite". */
  permissions: string[];
  prefersBorder?: boolean;
  /** JSON object text of the tool call arguments. */
  toolInput: string;
  /** JSON object text of the MCP CallToolResult. */
  toolResult: string;
  /** JSON object text of the tool definition. */
  tool: string;
}

/** POST .../apps/<appID>/view → single-use (60 s) host-relative URL "/mcp-app/<48 hex>" serving sandboxed HTML. */
export interface MCPAppViewResponse {
  url: string;
}

/** POST .../apps/<appID>/request (body ≤256 KiB). Keys ⊆ {method, params}. */
export interface MCPAppServerRequest {
  method: MCPAppMethod;
  params?: Record<string, unknown>;
}

export interface MCPAppServerResponse {
  /** The MCP result object (502 {error} on failure). */
  result: Record<string, unknown>;
}

/** POST .../apps/<appID>/message: exactly {text} (≤16 KiB body). Sends a user prompt from the view. */
export interface MCPAppMessageRequest {
  text: string;
}

export interface MCPAppMessageResponse {
  accepted: true;
  /** The text actually submitted (normalized). */
  text: string;
}

/** POST .../apps/<appID>/context: exactly {text}; string (≤8000 chars kept) or null to clear. */
export interface MCPAppContextRequest {
  text: string | null;
}

// MARK: - Memory

export interface MemoryEntry {
  /** Relative path, e.g. "MEMORY.md", "USER.md", "notes/x.md", "sessions/2026-10-22.md". */
  id: string;
  category: MemoryCategory;
  bytes: Int;
  /** UnixSeconds (file mtime). */
  modifiedAt: UnixSeconds;
  /** MEMORY.md only. */
  characterLimit?: Int;
}

/** GET /api/v1/memory?q=&after= (50 per page). */
export interface MemoryCatalog {
  enabled: boolean;
  /** False when the memory folder doesn't exist. */
  exists: boolean;
  documents: MemoryEntry[];
  /** Pass as `after` for the next page (equals the last document's id). */
  nextCursor?: string;
}

/** GET /api/v1/memory/document?id=&offset=&revision= (16 KiB pages; `revision` required when offset > 0). */
export interface MemoryPage {
  document: MemoryEntry;
  text: string;
  offset: Int;
  nextOffset?: Int;
  /** File version; a mismatch on later pages → 409. */
  revision: string;
}

// MARK: - Maintenance

export interface MaintenanceRequest {
  /** Client-generated; reusing it is idempotent. */
  id: UUIDString;
  action: MaintenanceAction;
  /** The snapshot's current `revision`. */
  revision: UUIDString;
}

export interface MaintenanceJob {
  request: MaintenanceRequest;
  phase: MaintenancePhase;
  message: string;
  output: string;
  /** AppleReferenceSeconds. */
  startedAt: AppleReferenceSeconds;
  /** AppleReferenceSeconds; omitted while running. */
  finishedAt?: AppleReferenceSeconds;
}

/** GET (200) / POST (202) /api/v1/maintenance. */
export interface MaintenanceSnapshot {
  revision: UUIDString;
  available: boolean;
  unavailableReason?: string;
  runningBuild: string;
  /** Build staged for next launch. */
  installedBuild?: string;
  /** Tabs streaming, queued or running a shell command. */
  busySessions: Int;
  branch?: string;
  localChanges?: boolean;
  commitsBehind?: Int;
  /** AppleReferenceSeconds. */
  checkedAt?: AppleReferenceSeconds;
  job?: MaintenanceJob;
  /** Recently accepted request IDs (clear a pending request when its ID appears). */
  acceptedRequestIDs: UUIDString[];
  /** "source" (a checkout: update pulls and rebuilds) or "release" (a release's disk image: update
   * downloads the newest release). Older Macs leave it out (source). */
  install?: "source" | "release";
  /** A release install's newest release on GitHub, once checked. */
  latestVersion?: string;
  /** The actions this Mac accepts; older Macs leave it out (all of them). */
  actions?: MaintenanceAction[];
}

// MARK: - Copilot usage

export interface CopilotQuotaBucket {
  /** "premium_interactions" | "chat" | "completions" | … */
  id: string;
  /** "credits" | "requests" | … */
  billingMode: string;
  isUnlimited: boolean;
  remainingPercent?: number;
  entitlement?: number;
  remaining?: number;
  overage?: number;
  overageAllowed?: boolean;
  /** ISO-8601. */
  resetAt?: ISO8601String;
  /** ISO-8601. */
  observedAt?: ISO8601String;
}

export interface CopilotAccountUsage {
  login?: string;
  plan?: string;
  buckets: CopilotQuotaBucket[];
}

/** GET /api/v1/copilot/usage. */
export interface CopilotUsageSnapshot {
  account?: CopilotAccountUsage;
  /** ISO-8601. */
  checkedAt?: ISO8601String;
  isRefreshing: boolean;
  error?: string;
  /** Claude Code's 5-hour and weekly limits (Cantrip 1.1.4+). */
  claude?: ClaudeUsageState;
  /** Antigravity's weekly and 5-hour limits per model group. */
  antigravity?: AntigravityUsageState;
  /** Codex's 5-hour and weekly (or 30-day) limits for the Mac's ChatGPT account. */
  codex?: CodexUsageState;
  /** The Mac's backend ("Claude Code", "Copilot", ...) when the snapshot was served. */
  activeBackend?: string;
}

export interface ClaudeUsageState {
  account?: { plan?: string; windows: ClaudeLimitWindow[] };
  checkedAt?: ISO8601String;
  error?: string;
}

export interface AntigravityUsageState {
  account?: { groups: AntigravityLimitGroup[] };
  checkedAt?: ISO8601String;
  error?: string;
}

export interface CodexUsageState {
  account?: { plan?: string; windows: CodexLimitWindow[] };
  checkedAt?: ISO8601String;
  error?: string;
}

/** "codex/primary", "codex/secondary", or another limit's ID and slot. */
export interface CodexLimitWindow {
  id: string;
  usedPercent: number;
  windowMinutes?: number;
  resetsAt?: ISO8601String;
  /** A limit other than the main Codex one (a model's own quota). */
  limitName?: string;
}

/** "Gemini Models", "Claude and GPT models", "Gemini 4 Argon". */
export interface AntigravityLimitGroup {
  name: string;
  /** Which models share the group ("Gemini Flash, Gemini Pro"). */
  models?: string;
  buckets: AntigravityLimitBucket[];
}

export interface AntigravityLimitBucket {
  id: string;
  name: string;
  /** "weekly" or "5h". */
  window?: string;
  remainingPercent: number;
  resetsAt?: ISO8601String;
}

/** `five_hour`, `seven_day`, `seven_day_opus` or `seven_day_sonnet`. */
export interface ClaudeLimitWindow {
  id: string;
  percentUsed: number;
  resetsAt?: ISO8601String;
  severity?: string;
  lockedReason?: string;
}

// MARK: - GitHub builds

export interface GitHubBuildJob {
  /** "<owner/repo>/job/<id>" or "<owner/repo>/run/<id>". */
  id: string;
  workflow: string;
  title: string;
  number: Int;
  attempt: Int;
  branch: string;
  commit: string;
  /** GitHub status: "queued" | "in_progress" | "waiting" | … */
  status: string;
  job: string;
  step?: string;
  /** ISO-8601. */
  createdAt: ISO8601String;
  /** ISO-8601. */
  startedAt?: ISO8601String;
  url: string;
  assignment: BuildJobAssignment;
}

export interface GitHubBuildRepository {
  repository: string;
  app: string;
  runner: string;
  /** "online" | "offline" | "unknown". */
  runnerStatus: string;
  busy: boolean;
  /** ISO-8601. */
  checkedAt?: ISO8601String;
  jobs: GitHubBuildJob[];
  warning?: string;
}

/** GET /api/v1/github/builds (refreshes in the background at most every 60 s). */
export interface GitHubBuildSnapshot {
  repositories: GitHubBuildRepository[];
  isRefreshing: boolean;
  error?: string;
}

// MARK: - Live status (widget / Live Activity feed)

export interface LiveStatusTab {
  id: UUIDString;
  /** custom title else title, ≤48 chars. */
  title: string;
  state: LiveTabState;
  /** UnixSeconds; null when not running/input. Always present (explicit null). */
  startedAt: UnixSeconds | null;
  /** UnixSeconds; null unless done/failed/stopped. */
  finishedAt: UnixSeconds | null;
  /** ≤72 chars; null when none. */
  detail: string | null;
  queued: Int;
  /** Active subagents in the current run. */
  subagents: Int;
  /** Input tabs only: first request's kind. */
  inputKind?: InputRequestKind;
}

/** GET /api/v1/live-status. */
export interface LiveStatusSnapshot {
  version: 1;
  /** UnixSeconds. */
  generatedAt: UnixSeconds;
  hostName: string;
  running: Int;
  needsInput: Int;
  total: Int;
  /** At most 8: input first, then running (oldest start first), then finished (newest first). */
  tabs: LiveStatusTab[];
}

/**
 * POST /api/v1/live-status/subscription (APNs; iOS-specific). For each token key: absent = keep,
 * "" = clear, hex string = set.
 */
export interface LiveStatusSubscriptionUpdate {
  installationID: UUIDString;
  serverID: UUIDString;
  environment: 'development' | 'production';
  widgetToken?: string;
  startToken?: string;
  activityToken?: string;
  activityID?: string;
  liveActivities?: boolean;
}

/** DELETE /api/v1/live-status/subscription body; also DELETE /api/v1/notifications body. */
export interface PushRemovalRequest {
  installationID: UUIDString;
  serverID: UUIDString;
  /** Optional APNs bundle ID topic (`com.itzhoang.hermbot` or `com.itzhoang.cantrip.familiar`). */
  topic?: string;
}

export interface LiveStatusSubscriptionStatus {
  configured: boolean;
  message: string;
  supportsWidgetPush: boolean;
  supportsLiveActivities: boolean;
}

// MARK: - Completion notifications (APNs)

/** POST /api/v1/notifications body (`RemotePushRegistration`). */
export interface PushRegistrationRequest {
  installationID: UUIDString;
  serverID: UUIDString;
  /** APNs device token, lowercase hex, 32–200 chars. */
  deviceToken: string;
  environment: 'development' | 'production';
  /** Also alert when a tab needs input. */
  inputNeeded?: boolean;
  /** Target APNs bundle ID topic; defaults to `com.itzhoang.hermbot`. */
  topic?: string;
}

/** GET/POST/DELETE /api/v1/notifications response. */
export interface PushStatus {
  configured: boolean;
  message: string;
  lastDeliveryError?: string;
  supportsInputAlerts: boolean;
  supportsTopics?: boolean;
  badge?: number;
}

// MARK: - Mac access and View Mac (remote desktop)

export interface MacPermissionStatus {
  permission: MacPermission;
  title: string;
  state: MacPermissionState;
}

export interface MacAttentionIssue {
  id: UUIDString;
  permission: MacPermission;
  title: string;
}

/** GET /api/v1/mac-access. */
export interface MacAccessSnapshot {
  name: string;
  desktopEnabled: boolean;
  permissions: MacPermissionStatus[];
  issues: MacAttentionIssue[];
  /** UnixSeconds: active View Mac lease expiry. */
  activeUntil?: UnixSeconds;
}

/** A Mac app window an agent works in without taking the screen (docs/agent-windows.md). */
export interface AgentWindow {
  id: UUIDString;
  app: string;
  title: string;
  tabID: UUIDString;
  tab: string;
  /** What the agent did last, in plain words. */
  activity: string;
  waiting: boolean;
  /** The app had only the user's own window to offer. */
  shared: boolean;
}

/** GET /api/v1/agent-windows, and the answer to its stop and show requests. */
export interface AgentWindowsStatus {
  enabled: boolean;
  problem?: string;
  windows: AgentWindow[];
}

/** GET /api/v1/agent-windows/<id>/picture. */
export interface AgentWindowPicture {
  /** Base64. */
  jpeg: string;
  width: Int;
  height: Int;
}

/** POST /api/v1/mac-access: exactly {permission}; opens that System Settings pane on the Mac. */
export interface OpenMacSettingsRequest {
  permission: MacPermission;
}

export interface OpenMacSettingsResponse {
  opened: true;
}

export interface DesktopDisplay {
  /** CGDirectDisplayID (UInt32). */
  id: Int;
  name: string;
  x: number;
  y: number;
  width: number;
  height: number;
}

/** POST /api/v1/desktop/start: exactly {control}. */
export interface DesktopStartRequest {
  control: boolean;
}

/** Lease (5 minutes; ends after 60 s without a frame or input). */
export interface DesktopLease {
  id: UUIDString;
  /** Lease secret sent with every desktop call. */
  token: string;
  /** Base64 32-byte AES-256-GCM key for frames and input. */
  key: Base64String;
  /** UnixSeconds. */
  expiresAt: UnixSeconds;
  control: boolean;
  displays: DesktopDisplay[];
}

/** POST /api/v1/desktop/frame: exactly {id, token, displayID}. */
export interface DesktopFrameRequest {
  id: UUIDString;
  token: string;
  displayID: Int;
}

/**
 * Encrypted JPEG. `encryptedJPEG` = base64(nonce[12] ‖ ciphertext ‖ tag[16]) (CryptoKit "combined"),
 * AAD = UTF-8 "cantrip-desktop|<leaseID>|<frameID>|<displayID>|<width>|<height>" (UUIDs uppercase).
 */
export interface DesktopFrame {
  id: UUIDString;
  display: DesktopDisplay;
  width: Int;
  height: Int;
  encryptedJPEG: Base64String;
}

/**
 * Plaintext of a desktop input (JSON, then AES-GCM sealed). Coordinates are 0…1 of the frame.
 * text ≤4096 bytes; scroll delta −10…10 (≠0); text/key/scroll need a prior click on that display.
 */
export interface DesktopCommand {
  /** A frame received within the last 15 s. */
  frameID: UUIDString;
  kind: DesktopCommandKind;
  x?: number;
  y?: number;
  text?: string;
  key?: DesktopKey;
  delta?: Int;
}

/**
 * POST /api/v1/desktop/input: exactly {id, token, sequence, encrypted}. `sequence` strictly increases
 * per lease (starts at 1). `encrypted` = base64(combined AES-GCM of JSON {@link DesktopCommand}),
 * AAD = "cantrip-desktop|<leaseID>|input|<sequence>".
 */
export interface DesktopInputRequest {
  id: UUIDString;
  token: string;
  sequence: Int;
  encrypted: Base64String;
}

/** POST /api/v1/desktop/stop: exactly {id, token}. */
export interface DesktopStopRequest {
  id: UUIDString;
  token: string;
}

export interface DesktopStopResponse {
  stopped: true;
}

// MARK: - Pairing link

/**
 * `cantripagent://pair?v=1&token=…&url=…&direct=…&name=…&tailscaleOnly=0|1` (CantripPairing.swift).
 * token: 32–128 chars [A-Za-z0-9_-]; url: HTTPS origin (Tailscale Serve); direct: "host:port" of the
 * encrypted TLS-PSK LAN listener; tailscaleOnly=1 requires url.
 */
export interface PairingLink {
  v: 1;
  token: string;
  url?: string;
  direct?: string;
  name?: string;
  tailscaleOnly?: '0' | '1';
}

/** A tab's terminal (GET/POST /api/v1/sessions/{id}/terminal): the Mac's persistent shell for the tab.
 * Offsets count Unicode code points of the Mac's output; `text` follows the request's `from`/`epoch`. */
export interface TerminalSnapshot {
  epoch: string;
  start: number;
  end: number;
  text: string;
  /** Replace the output with `text` instead of appending (cleared, trimmed or a first read). */
  reset: boolean;
  isRunning: boolean;
  agentCommandRunning: boolean;
  history: string[];
  workdir: string;
}

/** GET/POST /api/v1/mcp (`MCPServerHub.remotePayload`): the servers Cantrip shares with every backend and
 * their sign-ins. `state.screenshot` is a JPEG of the consent page while a sign-in waits for approval. */
export interface MCPServerState {
  phase: "ready" | "needsSignIn" | "connecting" | "awaitingApproval" | "needsLogin" | "locked" | "failed";
  message?: string;
  screenshot?: string;
  expiresAt?: string;
  page?: { title: string; host: string };
}

export interface TabSandboxSnapshot {
  available: boolean;
  effectiveMode: string;
  tabOverride?: string;
  projectDefault?: string;
  projectPath?: string;
  inheritedFromProject: boolean;
  verified: boolean;
  failClosedReason?: string;
  cloudBackendIncompatibleWithOffline?: boolean;
  backend?: string;
  violations: Array<{
    id: string;
    timestamp: string;
    mode: string;
    operation: string;
    pathSummary: string;
    detail: string;
    blockedByAgentPolicy: boolean;
  }>;
  profile?: {
    mode: string;
    workspace: string;
    writableRoots: string[];
    gitWorktreeGrants: string[];
    sha256: string;
    sbpl: string;
  };
}

export interface SandboxSelfTestReport {
  timestamp: string;
  mode: string;
  sandboxExecPath: string;
  passed: boolean;
  durationMS: number;
  checks: Array<{
    id: string;
    label: string;
    passed: boolean;
    expectedOutcome: string;
    actualOutcome: string;
    exitCode: number;
  }>;
}

export interface HarnessModelBreakdown {
  model: string;
  backend: string;
  turns: number;
  succeededTurns?: number;
  passRate?: number | null;
  inputTokens?: number | null;
  cachedTokens?: number | null;
  outputTokens?: number | null;
  cacheHitRate?: number | null;
  totalCostUSD?: number | null;
  costPerSolvedTurnUSD?: number | null;
  medianWallClockMS?: number | null;
  fallbackCount: number;
}

export interface HarnessTierBreakdown {
  tier: string;
  label: string;
  turns: number;
  succeededTurns: number;
  passRate?: number | null;
  smartRoutedTurns: number;
  inputTokens?: number | null;
  cachedTokens?: number | null;
  outputTokens?: number | null;
  cacheHitRate?: number | null;
  totalCostUSD?: number | null;
  costPerSolvedTurnUSD?: number | null;
  medianWallClockMS?: number | null;
  fallbackCount: number;
}

export interface HarnessTabBreakdown {
  tabKey: string;
  tabKind: string;
  turns: number;
  handoffs: number;
  totalTokens?: number | null;
  medianWallClockMS?: number | null;
  fallbackCount: number;
  doneWhenFirstPassRate?: number | null;
}

export interface HarnessHookBreakdown {
  hookKey: string;
  hookEvent: string;
  evaluations: number;
  passes: number;
  catches: number;
  catchRate: number;
  avgDurationMS?: number | null;
  lowROI: boolean;
}

export interface HarnessTelemetrySummary {
  days: number;
  groupBy: "model" | "tier" | "tab" | "hook";
  generatedAt: string;
  turnCount: number;
  succeededTurnCount?: number;
  turnPassRate?: number | null;
  handoffCount: number;
  totalInputTokens?: number | null;
  totalCachedTokens?: number | null;
  totalOutputTokens?: number | null;
  cacheHitRate?: number | null;
  turnsWithTokenData: number;
  totalCostUSD?: number | null;
  costPerSolvedTurnUSD?: number | null;
  smartRoutedTurnCount?: number;
  avgTurnsToDone?: number | null;
  medianWallClockMS?: number | null;
  p95WallClockMS?: number | null;
  fallbackTurnCount: number;
  fallbackRate?: number | null;
  /** Why fallbacks happened ("3 failed attempts: outage 2 · …"); absent from older hosts. */
  fallbackReasonSummary?: string | null;
  hookEvaluations: number;
  hookPasses: number;
  hookCatches: number;
  hookCatchRate?: number | null;
  specialistConsultCount: number;
  avgSpecialistConsultMS?: number | null;
  doneWhenCheckedCount: number;
  doneWhenFirstPassCount: number;
  doneWhenFirstPassRate?: number | null;
  sandboxedTurnCount: number;
  sandboxViolationTotal: number;
  byModel: HarnessModelBreakdown[];
  byTier?: HarnessTierBreakdown[];
  byTab: HarnessTabBreakdown[];
  byHook: HarnessHookBreakdown[];
}

export interface HarnessEvalCaseResult {
  id: string;
  suite: string;
  label: string;
  passed: boolean;
  durationMS: number;
  detail: string;
}

export interface HarnessEvalReport {
  ranAt: string;
  suite: string;
  passed: boolean;
  passedCount: number;
  failedCount: number;
  durationMS: number;
  cases: HarnessEvalCaseResult[];
}

export interface HarnessEvalLatestPayload {
  running: boolean;
  report?: HarnessEvalReport | null;
  codingRunning?: boolean;
  codingReport?: HarnessEvalReport | null;
}

export interface MCPServer {
  name: string;
  remote: boolean;
  oauth: boolean;
  relayed: boolean;
  enabled: boolean;
  disabledBackends: string[];
  /** Session roles ("home", "agents", "tabs") where this server is disabled; absent from older Macs. */
  disabledRoles?: string[];
  address?: string;
  tools?: string[];
  /** A header or environment credential is in the Mac's keychain (never its name or value); absent before Cantrip 1.1.13. */
  credentials?: boolean;
  state?: MCPServerState;
}

export interface MCPSnapshot {
  servers: MCPServer[];
  tabDisabled?: string[];
  revision?: string;
}

/** GET/POST /api/v1/backends (`BackendStatusMonitor.remotePayload`): each agent CLI on the Mac, its install,
 * sign-in (account and method, never a token) and quota, checked without model calls. Older Macs answer 404. */
export const BACKEND_IDS = ["copilot", "claude", "antigravity", "codex"] as const;
export type BackendID = (typeof BACKEND_IDS)[number];
export type BackendState = "ready" | "signedOut" | "outOfQuota" | "notInstalled" | "unknown";

export interface BackendQuota {
  name: string;
  usedPercent?: number;
  resetsAt?: string;
}

export interface BackendSignIn {
  /** `deviceCode`: a link and a code to enter on its page; `pasteCode`: a link whose page gives a code to
   * paste here; `terminal`: only in Terminal on the Mac. */
  mode: "deviceCode" | "pasteCode" | "terminal" | string;
  command: string;
  hint: string;
  /** A device sign-in in progress: the page to open and the code to enter. */
  url?: string;
  code?: string;
  startedAt?: string;
  /** How the last sign-in attempt ended, or where it continues. */
  message?: string;
  /** A pasted-code sign-in in progress: before its link, waiting for the code, or checking it. */
  codeEntry?: "starting" | "waiting" | "checking" | string;
  /** The pasted-code sign-in ended without signing in: Terminal on the Mac is the other way. */
  offersTerminal?: boolean;
}

export interface BackendHealth {
  id: BackendID | string;
  name: string;
  state: BackendState | string;
  summary: string;
  path?: string;
  version?: string;
  /** Absent when the check couldn't tell. */
  signedIn?: boolean;
  account?: string;
  authMethod?: string;
  plan?: string;
  quota?: BackendQuota[];
  /** When a used-up account-wide limit lifts. */
  limitedUntil?: string;
  lastSuccessAt?: string;
  lastAuthError?: { message: string; at: string };
  checkedAt?: string;
  checking?: boolean;
  /** Routing and fallback skip it (signed out). */
  unavailable?: boolean;
  problem?: string;
  signIn?: BackendSignIn;
  /** Keeping the CLI current (`BackendUpdater`); absent on Macs before CLI updates: no line, no Update now. */
  update?: BackendUpdate;
}

/** What the Mac's last update of a CLI (its own `update` subcommand) did, or what it's waiting for. */
export interface BackendUpdate {
  state: "idle" | "waiting" | "updating" | string;
  /** The last result ("Updated 2.1.322 → 2.1.332"), or while waiting, what for. */
  message?: string;
  /** When the last update finished; absent while waiting or updating. */
  at?: string;
  outcome?: "updated" | "upToDate" | "rolledBack" | "failed" | string;
  /** Automatic updates are on. */
  auto: boolean;
  /** Offer Update now: installed and not already updating. */
  canUpdate: boolean;
}

export interface BackendsSnapshot {
  backends: BackendHealth[];
  /** Seconds between the Mac's own checks. */
  checkInterval?: number;
  revision?: number;
  /** What a signIn, cancelSignIn or update did. */
  message?: string;
  /** The Mac's GitHub CLI sign-in; absent from Macs before it was reported. */
  github?: GitHubAuth;
  /** Automatic CLI updates are on; absent on Macs before CLI updates. */
  autoUpdate?: boolean;
  /** Seconds between automatic update checks. */
  updateInterval?: number;
}

/** The Mac's GitHub CLI (gh) sign-in on github.com (`GitHubAuthMonitor`): who's signed in, whether that's
 * the active account and its scopes. Never a token. */
export interface GitHubAuth {
  state: "signedIn" | "needsSignIn" | "signedOut" | "notInstalled" | "unknown" | string;
  host?: string;
  login?: string;
  scopes?: string[];
  accounts?: { login: string; active: boolean; valid?: boolean; scopes?: string[] }[];
  checkedAt?: string;
  checking?: boolean;
}

/** POST /api/v1/backends bodies. */
export type BackendsAction =
  | { action: "check"; id?: BackendID }
  /** `method` only for a `pasteCode` backend: a link and a pasted code, or Terminal on the Mac. */
  | { action: "signIn"; id: BackendID; method?: "code" | "terminal" }
  /** `code` is a secret: it goes to the CLI's input and never comes back. */
  | { action: "submitSignInCode"; id: BackendID; code: string }
  | { action: "cancelSignIn"; id: BackendID }
  | { action: "update"; id: BackendID };

/** GET/POST /api/v1/skills: the one skills library Cantrip gives every backend, the folder rules it
 * mirrors and their drift. Mac-wide (not per tab); older Macs answer 404. */
export interface SkillEntry {
  name: string;
  description?: string;
  enabled: boolean;
  /** The backends that see it now. */
  backends?: string[];
  problems?: string[];
}

export interface SkillsRule {
  folder: string;
  lines: number;
  mirror?: string | null;
}

export interface SkillsDrift {
  path: string;
  problem: string;
}

export interface SkillsSnapshot {
  library?: string;
  backends?: string[];
  skills: SkillEntry[];
  rules?: SkillsRule[];
  drift?: SkillsDrift[];
  /** ISO 8601; absent or null until the drift check has run. */
  driftCheckedAt?: string | null;
  checking?: boolean;
  /** What a relink (`sync`) changed. */
  messages?: string[];
}

/** POST /api/v1/skills bodies (a 400 `{ error }` says why one was refused). */
export type SkillsAction =
  | { action: "setEnabled"; name: string; enabled: boolean }
  | { action: "sync" }
  | { action: "check" };

// MARK: - Mac settings (SettingsManifest.swift)

/** A setting's value as JSON carries it: booleans stay booleans and whole numbers stay integers. */
export type SettingsValue = boolean | number | string;

/** What a field draws: a switch, a picker, a stepper, a port box, a slider, text, a folder or file
 * on the Mac, write-only text, a button (POST `{action: key}`) or a read-only status line. */
export type SettingsFieldType =
  | "toggle" | "choice" | "integer" | "port" | "number" | "text" | "path" | "secret" | "action" | "info";

/** One of a `choice` field's options; `disabled` ones show but can't be picked. */
export interface SettingsChoice {
  value: SettingsValue;
  label: string;
  disabled?: boolean;
}

/** One setting (`key` is its `cantrip config` name). Optional members are omitted when they don't apply. */
export interface SettingsField {
  key: string;
  type: SettingsFieldType;
  label: string;
  help?: string;
  /** Missing for secrets (see `isSet`), actions and fields with no value yet. */
  value?: SettingsValue;
  /** Secrets: whether one is saved. Their value never leaves the Mac. */
  isSet?: boolean;
  choices?: SettingsChoice[];
  /** Integers and ports: whole numbers; `number`: decimals. */
  min?: number;
  max?: number;
  step?: number;
  /** "days", "GB", "minutes". */
  unit?: string;
  /** "percent": a 0–1 number shown as a percentage. */
  format?: "percent" | string;
  placeholder?: string;
  /** Ports: what 0 (an empty box) means, e.g. "Automatic". */
  zeroLabel?: string;
  /** Shown only while the field `key` (on any page) has one of `values`. */
  visibleWhen?: { key: string; values: SettingsValue[] };
  /** Shown but not changeable from this device (`readOnlyReason` says where it can be). */
  readOnly?: boolean;
  readOnlyReason?: string;
  /** A change that could cut this device off: it's undone after a minute unless kept (see `pending`). */
  guarded?: boolean;
  destructive?: boolean;
  /** Actions: asked before they run. */
  confirmation?: string;
  /** Text: several lines. */
  multiline?: boolean;
  /** Text, paths and secrets. */
  maxLength?: number;
  /** Info lines. */
  tone?: "warning" | "error" | string;
  /** Only in a cluster: where the value belongs and who it changes (set on the section when its fields agree). */
  scope?: string;
  scopeLabel?: string;
  /** Needs the owner's approval. `byHost`: this is the host's own window, which asks for Touch ID or Windows Hello itself. */
  signed?: SettingsSigned;
  /** A button that opens this device's own settings (`?device=`). */
  device?: string;
}

/** What an approval covers. This client never signs: on a paired PC these stay locked. */
export interface SettingsSigned {
  kind: "join" | "remove" | "revoke" | "setting" | "share" | "enroll" | "code" | string;
  byHost?: boolean;
  name?: string;
  host?: string;
  tier?: string;
  roles?: string[];
  tailnetNode?: string;
  expiresAt?: number;
  needsCode?: boolean;
  /** Found on the local network: the code is on its *Ready to adopt* screen, or on the owner's iPhone. */
  adopt?: boolean;
  lost?: boolean;
  also?: { key: string; label: string }[];
}

/** A group of fields. `link` sections open on their own (a row showing `summary`) instead of inline. */
export interface SettingsSection {
  id: string;
  title: string;
  footer?: string;
  link?: boolean;
  summary?: string;
  /** Only in a cluster: "All devices" or a device's name. */
  scopeLabel?: string;
  fields: SettingsField[];
}

/** One Settings page: `macs`, `models`, `tools`, `home`, `memory`, `location`, `appearance`, `about`
 * (only Cantrip's own windows on the Mac get `location` and `appearance`). */
export interface SettingsPage {
  id: string;
  title: string;
  sections: SettingsSection[];
}

/** A guarded change waiting to be kept: the Mac undoes it at `revertsAt` unless this device keeps it. */
export interface SettingsPending {
  id: string;
  keys: string[];
  /** "Direct port 8766", "the new pairing token". */
  summary: string;
  secondsLeft: Int;
  revertsAt: ISO8601String;
}

/** GET/POST /api/v1/settings (`SettingsManifest`): everything about the Mac that any client can change,
 * as pages of fields every client draws the same way. Older Macs answer 404. */
export interface SettingsManifest {
  /** 1. */
  version: Int;
  /** Send back with changes (stale → 409); it moves with every change, and session lists carry it as `settingsRevision`. */
  revision: string;
  /** The Mac's name. */
  mac: string;
  /** True only for Cantrip's own windows on the Mac. */
  local: boolean;
  pages: SettingsPage[];
  pending?: SettingsPending;
  /** Only in the reply to an action. */
  result?: SettingsActionResult;
}

/** What an action's button did. `copy` is shown once (a new key); `link` may be drawn as a QR code (`qr`). */
export interface SettingsActionResult {
  message?: string;
  copy?: string;
  link?: string;
  qr?: boolean;
  title?: string;
  /** After a paired device replaces the pairing token: the device saves it, then keeps the change. */
  pairingToken?: string;
}

/** POST /api/v1/settings: save `changes` (every one is checked before any is saved), run a button, or keep or undo `pending`. */
export type SettingsChangeRequest = { revision: string; changes: Record<string, SettingsValue> };
export type SettingsActionRequest = { action: string; approval?: { code: string } };
export type SettingsKeepRequest = { keep: string };
export type SettingsRevertRequest = { revert: string };
export type SettingsRequest = SettingsChangeRequest | SettingsActionRequest | SettingsKeepRequest | SettingsRevertRequest;

/** A refused POST: 409 (stale revision, or a guarded change already waiting) carries the current
 * manifest in `settings`; 422 names each refused key in `fields` (nothing was saved). */
export interface SettingsErrorResponse extends ApiErrorResponse {
  fields?: Record<string, string>;
  settings?: SettingsManifest;
}

// MARK: - Goal-Driven Autonomy (Phase 1 & Phase 2: Goals, Telemetry, Decisions, Resource Leases)

export interface GoalBudget {
  maxIterations: Int;
  maxWallMinutes: Int;
  maxConsecutiveSameError: Int;
}

export interface GoalPredicateResult {
  predicateID: string;
  passed: boolean;
  summary: string;
  observedValue?: string | null;
  errorFingerprint?: string | null;
  checkedAt: number;
}

export interface GoalMilestone {
  id: string;
  title: string;
  summary: string;
  dependsOn: string[];
  status: string;
  requiredLeases: string[];
  activeLeaseIDs: string[];
  waitingReason?: string | null;
  iterations?: Int;
  consecutiveSameErrorCount?: Int;
  lastErrorFingerprint?: string | null;
  lastErrorSummary?: string | null;
  lastPredicateResults?: GoalPredicateResult[] | null;
  preMergeGateID?: string | null;
  telemetrySnapshotRef?: string | null;
  decisionItemID?: string | null;
}

export interface GoalTelemetryCollector {
  id: string;
  label: string;
  unit?: string | null;
  direction: string;
  tolerancePercent: number;
  onRegression: string;
  fieldPath?: string | null;
}

export interface GoalTelemetrySample {
  collectorID: string;
  label: string;
  unit?: string | null;
  direction: string;
  value: number;
  baselineValue?: number | null;
  previousValue?: number | null;
  deltaPercent?: number | null;
  regressed: boolean;
  reason?: string | null;
}

export interface GoalTelemetrySnapshot {
  id: string;
  milestoneID?: string | null;
  commitSHA?: string | null;
  capturedAt: number;
  samples: GoalTelemetrySample[];
  hasRegression: boolean;
  summary: string;
}

export interface GoalDecisionOption {
  id: string;
  label: string;
  detail?: string | null;
  recommended?: boolean | null;
}

export interface GoalDecision {
  id: string;
  goalID: string;
  goalTitle: string;
  milestoneID: string;
  title: string;
  contextSummary: string;
  options: GoalDecisionOption[];
  recommendedOptionID?: string | null;
  riskLevel: string;
  allowTimeoutDefault?: boolean;
  timeoutMinutes?: Int | null;
  expiresAt?: number | null;
  status: string;
  selectedOptionID?: string | null;
  selectedBy?: string | null;
  createdAt: number;
  resolvedAt?: number | null;
}

export interface CantripGoal {
  id: string;
  schemaVersion?: Int | null;
  title: string;
  summary: string;
  status: string;
  milestones: GoalMilestone[];
  budget: GoalBudget;
  iterations: Int;
  consecutiveSameErrorCount: Int;
  passedCount: Int;
  totalMilestones: Int;
  lastErrorFingerprint?: string | null;
  tripReason?: string | null;
  tripDetail?: string | null;
  createdAt: number;
  updatedAt: number;
  startedAt?: number | null;
  finishedAt?: number | null;
  preMergePolicyRef?: string | null;
  telemetryBaselineRef?: string | null;
  pendingDecisionIDs?: string[] | null;
  telemetryCollectors?: GoalTelemetryCollector[] | null;
  telemetrySnapshots?: GoalTelemetrySnapshot[] | null;
  decisions?: GoalDecision[] | null;
}

export interface ResourceMemoryStatus {
  pressureLevel: string;
  availableGB: number;
  minFreeGB: number;
  admitsBuildSlot: boolean;
}

export interface ResourceDefinition {
  name: string;
  capacity: Int;
  defaultTTLSeconds: Int;
  requiresMemoryAdmission: boolean;
  minFreeMemoryGB: number;
}

export interface EventTriggerItem {
  id: string;
  name: string;
  kind: string;
  kindLabel: string;
  symbol: string;
  enabled: boolean;
  targetKind: string;
  conditionSummary: string;
  cooldownSeconds: number;
  fireCount: number;
  lastFiredAt?: number;
  lastStatus?: string;
}

export interface ResourceLease {
  id: string;
  resource: string;
  ownerLabel: string;
  ownerTabID?: string | null;
  ownerGoalID?: string | null;
  ownerMilestoneID?: string | null;
  ownerPID?: Int | null;
  acquiredAt: number;
  expiresAt: number;
  ttlSeconds: Int;
}

export interface GoalsResponse {
  goals?: CantripGoal[];
  goal?: CantripGoal;
  revision?: string;
  unchanged?: boolean;
}

export interface DecisionsResponse {
  decisions?: GoalDecision[];
  decision?: GoalDecision;
  revision?: string;
  unchanged?: boolean;
}

export interface HardwareCheckResult {
  id: string;
  kind: string;
  label: string;
  state: "pass" | "blocked" | "unavailable" | string;
  detail: string;
}

export interface HardwareGateEvaluation {
  resource: string;
  dominantStatus: string;
  admits: boolean;
  checks: HardwareCheckResult[];
  evaluatedAt?: number;
}

export interface LeasesResponse {
  leases?: ResourceLease[];
  definitions?: ResourceDefinition[];
  memory?: ResourceMemoryStatus | null;
  hardwareGates?: HardwareGateEvaluation[];
  revision?: string;
  unchanged?: boolean;
  released?: boolean;
}
