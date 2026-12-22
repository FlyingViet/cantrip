import { spawn, type ChildProcessWithoutNullStreams } from "node:child_process";
import { randomUUID } from "node:crypto";
import { existsSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { AgyHookServer, installAgyHook } from "./agyHookServer";
import { killTree, stripAnsi, type CommandSpec, type HostBackendMonitor } from "./cliDiscovery";
import type { HostBackendKind, HostConfig } from "./hostConfig";
import type { ActionKind, NormalizedToolAction } from "./policyAndHooks";

export interface BackendTurnHistory {
  role: "user" | "assistant";
  text: string;
}

export interface BackendActivityEvent {
  id: string;
  title: string;
  toolName: string;
  state: "running" | "succeeded" | "failed" | "cancelled";
  input?: string;
  output?: string;
}

export type BackendRunEvent =
  | { type: "session"; sessionID: string }
  | { type: "status"; text: string }
  | { type: "thinkingDelta"; text: string }
  | { type: "textDelta"; text: string }
  | { type: "activity"; activity: BackendActivityEvent }
  | { type: "usage"; inputTokens: number; outputTokens: number; cachedInputTokens?: number }
  /** One model call with the input it carried, cached tokens included (turn-event contract `modelCall`). */
  | { type: "modelCall"; inputTokens: number | null; cachedTokens?: number; outputTokens?: number; subagent?: boolean }
  | { type: "done" }
  | { type: "failure"; message: string };

export interface ToolDecision {
  allow: boolean;
  reason?: string;
  decidedBy?: string;
  additionalContext?: string;
}

export interface PrivateLocalConfig {
  baseURL: string;
  model: string;
  contextWindow: number;
  systemPrompt: string;
  api: "ollama" | "openai";
}

export interface BackendRunRequest {
  tabID: string;
  backend: HostBackendKind;
  prompt: string;
  workdir: string;
  model: string;
  effort: string;
  contextTier: string;
  allowActions: boolean;
  resumeSessionID?: string;
  attachmentPaths?: string[];
  previousTurns: BackendTurnHistory[];
  config: HostConfig;
  localAPIKey: string;
  hostDataDir: string;
  homeDirOverride?: string;
  /** When set, runs strictly against this self-hosted Private Local server (never cloud). */
  privateLocal?: PrivateLocalConfig;
  checkTool: (action: NormalizedToolAction) => Promise<ToolDecision>;
}

export interface BackendRunHandle {
  cancel(): void;
  /**
   * Takes a note into the running turn, for the agent to read between tool calls. Present only
   * on backends with mid-turn input (`turnCapabilities(...).noteDelivery === "midTurn"`); resolves
   * false when the note did not reach the turn.
   */
  steer?(text: string): Promise<boolean>;
}

export interface HostBackendRuntime {
  run(request: BackendRunRequest, onEvent: (event: BackendRunEvent) => void): BackendRunHandle;
}

const AGY_SUPPORTED_EFFORTS = new Set(["none", "low", "medium", "high", "xhigh", "max"]);
const AGY_EMBEDDED_SUFFIXES = ["xhigh", "high", "medium", "low", "none", "max"];

/** Avoids agy CLI `--model ... conflicts with --effort=...` rejections. */
export function effectiveAgyEffortFlag(model: string, effort: string): string | null {
  const norm = effort.trim().toLowerCase();
  if (!AGY_SUPPORTED_EFFORTS.has(norm)) return null;
  const lowerModel = model.trim().toLowerCase();
  if (lowerModel && lowerModel !== "auto") {
    for (const suffix of AGY_EMBEDDED_SUFFIXES) {
      if (lowerModel.endsWith(`-${suffix}`)) {
        return suffix === norm ? norm : null;
      }
    }
  }
  return norm;
}

function extractPaths(args: Record<string, unknown>): string[] {
  const out: string[] = [];
  const add = (val: unknown) => {
    if (typeof val === "string" && val.trim()) out.push(val.trim());
    else if (Array.isArray(val)) {
      for (const item of val) {
        if (typeof item === "string" && item.trim()) out.push(item.trim());
        else if (item && typeof item === "object") {
          const nested = (item as Record<string, unknown>).path ?? (item as Record<string, unknown>).file_path;
          if (typeof nested === "string" && nested.trim()) out.push(nested.trim());
        }
      }
    }
  };
  for (const key of [
    "file_path", "filePath", "fileName", "path", "Path", "TargetFile", "AbsolutePath",
    "DirectoryPath", "SearchDirectory", "source", "src", "dest", "destination",
    "old_path", "new_path", "oldPath", "newPath", "target", "targetPath",
    "notebook_path", "paths", "files", "changes",
  ]) {
    if (args[key] !== undefined) add(args[key]);
  }
  return [...new Set(out)];
}

export function normalizeToolAction(toolName: string, args: Record<string, unknown>, workdir: string): NormalizedToolAction {
  const lower = toolName.toLowerCase();
  if (lower === "bash" || lower === "run_command" || lower === "shell" || lower === "powershell" || lower === "command_execution") {
    const command = String(args.command ?? args.CommandLine ?? args.cmd ?? "");
    const cwd = typeof (args.cwd ?? args.Cwd) === "string" ? String(args.cwd ?? args.Cwd) : workdir;
    return { kind: "shell", toolName, command, cwd, paths: [], readOnly: false };
  }
  if (
    lower === "write" || lower === "edit" || lower === "multiedit" || lower === "create" || lower === "notebookedit"
    || lower === "write_file" || lower === "edit_file" || lower === "write_to_file"
    || lower === "replace_file_content" || lower === "multi_replace_file_content"
    || lower === "file_change"
  ) {
    return { kind: "write", toolName, command: "", paths: extractPaths(args), readOnly: false };
  }
  if (
    lower === "read" || lower === "view" || lower === "glob" || lower === "grep" || lower === "ls"
    || lower === "read_file" || lower === "view_file" || lower === "list_dir"
    || lower === "find_by_name" || lower === "grep_search" || lower === "list_permissions"
  ) {
    return { kind: "read", toolName, command: "", paths: extractPaths(args), readOnly: true };
  }
  if (lower === "webfetch" || lower === "websearch" || lower === "search_web" || lower === "read_url_content") {
    const url = String(args.url ?? args.Url ?? args.query ?? args.Query ?? "");
    return { kind: "url", toolName, command: "", paths: [], url, readOnly: true };
  }
  if (lower.startsWith("mcp__") || lower === "call_mcp_tool") {
    const parts = lower.startsWith("mcp__") ? toolName.split("__") : [];
    const server = String(args.ServerName ?? args.server ?? parts[1] ?? "");
    const tool = String(args.ToolName ?? args.tool ?? (parts.length > 2 ? parts.slice(2).join("__") : toolName));
    return {
      kind: "mcp",
      toolName,
      command: "",
      paths: [],
      server: server || undefined,
      tool,
      argsSummary: summarizeArgs(args),
      readOnly: false,
    };
  }
  if (lower === "manage_task" || lower === "manage_subagents") {
    const action = String(args.Action ?? args.action ?? "").toLowerCase();
    const readOnly = action === "list" || action === "status";
    return { kind: "other", toolName, command: "", paths: [], argsSummary: summarizeArgs(args), readOnly };
  }
  return { kind: "other" as ActionKind, toolName, command: "", paths: [], argsSummary: summarizeArgs(args), readOnly: false };
}

function summarizeArgs(args: Record<string, unknown>): string {
  try {
    const raw = JSON.stringify(args);
    return raw.length > 300 ? `${raw.slice(0, 297)}…` : raw;
  } catch {
    return "";
  }
}

function activityTitle(toolName: string, args: Record<string, unknown>): string {
  const cmd = args.command ?? args.CommandLine ?? args.cmd;
  if (typeof cmd === "string" && cmd.trim()) {
    const one = cmd.trim().split(/\r?\n/)[0];
    return one.length > 90 ? `${one.slice(0, 87)}…` : one;
  }
  const file = args.file_path ?? args.path ?? args.Path ?? args.TargetFile ?? args.AbsolutePath;
  if (typeof file === "string" && file.trim()) return `${toolName}: ${file.trim()}`;
  const query = args.pattern ?? args.query ?? args.Query ?? args.url ?? args.Url;
  if (typeof query === "string" && query.trim()) return `${toolName}: ${query.trim().slice(0, 80)}`;
  return toolName;
}

function safeWriteLine(child: ChildProcessWithoutNullStreams | null, payload: unknown): boolean {
  if (!child || child.killed || child.exitCode !== null) return false;
  try {
    child.stdin.write(`${JSON.stringify(payload)}\n`, "utf8");
    return true;
  } catch {
    return false;
  }
}

/** How long a CLI gets to exit by itself once its turn has ended and its input is closed. */
const CLI_EXIT_GRACE_MS = 5_000;
/** How long to wait for an ended CLI's process tree to go before reporting the turn's end anyway. */
const CLI_KILL_WAIT_MS = 5_000;

/**
 * Resolves once the CLI has exited and its pipes have closed, or it failed to start. Call right
 * after `spawn`, so the `close` event is never missed.
 */
function whenClosed(child: ChildProcessWithoutNullStreams): Promise<void> {
  return new Promise((resolve) => {
    child.once("close", () => resolve());
    child.once("error", () => resolve());
  });
}

/**
 * Ends a CLI whose turn is over and reports the turn's end only after its process is gone.
 *
 * A turn's end lets the session start the next segment or queued turn (which may `--resume` the
 * same CLI session) and lets callers remove the work directory. While the CLI still runs it holds
 * that directory as its current directory and its session files open, which Windows refuses to
 * delete (EPERM). `endInput` closes stdin and gives the CLI {@link CLI_EXIT_GRACE_MS} to exit by
 * itself before ending its tree; `kill` ends it now (servers that never exit on their own). If the
 * tree still has not closed {@link CLI_KILL_WAIT_MS} after being ended, the end is reported anyway
 * so a stuck process cannot hold the turn open forever.
 */
function reportAfterExit(
  child: ChildProcessWithoutNullStreams,
  closed: Promise<void>,
  how: "endInput" | "kill",
  report: () => void,
): void {
  let reported = false;
  let grace: ReturnType<typeof setTimeout> | undefined;
  const deliver = () => {
    if (reported) return;
    reported = true;
    if (grace) clearTimeout(grace);
    clearTimeout(cap);
    report();
  };
  if (how === "kill") {
    killTree(child, "SIGTERM");
  } else {
    try { child.stdin.end(); } catch { /* ignore */ }
    grace = setTimeout(() => killTree(child, "SIGTERM"), CLI_EXIT_GRACE_MS);
  }
  const cap = setTimeout(deliver, (how === "kill" ? 0 : CLI_EXIT_GRACE_MS) + CLI_KILL_WAIT_MS);
  void closed.then(deliver);
}

/**
 * A turn's input from Claude Code's or Antigravity's `usage`. Both report the cached part beside
 * `input_tokens`, not in it; Cantrip's records count it as part of the input.
 */
export function fullInput(usage: Record<string, unknown>): { inputTokens: number; cachedInputTokens: number } {
  const cachedInputTokens = Number(usage.cache_read_input_tokens ?? usage.cache_read_tokens ?? 0);
  return {
    inputTokens: Number(usage.input_tokens ?? 0) + Number(usage.cache_creation_input_tokens ?? 0) + cachedInputTokens,
    cachedInputTokens,
  };
}

function withAttachmentNote(prompt: string, attachments: string[] | undefined): string {
  if (!attachments?.length) return prompt;
  return `${prompt}\n\nAttached files:\n${attachments.map((p) => `- ${p}`).join("\n")}`;
}

export class StandardHostBackendRuntime implements HostBackendRuntime {
  constructor(private readonly monitor: HostBackendMonitor) {}

  run(request: BackendRunRequest, onEvent: (event: BackendRunEvent) => void): BackendRunHandle {
    if (request.privateLocal) {
      return runPrivateLocal(request, request.privateLocal, onEvent);
    }
    if (request.backend === "Local Model") {
      return runLocalOpenAI(request, onEvent);
    }

    let cancelled = false;
    let innerHandle: BackendRunHandle | null = null;
    const cancel = () => {
      cancelled = true;
      innerHandle?.cancel();
    };

    void this.monitor.resolveBackendCLI(request.backend).then((spec) => {
      if (cancelled) return;
      if (!spec) {
        onEvent({
          type: "failure",
          message: `${request.backend} CLI was not found on this PC. Install it or set its path in Settings → Models.`,
        });
        return;
      }
      switch (request.backend) {
        case "Claude Code":
          innerHandle = runClaudeStream(spec, request, onEvent);
          break;
        case "Antigravity":
          innerHandle = runAntigravityStream(spec, request, onEvent);
          break;
        case "Codex":
          innerHandle = runCodexStream(spec, request, onEvent);
          break;
        case "Copilot":
          innerHandle = runCopilotACP(spec, request, onEvent);
          break;
      }
    }).catch((error) => {
      if (!cancelled) onEvent({ type: "failure", message: error instanceof Error ? error.message : String(error) });
    });

    return {
      cancel,
      steer: (text) => (cancelled || !innerHandle?.steer ? Promise.resolve(false) : innerHandle.steer(text)),
    };
  }
}

// MARK: - 1. Claude Code (stream-json + can_use_tool approvals + --resume)

export function runClaudeStream(
  spec: CommandSpec,
  req: BackendRunRequest,
  onEvent: (event: BackendRunEvent) => void,
): BackendRunHandle {
  const args = [
    "-p",
    "--input-format", "stream-json",
    "--output-format", "stream-json",
    "--verbose",
    "--include-partial-messages",
    "--permission-prompt-tool", "stdio",
  ];
  if (req.resumeSessionID) args.push("--resume", req.resumeSessionID);
  if (req.model && req.model !== "default") args.push("--model", req.model);
  if (req.effort) args.push("--effort", req.effort);

  const cwd = existsSync(req.workdir) ? req.workdir : homedir();
  const child = spawn(spec.executable, [...spec.prefixArgs, ...args], {
    cwd,
    env: { ...process.env, NO_COLOR: "1", CLAUDE_CODE_DISABLE_AUTO_MEMORY: "1" },
    windowsHide: true,
    stdio: ["pipe", "pipe", "pipe"],
  });
  const closed = whenClosed(child);

  let finished = false;
  let sawText = false;
  let buffer = "";
  let stderr = "";
  const activeTools = new Map<string, BackendActivityEvent>();
  /** Assistant messages whose `usage` was already reported: one message is one model call. */
  const reportedCalls = new Set<string>();

  const finish = (event: BackendRunEvent) => {
    if (finished) return;
    finished = true;
    onEvent(event);
  };
  /** The `result` line ends the turn, but the CLI is still running: report once it has exited. */
  const finishAfterExit = (event: BackendRunEvent) => {
    if (finished) return;
    finished = true;
    reportAfterExit(child, closed, "endInput", () => onEvent(event));
  };

  child.stdin.on("error", () => { /* ignore EPIPE */ });
  child.stderr.on("data", (chunk: Buffer) => {
    if (stderr.length < 16_000) stderr += chunk.toString("utf8");
  });

  child.stdout.on("data", (chunk: Buffer) => {
    buffer += chunk.toString("utf8");
    let nl = buffer.indexOf("\n");
    while (nl !== -1) {
      const line = buffer.slice(0, nl).trim();
      buffer = buffer.slice(nl + 1);
      nl = buffer.indexOf("\n");
      if (!line) continue;
      handleLine(line);
    }
  });

  const handleLine = (line: string) => {
    let obj: Record<string, unknown>;
    try {
      obj = JSON.parse(line) as Record<string, unknown>;
    } catch {
      return;
    }
    const type = String(obj.type ?? "");
    if (typeof obj.session_id === "string" && obj.session_id) {
      onEvent({ type: "session", sessionID: obj.session_id });
    }

    if (type === "control_request") {
      const requestID = String(obj.request_id ?? "");
      const inner = (obj.request ?? {}) as Record<string, unknown>;
      if (inner.subtype === "can_use_tool") {
        const toolName = String(inner.tool_name ?? "tool");
        const input = (inner.input ?? {}) as Record<string, unknown>;
        const action = normalizeToolAction(toolName, input, cwd);
        void req.checkTool(action)
          .then((decision) => {
            const response = decision.allow
              ? { behavior: "allow", updatedInput: input }
              : { behavior: "deny", message: decision.reason || "Blocked by Cantrip policy." };
            safeWriteLine(child, {
              type: "control_response",
              response: { subtype: "success", request_id: requestID, response },
            });
          })
          .catch(() => {
            safeWriteLine(child, {
              type: "control_response",
              response: { subtype: "success", request_id: requestID, response: { behavior: "deny", message: "Cantrip policy check failed." } },
            });
          });
      }
      return;
    }

    if (type === "stream_event") {
      const event = (obj.event ?? {}) as Record<string, unknown>;
      if (event.type === "content_block_delta") {
        const delta = (event.delta ?? {}) as Record<string, unknown>;
        if (delta.type === "text_delta" && typeof delta.text === "string" && delta.text) {
          sawText = true;
          onEvent({ type: "textDelta", text: delta.text });
        } else if (delta.type === "thinking_delta" && typeof delta.thinking === "string" && delta.thinking) {
          onEvent({ type: "thinkingDelta", text: delta.thinking });
        }
      }
      return;
    }

    if (type === "assistant") {
      const msg = (obj.message ?? {}) as Record<string, unknown>;
      const callUsage = msg.usage as Record<string, unknown> | undefined;
      if (callUsage && typeof callUsage.input_tokens === "number" && typeof msg.id === "string" && !reportedCalls.has(msg.id)) {
        // The message repeats once per content block; its usage is the call's input, cache writes and reads.
        reportedCalls.add(msg.id);
        const cached = typeof callUsage.cache_read_input_tokens === "number" ? callUsage.cache_read_input_tokens : undefined;
        onEvent({
          type: "modelCall",
          inputTokens: callUsage.input_tokens + Number(callUsage.cache_creation_input_tokens ?? 0) + (cached ?? 0),
          ...(cached !== undefined ? { cachedTokens: cached } : {}),
          ...(typeof obj.parent_tool_use_id === "string" && obj.parent_tool_use_id ? { subagent: true } : {}),
        });
      }
      const content = Array.isArray(msg.content) ? msg.content : [];
      for (const block of content) {
        const b = block as Record<string, unknown>;
        if (b.type === "tool_use" && typeof b.id === "string") {
          const toolName = String(b.name ?? "Tool");
          const input = (b.input ?? {}) as Record<string, unknown>;
          const act: BackendActivityEvent = {
            id: b.id,
            title: activityTitle(toolName, input),
            toolName,
            state: "running",
            input: summarizeArgs(input),
          };
          activeTools.set(b.id, act);
          onEvent({ type: "activity", activity: act });
          onEvent({ type: "status", text: act.title });
        } else if (b.type === "text" && typeof b.text === "string" && b.text && !sawText) {
          sawText = true;
          onEvent({ type: "textDelta", text: b.text });
        }
      }
      return;
    }

    if (type === "user") {
      const msg = (obj.message ?? {}) as Record<string, unknown>;
      const content = Array.isArray(msg.content) ? msg.content : [];
      for (const block of content) {
        const b = block as Record<string, unknown>;
        if (b.type === "tool_result" && typeof b.tool_use_id === "string") {
          const prev = activeTools.get(b.tool_use_id);
          if (prev) {
            const done: BackendActivityEvent = {
              ...prev,
              state: b.is_error === true ? "failed" : "succeeded",
              output: typeof b.content === "string" ? b.content.slice(0, 4000) : undefined,
            };
            activeTools.delete(b.tool_use_id);
            onEvent({ type: "activity", activity: done });
          }
        }
      }
      return;
    }

    if (type === "result") {
      const usage = (obj.usage ?? {}) as Record<string, unknown>;
      if (typeof usage.input_tokens === "number" || typeof usage.output_tokens === "number") {
        onEvent({
          type: "usage",
          ...fullInput(usage),
          outputTokens: Number(usage.output_tokens ?? 0),
        });
      }
      if (!sawText && typeof obj.result === "string" && obj.result) {
        sawText = true;
        onEvent({ type: "textDelta", text: obj.result });
      }
      if (obj.is_error === true) {
        finishAfterExit({ type: "failure", message: String(obj.result ?? "Claude Code reported an error.") });
      } else {
        finishAfterExit({ type: "done" });
      }
    }
  };

  child.on("error", (error) => finish({ type: "failure", message: `Failed to start Claude Code: ${error.message}` }));
  child.on("close", (code) => {
    if (finished) return;
    if (code === 0) finish({ type: "done" });
    else finish({ type: "failure", message: stripAnsi(stderr).trim() || `Claude Code exited with code ${code ?? "?"}.` });
  });

  const sent = safeWriteLine(child, {
    type: "user",
    message: { role: "user", content: withAttachmentNote(req.prompt, req.attachmentPaths) },
  });
  if (!sent) finish({ type: "failure", message: "Could not send prompt to Claude Code." });

  return {
    cancel() {
      if (!finished) finished = true;
      killTree(child, "SIGTERM");
    },
    // A user message written while the turn runs is read by the agent after its current tool call.
    steer(text) {
      if (finished) return Promise.resolve(false);
      return Promise.resolve(safeWriteLine(child, { type: "user", message: { role: "user", content: text } }));
    },
  };
}

// MARK: - 2. Antigravity (stream-json + loopback PreToolUse hook server + --conversation)

function runAntigravityStream(
  spec: CommandSpec,
  req: BackendRunRequest,
  onEvent: (event: BackendRunEvent) => void,
): BackendRunHandle {
  const cwd = existsSync(req.workdir) ? req.workdir : homedir();
  let child: ChildProcessWithoutNullStreams | null = null;
  let hookServer: AgyHookServer | null = null;
  let finished = false;
  let cancelled = false;

  const finish = (event: BackendRunEvent) => {
    if (finished) return;
    finished = true;
    hookServer?.stop();
    hookServer = null;
    onEvent(event);
  };
  /** The `result` line ends the turn, but the CLI is still running: report once it has exited. */
  let finishAfterExit = finish;

  void (async () => {
    try {
      installAgyHook({
        helperDir: join(req.hostDataDir, "hooks-bin"),
        homeDir: req.homeDirOverride,
      });
      const deniedReasons = new Map<string, string>();
      let hookRequestCount = 0;
      let hookedToolSteps = 0;
      hookServer = new AgyHookServer(async (payload) => {
        hookRequestCount += 1;
        const toolCall = (payload.toolCall ?? {}) as Record<string, unknown>;
        const toolName = String(toolCall.name ?? "");
        const args = (toolCall.args ?? {}) as Record<string, unknown>;
        if (!toolName) return { decision: "deny", reason: "Cantrip couldn't read this tool call." };
        const action = normalizeToolAction(toolName, args, cwd);
        const decision = await req.checkTool(action);
        if (!decision.allow) {
          const reason = decision.reason || "Blocked by Cantrip policy.";
          deniedReasons.set(toolName, reason);
          return { decision: "deny", reason };
        }
        return { decision: "auto_approve" };
      });
      await hookServer.start();
      if (cancelled) {
        hookServer.stop();
        return;
      }

      const args = ["--input-format", "stream-json", "--output-format", "stream-json"];
      if (req.resumeSessionID) args.push("--conversation", req.resumeSessionID);
      const model = req.model.trim();
      if (model && model !== "auto") args.push("--model", model);
      const effortFlag = effectiveAgyEffortFlag(model, req.effort);
      if (effortFlag) args.push("--effort", effortFlag);
      // PreToolUse hook enforces Cantrip's policy and approvals; skip agy's internal interactive prompts.
      args.push("--dangerously-skip-permissions");

      const proc = spawn(spec.executable, [...spec.prefixArgs, ...args], {
        cwd,
        env: { ...process.env, NO_COLOR: "1", ...hookServer.env() },
        windowsHide: true,
        stdio: ["pipe", "pipe", "pipe"],
      });
      child = proc;
      const closed = whenClosed(proc);
      finishAfterExit = (event) => {
        if (finished) return;
        finished = true;
        hookServer?.stop();
        hookServer = null;
        reportAfterExit(proc, closed, "endInput", () => onEvent(event));
      };

      let buffer = "";
      let stderr = "";
      let sawText = false;
      const activeTools = new Map<string, BackendActivityEvent>();

      proc.stdin.on("error", () => { /* ignore EPIPE */ });
      proc.stderr.on("data", (chunk: Buffer) => {
        if (stderr.length < 16_000) stderr += chunk.toString("utf8");
      });
      proc.stdout.on("data", (chunk: Buffer) => {
        buffer += chunk.toString("utf8");
        let nl = buffer.indexOf("\n");
        while (nl !== -1) {
          const line = buffer.slice(0, nl).trim();
          buffer = buffer.slice(nl + 1);
          nl = buffer.indexOf("\n");
          if (!line) continue;
          try {
            const obj = JSON.parse(line) as Record<string, unknown>;
            const ev = String(obj.event ?? "");
            if (typeof obj.conversation_id === "string" && obj.conversation_id) {
              onEvent({ type: "session", sessionID: obj.conversation_id });
            }
            if (ev === "step_update" && obj.step_update && typeof obj.step_update === "object") {
              const step = obj.step_update as Record<string, unknown>;
              const state = String(step.state ?? "").toUpperCase();
              const stepType = String(step.step_type ?? "").toLowerCase();
              if (stepType === "agent_response") {
                const thinking = step.thinking_delta ?? step.thinking;
                if (typeof thinking === "string" && thinking) onEvent({ type: "thinkingDelta", text: thinking });
                if (typeof step.text_delta === "string" && step.text_delta) {
                  sawText = true;
                  onEvent({ type: "textDelta", text: step.text_delta });
                }
              } else if (stepType === "tool" || step.tool_info || step.tool_name) {
                const info = (step.tool_info ?? {}) as Record<string, unknown>;
                const toolName = String(info.name ?? step.tool_name ?? "Tool");
                const params = (info.parameters ?? {}) as Record<string, unknown>;
                const toolID = step.step_index !== undefined ? `step-${step.step_index}` : `tool-${toolName}`;
                if (state === "ACTIVE") {
                  const act: BackendActivityEvent = {
                    id: toolID,
                    title: activityTitle(toolName, params),
                    toolName,
                    state: "running",
                    input: summarizeArgs(params),
                  };
                  activeTools.set(toolID, act);
                  onEvent({ type: "activity", activity: act });
                  onEvent({ type: "status", text: act.title });
                } else if (state === "DONE" || state === "ERROR" || state === "CANCELED") {
                  const prev = activeTools.get(toolID) ?? {
                    id: toolID,
                    title: activityTitle(toolName, params),
                    toolName,
                    state: "running" as const,
                  };
                  activeTools.delete(toolID);
                  const denial = deniedReasons.get(toolName);
                  if (denial) deniedReasons.delete(toolName);
                  const failed = state !== "DONE" || Boolean(info.error) || Boolean(denial);
                  onEvent({
                    type: "activity",
                    activity: {
                      ...prev,
                      state: failed ? "failed" : "succeeded",
                      output: denial ?? (typeof info.output === "string" ? info.output.slice(0, 4000) : undefined),
                    },
                  });
                  if (stepType === "tool") {
                    hookedToolSteps += 1;
                    if (hookedToolSteps > hookRequestCount) {
                      killTree(proc, "SIGTERM");
                      finish({
                        type: "failure",
                        message: `Antigravity ran ${toolName} without asking Cantrip's PreToolUse hook first, so Cantrip stopped it.`,
                      });
                      return;
                    }
                  }
                }
              }
            } else if (ev === "result") {
              const res = (obj.result ?? obj) as Record<string, unknown>;
              if (typeof res.conversation_id === "string" && res.conversation_id) {
                onEvent({ type: "session", sessionID: res.conversation_id });
              }
              const usage = (res.usage ?? {}) as Record<string, unknown>;
              if (typeof usage.input_tokens === "number" || typeof usage.output_tokens === "number") {
                onEvent({
                  type: "usage",
                  ...fullInput(usage),
                  outputTokens: Number(usage.output_tokens ?? 0),
                });
              }
              if (!sawText && typeof res.response === "string" && res.response) {
                sawText = true;
                onEvent({ type: "textDelta", text: res.response });
              }
              const status = String(res.status ?? "SUCCESS").toUpperCase();
              if (status === "SUCCESS" || status === "CANCELED" || status === "INTERRUPTED") {
                finishAfterExit({ type: "done" });
              } else {
                finishAfterExit({ type: "failure", message: String(res.error ?? res.response ?? `Antigravity ended with ${status}.`) });
              }
            }
          } catch { /* ignore non-JSON */ }
        }
      });

      proc.on("error", (error) => finish({ type: "failure", message: `Failed to start Antigravity: ${error.message}` }));
      proc.on("close", (code) => {
        if (finished) return;
        if (code === 0) finish({ type: "done" });
        else finish({ type: "failure", message: stripAnsi(stderr).trim() || `Antigravity exited with code ${code ?? "?"}.` });
      });

      safeWriteLine(proc, {
        event: "user",
        message: { content: withAttachmentNote(req.prompt, req.attachmentPaths) },
      });
    } catch (error) {
      finish({ type: "failure", message: error instanceof Error ? error.message : String(error) });
    }
  })();

  return {
    cancel() {
      cancelled = true;
      if (!finished) finished = true;
      hookServer?.stop();
      hookServer = null;
      if (child) killTree(child, "SIGTERM");
    },
  };
}

// MARK: - 3. OpenAI Codex (`codex app-server --listen stdio://` JSON-RPC with per-tool policy/hook approvals)

export function runCodexStream(
  spec: CommandSpec,
  req: BackendRunRequest,
  onEvent: (event: BackendRunEvent) => void,
): BackendRunHandle {
  const cwd = existsSync(req.workdir) ? req.workdir : homedir();
  const prompt = withAttachmentNote(req.prompt, req.attachmentPaths);
  const child = spawn(spec.executable, [...spec.prefixArgs, "app-server", "--listen", "stdio://"], {
    cwd,
    env: { ...process.env, NO_COLOR: "1" },
    windowsHide: true,
    stdio: ["pipe", "pipe", "pipe"],
  });
  const closed = whenClosed(child);

  let finished = false;
  let buffer = "";
  let stderr = "";
  let nextID = 1;
  let threadID = req.resumeSessionID ?? "";
  let turnID = "";
  const pendingRPC = new Map<number, { resolve: (res: Record<string, unknown>) => void; reject: (err: Error) => void }>();
  const itemPaths = new Map<string, string[]>();

  const finish = (event: BackendRunEvent) => {
    if (finished) return;
    finished = true;
    for (const p of pendingRPC.values()) p.reject(new Error("Codex session ended."));
    pendingRPC.clear();
    // The app-server never exits by itself: end it, and report once it is gone.
    reportAfterExit(child, closed, "kill", () => onEvent(event));
  };

  const rpc = (method: string, params: Record<string, unknown>): Promise<Record<string, unknown>> =>
    new Promise((resolvePromise, rejectPromise) => {
      const id = nextID++;
      pendingRPC.set(id, { resolve: resolvePromise, reject: rejectPromise });
      if (!safeWriteLine(child, { jsonrpc: "2.0", id, method, params })) {
        pendingRPC.delete(id);
        rejectPromise(new Error("Could not write to codex app-server."));
      }
    });

  const respondRPC = (id: unknown, result: Record<string, unknown>) => {
    safeWriteLine(child, { jsonrpc: "2.0", id, result });
  };

  child.stdin.on("error", () => { /* ignore EPIPE */ });
  child.stderr.on("data", (chunk: Buffer) => {
    if (stderr.length < 16_000) stderr += chunk.toString("utf8");
  });

  child.stdout.on("data", (chunk: Buffer) => {
    buffer += chunk.toString("utf8");
    let nl = buffer.indexOf("\n");
    while (nl !== -1) {
      const line = buffer.slice(0, nl).trim();
      buffer = buffer.slice(nl + 1);
      nl = buffer.indexOf("\n");
      if (!line) continue;
      let msg: Record<string, unknown>;
      try {
        msg = JSON.parse(line) as Record<string, unknown>;
      } catch {
        continue;
      }

      // Response to one of our JSON-RPC requests
      if (msg.id !== undefined && msg.method === undefined) {
        const waiter = pendingRPC.get(Number(msg.id));
        if (waiter) {
          pendingRPC.delete(Number(msg.id));
          if (msg.error && typeof msg.error === "object") {
            waiter.reject(new Error(String((msg.error as { message?: string }).message ?? "Codex RPC error.")));
          } else {
            waiter.resolve((msg.result ?? {}) as Record<string, unknown>);
          }
        }
        continue;
      }

      const method = String(msg.method ?? "");
      const params = (msg.params ?? {}) as Record<string, unknown>;

      // Server-initiated approval requests -> route through AgentPolicyStore + CantripHookEngine + user approval!
      if (msg.id !== undefined && method) {
        handleCodexApproval(msg.id, method, params);
        continue;
      }

      // Streaming notifications
      if (method === "item/agentMessage/delta" && typeof params.delta === "string") {
        onEvent({ type: "textDelta", text: params.delta });
      } else if ((method === "item/reasoning/textDelta" || method === "item/reasoning/summaryTextDelta") && typeof params.delta === "string") {
        onEvent({ type: "thinkingDelta", text: params.delta });
      } else if (method === "item/started" || method === "item/completed") {
        const item = (params.item ?? {}) as Record<string, unknown>;
        const itemType = String(item.type ?? "");
        const itemID = String(item.id ?? randomUUID());
        if (itemType === "commandExecution") {
          const cmd = String(item.command ?? "shell");
          onEvent({
            type: "activity",
            activity: {
              id: itemID,
              title: cmd.slice(0, 90),
              toolName: "shell",
              state: method === "item/started" ? "running" : item.status === "failed" ? "failed" : "succeeded",
              input: cmd,
              output: typeof item.aggregatedOutput === "string" ? item.aggregatedOutput.slice(0, 4000) : undefined,
            },
          });
        } else if (itemType === "fileChange") {
          const paths = extractPaths(item);
          if (paths.length) itemPaths.set(itemID, paths);
          onEvent({
            type: "activity",
            activity: {
              id: itemID,
              title: paths.length ? `edit: ${paths[0]}` : "File edits",
              toolName: "edit",
              state: method === "item/started" ? "running" : item.status === "failed" ? "failed" : "succeeded",
            },
          });
        }
      } else if (method === "thread/tokenUsage/updated") {
        const usage = ((params.tokenUsage as { last?: Record<string, unknown> } | undefined)?.last ?? {}) as Record<string, unknown>;
        onEvent({
          type: "usage",
          inputTokens: Number(usage.inputTokens ?? 0),
          outputTokens: Number(usage.outputTokens ?? 0),
          cachedInputTokens: Number(usage.cachedInputTokens ?? 0),
        });
        // `last` is one model call: its input is the context that call carried.
        onEvent({
          type: "modelCall",
          inputTokens: typeof usage.inputTokens === "number" ? usage.inputTokens : null,
          ...(typeof usage.cachedInputTokens === "number" ? { cachedTokens: usage.cachedInputTokens } : {}),
          ...(typeof usage.outputTokens === "number" ? { outputTokens: usage.outputTokens } : {}),
        });
      } else if (method === "turn/started") {
        const started = (params.turn ?? {}) as { id?: unknown };
        if (typeof started.id === "string" && started.id) turnID = started.id;
      } else if (method === "turn/completed") {
        const turn = (params.turn ?? {}) as Record<string, unknown>;
        if (turn.status === "failed") {
          const err = (turn.error ?? {}) as { message?: string };
          finish({ type: "failure", message: err.message ?? "Codex could not finish this turn." });
        } else {
          finish({ type: "done" });
        }
      }
    }
  });

  const handleCodexApproval = (id: unknown, method: string, params: Record<string, unknown>) => {
    let action: NormalizedToolAction;
    let accept: Record<string, unknown> = { decision: "accept" };
    let decline: Record<string, unknown> = { decision: "decline" };
    const itemID = typeof params.itemId === "string" ? params.itemId : "";

    if (method === "item/commandExecution/requestApproval" || method === "execCommandApproval") {
      const cmd = Array.isArray(params.command) ? params.command.join(" ") : String(params.command ?? "");
      action = normalizeToolAction("run_command", { CommandLine: cmd }, cwd);
    } else if (method === "item/fileChange/requestApproval" || method === "applyPatchApproval") {
      const paths = [...extractPaths(params), ...(itemID ? (itemPaths.get(itemID) ?? []) : [])];
      action = { kind: "write", toolName: "edit", command: "", paths: [...new Set(paths)], readOnly: false };
    } else if (method === "mcpServer/elicitation/request") {
      const meta = (params._meta ?? {}) as Record<string, unknown>;
      if (meta.codex_approval_kind !== "mcp_tool_call") {
        respondRPC(id, { action: "decline" });
        return;
      }
      action = normalizeToolAction("call_mcp_tool", {
        ServerName: params.serverName ?? "mcp",
        ToolName: meta.tool_name ?? meta.toolName ?? "tool",
        ...(typeof meta.arguments === "object" && meta.arguments ? (meta.arguments as Record<string, unknown>) : {}),
      }, cwd);
      accept = { action: "accept", content: {} };
      decline = { action: "decline" };
    } else {
      respondRPC(id, decline);
      return;
    }

    void req.checkTool(action)
      .then((decision) => respondRPC(id, decision.allow ? accept : decline))
      .catch(() => respondRPC(id, decline));
  };

  child.on("error", (error) => finish({ type: "failure", message: `Failed to start Codex app-server: ${error.message}` }));
  child.on("close", (code) => {
    if (finished) return;
    if (code === 0) finish({ type: "done" });
    else finish({ type: "failure", message: stripAnsi(stderr).trim() || `Codex exited with code ${code ?? "?"}.` });
  });

  void (async () => {
    try {
      await rpc("initialize", { clientInfo: { name: "cantrip-windows-host", version: "1.0" }, capabilities: {} });
      safeWriteLine(child, { jsonrpc: "2.0", method: "initialized", params: {} });
      // Always use approvalPolicy "untrusted" so every mutating command/edit passes through req.checkTool().
      const threadParams: Record<string, unknown> = {
        cwd,
        approvalPolicy: "untrusted",
        sandbox: req.allowActions ? "workspace-write" : "read-only",
        ...(req.model ? { model: req.model } : {}),
      };
      const threadRes = threadID
        ? await rpc("thread/resume", { ...threadParams, threadId: threadID }).catch(() => rpc("thread/start", threadParams))
        : await rpc("thread/start", threadParams);
      const startedID = String((threadRes.thread as { id?: string } | undefined)?.id ?? threadRes.threadId ?? "");
      if (startedID) {
        threadID = startedID;
        onEvent({ type: "session", sessionID: startedID });
      }
      const turnRes = await rpc("turn/start", {
        threadId: threadID,
        input: [{ type: "text", text: prompt }],
        ...(req.model ? { model: req.model } : {}),
        ...(req.effort ? { effort: req.effort } : {}),
      });
      const startedTurn = (turnRes.turn as { id?: unknown } | undefined)?.id;
      if (typeof startedTurn === "string" && startedTurn && !turnID) turnID = startedTurn;
    } catch (error) {
      finish({ type: "failure", message: error instanceof Error ? error.message : String(error) });
    }
  })();

  return {
    cancel() {
      if (!finished) finished = true;
      killTree(child, "SIGTERM");
    },
    // `turn/steer` adds input to the running turn; the agent reads it after its current step.
    steer(text) {
      if (finished || !threadID || !turnID) return Promise.resolve(false);
      return rpc("turn/steer", { threadId: threadID, expectedTurnId: turnID, input: [{ type: "text", text }] })
        .then(() => true, () => false);
    },
  };
}

// MARK: - 4. GitHub Copilot CLI via ACP JSON-RPC 2.0 (--acp --stdio) with per-tool policy/hook approval gating

function acpContentText(value: unknown): string {
  if (!value) return "";
  if (typeof value === "string") return value;
  if (Array.isArray(value)) return value.map(acpContentText).filter(Boolean).join("");
  if (typeof value === "object") {
    const obj = value as Record<string, unknown>;
    if (typeof obj.text === "string") return obj.text;
    if (obj.content !== undefined) return acpContentText(obj.content);
  }
  return "";
}

/** Converts an ACP `toolCall` object into a normalized Cantrip action for AgentPolicyStore + CantripHookEngine. */
export function acpToolToAction(tool: Record<string, unknown>, workdir: string): NormalizedToolAction {
  const raw = (tool.rawInput && typeof tool.rawInput === "object" ? tool.rawInput : {}) as Record<string, unknown>;
  const locations = Array.isArray(tool.locations)
    ? (tool.locations as Array<Record<string, unknown>>).map((l) => String(l?.path ?? "")).filter(Boolean)
    : [];
  const rawPaths = extractPaths(raw);
  const paths = [...new Set([...locations, ...rawPaths])];
  const kind = String(tool.kind ?? "").toLowerCase();
  const title = String(tool.title ?? kind ?? "tool");

  if (kind === "execute") {
    const baseCmd = String(raw.command ?? raw.fullCommandText ?? raw.cmd ?? title);
    const extraArgs = Array.isArray(raw.args)
      ? raw.args.map(String).join(" ")
      : Array.isArray(raw.arguments)
        ? raw.arguments.map(String).join(" ")
        : typeof raw.args === "string"
          ? raw.args
          : "";
    const cmd = extraArgs ? `${baseCmd} ${extraArgs}`.trim() : baseCmd;
    const execCwd = typeof raw.cwd === "string" && raw.cwd.trim() ? raw.cwd.trim() : "";
    const effective = normalizeToolAction("run_command", { CommandLine: cmd }, workdir);
    return execCwd ? { ...effective, paths: [...new Set([...effective.paths, execCwd])] } : effective;
  }
  if (kind === "edit" || kind === "move") {
    return { kind: "write", toolName: title || "edit", command: "", paths, readOnly: false, argsSummary: summarizeArgs(raw) };
  }
  if (kind === "delete") {
    const quoted = paths.map((p) => `'${p.replace(/'/g, "'\\''")}'`).join(" ");
    const shell = normalizeToolAction("run_command", { CommandLine: `rm -- ${quoted || title}` }, workdir);
    return { ...shell, paths, argsSummary: summarizeArgs(raw) };
  }
  if (kind === "fetch") {
    const url = String(raw.url ?? raw.uri ?? raw.Url ?? title);
    return { kind: "url", toolName: title || "fetch", command: "", paths, url, readOnly: true, argsSummary: summarizeArgs(raw) };
  }
  if (kind === "read" || kind === "search" || kind === "think") {
    return { kind: "read", toolName: title || kind, command: "", paths, readOnly: true, argsSummary: summarizeArgs(raw) };
  }
  return {
    kind: "mcp",
    toolName: title || "other",
    tool: title || "other",
    command: "",
    paths,
    readOnly: false,
    argsSummary: summarizeArgs(raw),
  };
}

export function runCopilotACP(
  spec: CommandSpec,
  req: BackendRunRequest,
  onEvent: (event: BackendRunEvent) => void,
): BackendRunHandle {
  const cwd = existsSync(req.workdir) ? req.workdir : homedir();
  const args = ["--acp", "--stdio"];
  if (req.model) args.push("--model", req.model);
  if (req.effort) args.push("--reasoning-effort", req.effort);
  if (req.contextTier && req.contextTier !== "default") args.push("--context", req.contextTier);

  const child = spawn(spec.executable, [...spec.prefixArgs, ...args], {
    cwd,
    env: { ...process.env, NO_COLOR: "1", COPILOT_CLI_DISABLE_MEMORY: "1" },
    windowsHide: true,
    stdio: ["pipe", "pipe", "pipe"],
  });
  const closed = whenClosed(child);

  let finished = false;
  let buffer = "";
  let stderr = "";
  let nextID = 1;
  let sessionID: string | null = null;
  const activeTools = new Map<string, BackendActivityEvent>();
  const pendingRPC = new Map<number, { resolve: (v: Record<string, unknown>) => void; reject: (e: Error) => void }>();

  const finish = (event: BackendRunEvent) => {
    if (finished) return;
    finished = true;
    for (const waiter of pendingRPC.values()) waiter.reject(new Error("Copilot ACP session ended."));
    pendingRPC.clear();
    // The ACP server never exits by itself: end it, and report once it is gone.
    reportAfterExit(child, closed, "kill", () => onEvent(event));
  };

  const rpc = (method: string, params: Record<string, unknown>, timeoutMs = 30_000): Promise<Record<string, unknown>> =>
    new Promise((resolvePromise, rejectPromise) => {
      const id = nextID++;
      const timer = setTimeout(() => {
        if (!pendingRPC.delete(id)) return;
        rejectPromise(new Error(`Copilot ACP timed out waiting for ${method}.`));
      }, timeoutMs);
      timer.unref();
      pendingRPC.set(id, {
        resolve: (v) => { clearTimeout(timer); resolvePromise(v); },
        reject: (e) => { clearTimeout(timer); rejectPromise(e); },
      });
      if (!safeWriteLine(child, { jsonrpc: "2.0", id, method, params })) {
        clearTimeout(timer);
        pendingRPC.delete(id);
        rejectPromise(new Error("Could not write to Copilot ACP process."));
      }
    });

  const respondRPC = (id: unknown, result: Record<string, unknown>) => {
    safeWriteLine(child, { jsonrpc: "2.0", id, result });
  };

  const respondRPCError = (id: unknown, code: number, message: string) => {
    safeWriteLine(child, { jsonrpc: "2.0", id, error: { code, message } });
  };

  const handlePermission = (id: unknown, params: Record<string, unknown>) => {
    const options = Array.isArray(params.options) ? (params.options as Array<Record<string, unknown>>) : [];
    const toolCall = (params.toolCall && typeof params.toolCall === "object" ? params.toolCall : {}) as Record<string, unknown>;
    const action = acpToolToAction(toolCall, cwd);

    const pickOption = (approved: boolean): Record<string, unknown> => {
      // Never fall back to allow_always so future tool calls cannot bypass per-tool policy/hook checks.
      const preferred = approved ? ["allow_once"] : ["reject_once", "reject_always"];
      for (const kind of preferred) {
        const match = options.find((opt) => opt.kind === kind && typeof opt.optionId === "string");
        if (match) return { outcome: "selected", optionId: String(match.optionId) };
      }
      return { outcome: "cancelled" };
    };

    void req.checkTool(action)
      .then((decision) => {
        if (finished) return;
        const approved = decision.allow === true;
        respondRPC(id, { outcome: pickOption(approved) });
        if (!approved) {
          onEvent({
            type: "activity",
            activity: {
              id: String(toolCall.toolCallId ?? randomUUID()),
              title: `Denied: ${action.command || action.paths[0] || action.toolName}`,
              toolName: action.toolName,
              state: "failed",
              output: decision.reason ?? "Blocked by Cantrip policy.",
            },
          });
        }
      })
      .catch((error) => {
        if (finished) return;
        respondRPC(id, { outcome: pickOption(false) });
        onEvent({
          type: "activity",
          activity: {
            id: String(toolCall.toolCallId ?? randomUUID()),
            title: `Denied: ${action.toolName}`,
            toolName: action.toolName,
            state: "failed",
            output: error instanceof Error ? error.message : "Permission check failed.",
          },
        });
      });
  };

  const handleUpdate = (update: Record<string, unknown>) => {
    const kind = String(update.sessionUpdate ?? "");
    if (kind === "agent_message_chunk") {
      const text = acpContentText(update.content);
      if (text) onEvent({ type: "textDelta", text });
    } else if (kind === "agent_thought_chunk") {
      const text = acpContentText(update.content);
      if (text) onEvent({ type: "thinkingDelta", text });
    } else if (kind === "tool_call") {
      const id = String(update.toolCallId ?? randomUUID());
      const toolName = String(update.kind ?? "tool");
      const raw = (update.rawInput && typeof update.rawInput === "object" ? update.rawInput : {}) as Record<string, unknown>;
      const act: BackendActivityEvent = {
        id,
        title: String(update.title ?? activityTitle(toolName, raw)).slice(0, 100),
        toolName,
        state: update.status === "completed" ? "succeeded" : "running",
        input: summarizeArgs(raw),
      };
      activeTools.set(id, act);
      onEvent({ type: "activity", activity: act });
    } else if (kind === "tool_call_update") {
      const id = String(update.toolCallId ?? "");
      if (!id) return;
      const prev = activeTools.get(id) ?? { id, title: "Tool", toolName: "tool", state: "running" as const };
      const st = String(update.status ?? "");
      const state: BackendActivityEvent["state"] =
        st === "completed" ? "succeeded" : st === "failed" ? "failed" : st === "cancelled" ? "cancelled" : prev.state;
      const out = acpContentText(update.content);
      const next: BackendActivityEvent = { ...prev, state, ...(out ? { output: out.slice(0, 4000) } : {}) };
      activeTools.set(id, next);
      onEvent({ type: "activity", activity: next });
    } else if (kind === "plan" && Array.isArray(update.entries)) {
      const entries = update.entries as Array<Record<string, unknown>>;
      const cur = entries.find((e) => e.status === "in_progress") ?? entries[0];
      if (typeof cur?.content === "string" && cur.content) {
        onEvent({ type: "status", text: cur.content.slice(0, 80) });
      }
    }
  };

  child.stdin.on("error", () => { /* ignore EPIPE */ });
  child.stderr.on("data", (chunk: Buffer) => {
    if (stderr.length < 16_000) stderr += chunk.toString("utf8");
  });

  child.stdout.on("data", (chunk: Buffer) => {
    buffer += chunk.toString("utf8");
    let nl = buffer.indexOf("\n");
    while (nl !== -1) {
      const line = buffer.slice(0, nl).trim();
      buffer = buffer.slice(nl + 1);
      nl = buffer.indexOf("\n");
      if (!line) continue;
      let msg: Record<string, unknown>;
      try {
        msg = JSON.parse(line) as Record<string, unknown>;
      } catch {
        continue;
      }
      if (msg.id !== undefined && msg.method === undefined) {
        const waiter = pendingRPC.get(Number(msg.id));
        if (waiter) {
          pendingRPC.delete(Number(msg.id));
          if (msg.error && typeof msg.error === "object") {
            waiter.reject(new Error(String((msg.error as { message?: string }).message ?? "Copilot ACP RPC error.")));
          } else {
            waiter.resolve((msg.result ?? {}) as Record<string, unknown>);
          }
        }
        continue;
      }
      const method = String(msg.method ?? "");
      const params = (msg.params ?? {}) as Record<string, unknown>;
      if (method === "session/update") {
        handleUpdate((params.update ?? {}) as Record<string, unknown>);
      } else if (method === "session/request_permission" && msg.id !== undefined) {
        handlePermission(msg.id, params);
      } else if (msg.id !== undefined) {
        respondRPCError(msg.id, -32601, `Cantrip does not expose client method '${method}'`);
      }
    }
  });

  child.on("error", (error) => finish({ type: "failure", message: `Failed to start Copilot ACP: ${error.message}` }));
  child.on("close", (code) => {
    if (finished) return;
    if (code === 0) finish({ type: "done" });
    else finish({ type: "failure", message: stripAnsi(stderr).trim() || `Copilot ACP exited with code ${code ?? "?"}.` });
  });

  // Build prompt including prior turns when switching backends or starting a fresh ACP process.
  const promptText = req.previousTurns.length
    ? `${req.previousTurns.slice(-8).map((t) => `${t.role === "user" ? "User" : "Assistant"}: ${t.text}`).join("\n\n")}\n\nUser: ${req.prompt}`
    : req.prompt;

  void (async () => {
    try {
      await rpc("initialize", {
        protocolVersion: 1,
        clientCapabilities: { fs: { readTextFile: false, writeTextFile: false }, terminal: false },
        clientInfo: { name: "Cantrip", version: "1.0" },
      }, 15_000);
      const created = await rpc("session/new", { cwd, mcpServers: [] }, 30_000);
      sessionID = typeof created.sessionId === "string" ? created.sessionId : null;
      if (!sessionID) throw new Error("Copilot ACP did not return a sessionId.");
      onEvent({ type: "session", sessionID });

      const promptParts: Array<Record<string, unknown>> = [{ type: "text", text: promptText }];
      if (req.attachmentPaths?.length) {
        promptParts[0] = {
          type: "text",
          text: `${promptText}\n\nAttached files:\n${req.attachmentPaths.map((p) => `- ${p}`).join("\n")}`,
        };
      }
      const res = await rpc("session/prompt", { sessionId: sessionID, prompt: promptParts }, 1_200_000);
      const stopReason = typeof res.stopReason === "string" ? res.stopReason : "";
      if (stopReason && !["end_turn", "completed", "endturn"].includes(stopReason.toLowerCase())) {
        onEvent({ type: "status", text: `Stopped: ${stopReason}` });
      }
      finish({ type: "done" });
    } catch (error) {
      finish({ type: "failure", message: error instanceof Error ? error.message : String(error) });
    }
  })();

  return {
    cancel() {
      if (!finished) {
        finished = true;
        if (sessionID) {
          safeWriteLine(child, { jsonrpc: "2.0", method: "session/cancel", params: { sessionId: sessionID } });
        }
      }
      killTree(child, "SIGTERM");
    },
  };
}

// MARK: - 5. Local OpenAI-Compatible & Private Local (Ollama + OpenAI-compatible) Backends

/** Strict URL policy for Private Local: HTTPS anywhere, plaintext HTTP only on loopback. */
export function validatePrivateLocalURL(raw: string): { ok: true; url: string } | { ok: false; error: string } {
  const trimmed = raw.trim().replace(/\/+$/, "");
  if (!trimmed) return { ok: false, error: "Enter your self-hosted server URL." };
  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    return { ok: false, error: "Invalid server URL." };
  }
  if (parsed.username || parsed.password || parsed.search || parsed.hash) {
    return { ok: false, error: "Server URL cannot contain credentials, query parameters, or fragments." };
  }
  const host = parsed.hostname.toLowerCase();
  const isLoopback = host === "127.0.0.1" || host === "localhost" || host === "::1" || host === "[::1]";
  if (parsed.protocol === "https:") return { ok: true, url: trimmed };
  if (parsed.protocol === "http:" && isLoopback) return { ok: true, url: trimmed };
  return { ok: false, error: "Use https:// for remote self-hosted servers; plain http:// is allowed only on loopback (127.0.0.1 / localhost)." };
}

export async function listPrivateLocalModels(
  baseURL: string,
  api: "ollama" | "openai",
  apiKey?: string,
  fetchImpl: typeof fetch = globalThis.fetch.bind(globalThis),
): Promise<{ status: number; body: Record<string, unknown> }> {
  const checked = validatePrivateLocalURL(baseURL);
  if (!checked.ok) return { status: 422, body: { error: checked.error } };
  const endpoint = api === "ollama"
    ? `${checked.url}/api/tags`
    : checked.url.endsWith("/models") ? checked.url : `${checked.url}/models`;
  try {
    const headers: Record<string, string> = { accept: "application/json" };
    if (api === "openai" && apiKey) headers.authorization = `Bearer ${apiKey}`;
    const res = await fetchImpl(endpoint, { method: "GET", headers, redirect: "manual", credentials: "omit", signal: AbortSignal.timeout(8000) });
    if (!res.ok) return { status: 502, body: { error: `Self-hosted server returned HTTP ${res.status}.` } };
    const json = await res.json() as { models?: Array<{ name?: string; id?: string }>; data?: Array<{ id?: string }> };
    const names = api === "ollama"
      ? (json.models ?? []).map((m) => String(m.name ?? m.id ?? "")).filter(Boolean)
      : (json.data ?? []).map((m) => String(m.id ?? "")).filter(Boolean);
    return { status: 200, body: { models: [...new Set(names)].sort() } };
  } catch (error) {
    return { status: 502, body: { error: `Could not reach self-hosted server: ${error instanceof Error ? error.message : String(error)}` } };
  }
}

/** Returns `apiKey` ONLY when `targetURL` has the exact same origin as the configured `localBaseURL`. */
export function scopedLocalAPIKey(targetURL: string, configuredBaseURL: string, apiKey: string | undefined): string | undefined {
  if (!apiKey || !configuredBaseURL.trim()) return undefined;
  try {
    const a = new URL(targetURL);
    const b = new URL(configuredBaseURL.trim());
    return a.origin.toLowerCase() === b.origin.toLowerCase() ? apiKey : undefined;
  } catch {
    return undefined;
  }
}

function runPrivateLocal(
  req: BackendRunRequest,
  cfg: PrivateLocalConfig,
  onEvent: (event: BackendRunEvent) => void,
): BackendRunHandle {
  const checked = validatePrivateLocalURL(cfg.baseURL);
  if (!checked.ok) {
    onEvent({ type: "failure", message: checked.error });
    return { cancel() {} };
  }
  if (!cfg.model.trim()) {
    onEvent({ type: "failure", message: "Choose a model in Private Local settings first." });
    return { cancel() {} };
  }
  if (cfg.api === "openai") {
    return runOpenAICompatStream(
      {
        baseURL: checked.url,
        model: cfg.model.trim(),
        systemPrompt: cfg.systemPrompt,
        apiKey: scopedLocalAPIKey(checked.url, req.config.localBaseURL, req.localAPIKey),
        previousTurns: req.previousTurns,
        prompt: req.prompt,
      },
      onEvent,
    );
  }
  // Ollama /api/chat NDJSON stream
  const controller = new AbortController();
  let finished = false;
  const finish = (ev: BackendRunEvent) => { if (!finished) { finished = true; onEvent(ev); } };
  void (async () => {
    const messages = [
      ...(cfg.systemPrompt.trim() ? [{ role: "system", content: cfg.systemPrompt.trim() }] : []),
      ...req.previousTurns.slice(-20).map((t) => ({ role: t.role, content: t.text })),
      { role: "user", content: req.prompt },
    ];
    try {
      const response = await fetch(`${checked.url}/api/chat`, {
        method: "POST",
        headers: { "content-type": "application/json", accept: "application/x-ndjson" },
        body: JSON.stringify({
          model: cfg.model.trim(),
          messages,
          stream: true,
          options: { num_ctx: Math.max(1024, Math.min(262_144, cfg.contextWindow || 8192)) },
        }),
        redirect: "manual",
        credentials: "omit",
        signal: controller.signal,
      });
      if (!response.ok || !response.body) {
        const text = await response.text().catch(() => "");
        finish({ type: "failure", message: `Ollama returned HTTP ${response.status}${text ? `: ${text.slice(0, 200)}` : ""}` });
        return;
      }
      const reader = response.body.getReader();
      const decoder = new TextDecoder();
      let buffer = "";
      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        buffer += decoder.decode(value, { stream: true });
        let nl = buffer.indexOf("\n");
        while (nl !== -1) {
          const line = buffer.slice(0, nl).trim();
          buffer = buffer.slice(nl + 1);
          nl = buffer.indexOf("\n");
          if (!line) continue;
          try {
            const obj = JSON.parse(line) as { message?: { content?: string; thinking?: string }; done?: boolean; error?: string };
            if (obj.error) { finish({ type: "failure", message: obj.error }); return; }
            if (obj.message?.thinking) onEvent({ type: "thinkingDelta", text: obj.message.thinking });
            if (obj.message?.content) onEvent({ type: "textDelta", text: obj.message.content });
            if (obj.done) { finish({ type: "done" }); return; }
          } catch { /* ignore partial */ }
        }
      }
      finish({ type: "done" });
    } catch (error) {
      if (controller.signal.aborted) finish({ type: "done" });
      else finish({ type: "failure", message: error instanceof Error ? error.message : String(error) });
    }
  })();
  return { cancel() { finished = true; controller.abort(); } };
}

function runLocalOpenAI(
  req: BackendRunRequest,
  onEvent: (event: BackendRunEvent) => void,
): BackendRunHandle {
  const base = req.config.localBaseURL.trim().replace(/\/+$/, "");
  const model = (req.model || req.config.localModel).trim();
  if (!base) {
    onEvent({ type: "failure", message: "Configure a Local Model Base URL in Settings → Models first." });
    return { cancel() {} };
  }
  if (!model) {
    onEvent({ type: "failure", message: "Configure a Local Model name in Settings → Models first." });
    return { cancel() {} };
  }
  const checked = validatePrivateLocalURL(base);
  if (!checked.ok) {
    onEvent({ type: "failure", message: checked.error });
    return { cancel() {} };
  }
  return runOpenAICompatStream(
    { baseURL: checked.url, model, apiKey: req.localAPIKey, previousTurns: req.previousTurns, prompt: req.prompt },
    onEvent,
  );
}

function runOpenAICompatStream(
  opts: { baseURL: string; model: string; systemPrompt?: string; apiKey?: string; previousTurns: BackendTurnHistory[]; prompt: string },
  onEvent: (event: BackendRunEvent) => void,
): BackendRunHandle {
  const controller = new AbortController();
  let finished = false;
  const finish = (event: BackendRunEvent) => {
    if (finished) return;
    finished = true;
    onEvent(event);
  };

  void (async () => {
    const endpoint = opts.baseURL.endsWith("/chat/completions") ? opts.baseURL : `${opts.baseURL}/chat/completions`;
    const messages = [
      ...(opts.systemPrompt?.trim() ? [{ role: "system", content: opts.systemPrompt.trim() }] : []),
      ...opts.previousTurns.slice(-20).map((t) => ({ role: t.role, content: t.text })),
      { role: "user", content: opts.prompt },
    ];
    const headers: Record<string, string> = { "content-type": "application/json", accept: "text/event-stream" };
    if (opts.apiKey) headers.authorization = `Bearer ${opts.apiKey}`;

    try {
      const response = await fetch(endpoint, {
        method: "POST",
        headers,
        body: JSON.stringify({ model: opts.model, messages, stream: true }),
        redirect: "manual",
        credentials: "omit",
        signal: controller.signal,
      });
      if (!response.ok || !response.body) {
        const text = await response.text().catch(() => "");
        finish({ type: "failure", message: `Local model returned HTTP ${response.status}${text ? `: ${text.slice(0, 240)}` : ""}` });
        return;
      }
      const reader = response.body.getReader();
      const decoder = new TextDecoder();
      let buffer = "";
      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        buffer += decoder.decode(value, { stream: true });
        let nl = buffer.indexOf("\n");
        while (nl !== -1) {
          const line = buffer.slice(0, nl).trim();
          buffer = buffer.slice(nl + 1);
          nl = buffer.indexOf("\n");
          if (!line.startsWith("data:")) continue;
          const payload = line.slice(5).trim();
          if (payload === "[DONE]") {
            finish({ type: "done" });
            return;
          }
          try {
            const parsed = JSON.parse(payload) as {
              choices?: Array<{ delta?: { content?: string; reasoning_content?: string } }>;
              usage?: { prompt_tokens?: number; completion_tokens?: number };
            };
            const delta = parsed.choices?.[0]?.delta;
            if (delta?.reasoning_content) onEvent({ type: "thinkingDelta", text: delta.reasoning_content });
            if (delta?.content) onEvent({ type: "textDelta", text: delta.content });
            if (parsed.usage) {
              onEvent({
                type: "usage",
                inputTokens: parsed.usage.prompt_tokens ?? 0,
                outputTokens: parsed.usage.completion_tokens ?? 0,
              });
            }
          } catch { /* partial chunk */ }
        }
      }
      finish({ type: "done" });
    } catch (error) {
      if (controller.signal.aborted) finish({ type: "done" });
      else finish({ type: "failure", message: error instanceof Error ? error.message : String(error) });
    }
  })();

  return {
    cancel() {
      finished = true;
      controller.abort();
    },
  };
}
