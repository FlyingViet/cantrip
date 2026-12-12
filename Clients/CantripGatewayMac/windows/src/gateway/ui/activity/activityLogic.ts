// Pure rules behind the activity views, ported from CantripSubagentMonitor.swift (CantripSubagentFormat,
// CantripPinnedSubagents, CantripBackgroundTaskButton), CantripHomeBackground.swift (run rows),
// CantripHomeHandoff.swift (handoff cards), CantripHomeView.swift (CantripHomeRunSummaryText) and
// CantripQueueView.swift / PromptTextView.swift. Dates: subagents and handoffs use UnixSeconds;
// background runs and queued runs use AppleReferenceSeconds.
import type {
  BuildQueueBuild, BuildQueuePipeline, BuildQueueSnapshot, HomeBackgroundHandoff, HomeBackgroundQueuedRun, TabBackgroundTasks, HomeBackgroundRun, HomeBackgroundSnapshot, InputDecision, InputRequest,
  RemoteMessage, RemoteSubagent,
} from "../../api/types";
import { plainMentions } from "../../state/tabMentions";
import { parseAutomatedNotice } from "../transcript/automatedNoticeLogic";

export const APPLE_EPOCH = 978307200;

// MARK: Text helpers

export function trimmed(value: string | null | undefined): string {
  return (value ?? "").trim();
}

/** Foundation's `String.capitalized`: each word (split at spaces and hyphens) gets one capital. */
export function capitalized(value: string): string {
  return value.toLowerCase().replace(/(^|[\s\-_.])(\p{L})/gu, (_, gap: string, letter: string) => gap + letter.toUpperCase());
}

// MARK: Durations (CantripSubagentFormat)

export function elapsedSeconds(startedAt: number | undefined, finishedAt: number | undefined, now: number): number {
  if (startedAt === undefined || startedAt === null) return 0;
  const end = finishedAt ?? now;
  return Math.max(0, Math.floor(end - startedAt));
}

/** "45s", "3m 05s", "1h 02m". `now` uses the same epoch as the dates. */
export function elapsedLabel(startedAt: number | undefined, finishedAt: number | undefined, now: number): string {
  const seconds = elapsedSeconds(startedAt, finishedAt, now);
  if (seconds < 60) return `${seconds}s`;
  if (seconds < 3600) return `${Math.floor(seconds / 60)}m ${String(seconds % 60).padStart(2, "0")}s`;
  return `${Math.floor(seconds / 3600)}h ${String(Math.floor((seconds % 3600) / 60)).padStart(2, "0")}m`;
}

const plural = (count: number, one: string, many: string) => `${count} ${count === 1 ? one : many}`;

/** "3 minutes 5 seconds" for screen readers. */
export function elapsedAccessibilityLabel(startedAt: number | undefined, finishedAt: number | undefined, now: number): string {
  const seconds = elapsedSeconds(startedAt, finishedAt, now);
  if (seconds < 60) return plural(seconds, "second", "seconds");
  if (seconds < 3600) {
    const minutes = Math.floor(seconds / 60);
    const remainder = seconds % 60;
    return remainder === 0 ? plural(minutes, "minute", "minutes") : `${plural(minutes, "minute", "minutes")} ${plural(remainder, "second", "seconds")}`;
  }
  const hours = Math.floor(seconds / 3600);
  const minutes = Math.floor((seconds % 3600) / 60);
  return minutes === 0 ? plural(hours, "hour", "hours") : `${plural(hours, "hour", "hours")} ${plural(minutes, "minute", "minutes")}`;
}

export function tokenLabel(tokens: number): string {
  const value = Math.max(0, tokens || 0);
  if (value < 1000) return `${value} tokens`;
  if (value < 1e6) return `${(value / 1000).toFixed(1)}k tokens`;
  return `${(value / 1e6).toFixed(1)}M tokens`;
}

export function tokenAccessibilityLabel(tokens: number): string {
  const value = Math.max(0, tokens || 0);
  if (value < 1000) return `${value} tokens`;
  if (value < 1e6) return `${(value / 1000).toFixed(1)} thousand tokens`;
  return `${(value / 1e6).toFixed(1)} million tokens`;
}

export function stepLabel(count: number): string {
  return plural(Math.max(0, count || 0), "step", "steps");
}

// MARK: Subagents

/** The Mac maps unknown statuses to "working": live, not cancellable. */
export type SubagentState = "queued" | "running" | "idle" | "completed" | "failed" | "cancelled" | "working";

export const QUEUED_HINT = "Starts when the main agent waits for it or finishes its turn.";

export function subagentState(agent: Pick<RemoteSubagent, "status">): SubagentState {
  switch (agent.status) {
    case "queued": case "running": case "idle": case "completed": case "failed": case "cancelled": return agent.status;
    default: return "working";
  }
}

export function isLive(agent: Pick<RemoteSubagent, "status">): boolean {
  const state = subagentState(agent);
  return state === "queued" || state === "running" || state === "idle" || state === "working";
}

export function isCancellableState(agent: Pick<RemoteSubagent, "status">): boolean {
  const state = subagentState(agent);
  return state === "queued" || state === "running" || state === "idle";
}

const STATUS_TEXT: Record<SubagentState, string> = {
  queued: "Queued", running: "Running", idle: "Waiting", completed: "Done", failed: "Failed", cancelled: "Stopped", working: "Working",
};

export function subagentStatusText(agent: Pick<RemoteSubagent, "status">): string {
  return STATUS_TEXT[subagentState(agent)];
}

export function subagentDisplayName(agent: Pick<RemoteSubagent, "name" | "agentType">): string {
  const name = trimmed(agent.name);
  if (name) return name;
  const type = trimmed(agent.agentType);
  return type ? capitalized(type) : "Subagent";
}

/** Stop shows for queued, running or idle agents the backend can stop alone, in a known session. */
export function canStopSubagent(agent: RemoteSubagent, sessionID: string | null | undefined): boolean {
  return isCancellableState(agent) && agent.canCancel === true && trimmed(sessionID) !== "";
}

export function subagentSummaryLine(agent: RemoteSubagent): string | null {
  const summary = trimmed(agent.summary);
  return summary && summary !== subagentDisplayName(agent) ? summary : null;
}

/** "Now: …" — the latest reasoning step title, else the intent (running agents only). */
export function subagentCurrentWork(agent: RemoteSubagent): string | null {
  if (subagentState(agent) !== "running") return null;
  const reasoning = trimmed(agent.reasoning?.[agent.reasoning.length - 1]?.title);
  if (reasoning) return reasoning;
  return trimmed(agent.intent) || null;
}

/** "model · 3m 05s · 1.2k tokens". `now` is UnixSeconds. */
export function subagentMetaLine(agent: RemoteSubagent, now: number): string {
  const parts: string[] = [];
  const model = trimmed(agent.model);
  if (model) parts.push(model);
  parts.push(elapsedLabel(agent.startedAt, agent.finishedAt, now));
  parts.push(tokenLabel(agent.tokens));
  return parts.join(" · ");
}

export function subagentAccessibilityLabel(agent: RemoteSubagent, now: number): string {
  const type = trimmed(agent.agentType);
  return [
    type ? `${capitalized(type)} subagent` : "Subagent",
    subagentDisplayName(agent),
    subagentStatusText(agent).toLowerCase(),
    elapsedAccessibilityLabel(agent.startedAt, agent.finishedAt, now),
    tokenAccessibilityLabel(agent.tokens),
  ].join(", ");
}

/** "Latest 6 of 14 steps" / "3 steps" for the recent tool steps disclosure. */
export function recentStepsTitle(agent: RemoteSubagent): string {
  const shown = agent.recentSteps?.length ?? 0;
  return agent.steps > shown ? `Latest ${shown} of ${agent.steps} steps` : stepLabel(shown);
}

/** More than three cards: live ones stay, finished ones fold into "N finished". */
export function stackLayout(subagents: RemoteSubagent[]): { primary: RemoteSubagent[]; finished: RemoteSubagent[] } {
  if (subagents.length <= 3) return { primary: subagents, finished: [] };
  return { primary: subagents.filter(isLive), finished: subagents.filter((agent) => !isLive(agent)) };
}

export function allSubagents(messages: RemoteMessage[] | undefined): RemoteSubagent[] {
  return (messages ?? []).flatMap((message) => message.subagents ?? []);
}

/** Every background subagent (live and finished) in a transcript. */
export function backgroundSubagents(messages: RemoteMessage[] | undefined): RemoteSubagent[] {
  return allSubagents(messages).filter((agent) => agent.background);
}

export function liveBackgroundSubagents(messages: RemoteMessage[] | undefined): RemoteSubagent[] {
  return backgroundSubagents(messages).filter(isLive);
}

export function liveForegroundSubagents(messages: RemoteMessage[] | undefined): RemoteSubagent[] {
  return allSubagents(messages).filter((agent) => isLive(agent) && !agent.background);
}

// MARK: Background task button

export function activeBackground(subagents: RemoteSubagent[]): RemoteSubagent[] {
  return subagents.filter((agent) => agent.background && isLive(agent));
}

export function backgroundTaskIcon(active: RemoteSubagent[]): "spinner" | "clock" | "paused" {
  if (active.some((agent) => subagentState(agent) === "running" || subagentState(agent) === "working")) return "spinner";
  if (active.every((agent) => subagentState(agent) === "queued")) return "clock";
  return "paused";
}

export function backgroundTaskTitle(count: number): string {
  return `${count} background ${count === 1 ? "task" : "tasks"}`;
}

/** "name · Running · 3m 05s" for the lead task. */
export function backgroundTaskSummary(active: RemoteSubagent[], now: number): string {
  const lead = active[0];
  if (!lead) return "";
  return `${subagentDisplayName(lead)} · ${subagentStatusText(lead)} · ${elapsedLabel(lead.startedAt, lead.finishedAt, now)}`;
}

export function backgroundTaskAccessibilityLabel(active: RemoteSubagent[], now: number): string {
  const lead = active[0];
  if (!lead) return "No background tasks";
  return [
    backgroundTaskTitle(active.length), subagentDisplayName(lead), subagentStatusText(lead),
    elapsedAccessibilityLabel(lead.startedAt, lead.finishedAt, now),
  ].join(", ");
}

export function backgroundTasksStatusLine(tasks: RemoteSubagent[]): string {
  const active = tasks.filter(isLive).length;
  if (active === 0) return "All background tasks have finished.";
  return `${active} ${active === 1 ? "task is" : "tasks are"} still running.`;
}

// MARK: Relative dates ("13 hours ago", "yesterday", "last week")

function startOfDay(date: Date): Date {
  return new Date(date.getFullYear(), date.getMonth(), date.getDate());
}

function calendarDays(from: Date, to: Date): number {
  return Math.round((startOfDay(to).getTime() - startOfDay(from).getTime()) / 86400000);
}

function startOfWeek(date: Date): Date {
  const day = startOfDay(date);
  day.setDate(day.getDate() - day.getDay());
  return day;
}

/** Foundation's `.relative(presentation: .named)`: rounded seconds/minutes/hours, then calendar days, weeks, months, years. */
export function relativeNamed(date: Date, now: number, locale?: string): string {
  const format = new Intl.RelativeTimeFormat(locale, { numeric: "auto" });
  const delta = (date.getTime() - now) / 1000;
  const sign = delta < 0 ? -1 : 1;
  const abs = Math.abs(delta);
  const seconds = Math.round(abs);
  if (seconds < 60) return format.format(sign * seconds, "second");
  const minutes = Math.round(abs / 60);
  if (minutes < 60) return format.format(sign * minutes, "minute");
  const hours = Math.round(abs / 3600);
  if (hours < 24) return format.format(sign * hours, "hour");
  const nowDate = new Date(now);
  const [earlier, later] = sign < 0 ? [date, nowDate] : [nowDate, date];
  const days = Math.max(1, calendarDays(earlier, later));
  if (days < 7) return format.format(sign * days, "day");
  const months = (later.getFullYear() - earlier.getFullYear()) * 12 + later.getMonth() - earlier.getMonth();
  if (days < 28 || months === 0) {
    const weeks = Math.max(1, Math.round((startOfWeek(later).getTime() - startOfWeek(earlier).getTime()) / 604800000));
    return format.format(sign * weeks, "week");
  }
  if (months < 12) return format.format(sign * Math.max(1, months), "month");
  return format.format(sign * Math.max(1, later.getFullYear() - earlier.getFullYear()), "year");
}

// MARK: Background runs (CantripHomeBackgroundRun / CantripHomeBackgroundRunRow)

export function appleToUnix(seconds: number): number {
  return seconds + APPLE_EPOCH;
}

export function runIsRunning(run: HomeBackgroundRun): boolean {
  return run.status === "running";
}

export function runIsHandedOff(run: HomeBackgroundRun): boolean {
  return run.route === "tab";
}

export function runTabHandoff(run: HomeBackgroundRun): HomeBackgroundHandoff | null {
  return runIsHandedOff(run) ? run.handoffs?.[run.handoffs.length - 1] ?? null : null;
}

export function runNeedsInput(run: HomeBackgroundRun): boolean {
  return runIsRunning(run) && ((run.inputs ?? []).length > 0 || run.activity === "Needs your input");
}

/** Running hidden runs waiting on the user, answered in place through their own session. */
export function needsInputRuns(snapshot: HomeBackgroundSnapshot | null | undefined): HomeBackgroundRun[] {
  return (snapshot?.runs ?? []).filter((run) => runNeedsInput(run) && Boolean(run.sessionID));
}

export function otherRuns(snapshot: HomeBackgroundSnapshot | null | undefined): HomeBackgroundRun[] {
  const waiting = new Set(needsInputRuns(snapshot).map((run) => run.id));
  return (snapshot?.runs ?? []).filter((run) => !waiting.has(run.id));
}

/** The sheet polls every 2 s while a run waits on the user, else every 5 s. */
export function backgroundPollDelay(snapshot: HomeBackgroundSnapshot | null | undefined): number {
  return needsInputRuns(snapshot).length ? 2000 : 5000;
}

export function remainingInputs(run: HomeBackgroundRun, answered: ReadonlySet<string>): InputRequest[] {
  return (run.inputs ?? []).filter((request) => !answered.has(request.id));
}

export function runStatusText(run: HomeBackgroundRun): string {
  switch (run.status) {
    case "running": return "Running";
    case "succeeded": return "Done";
    case "failed": return "Failed";
    case "cancelled": return "Stopped";
    case "interrupted": return "Interrupted";
    case "skipped": return "Skipped";
    default: return capitalized(run.status);
  }
}

/** A live run's activity, else its finished summary. */
export function runResult(run: HomeBackgroundRun, sharedActivity?: string): string {
  if (runIsRunning(run)) return trimmed(run.activity ?? sharedActivity) || "Running…";
  return trimmed(run.summary);
}

/** A run handed to a tab shows its handoff card instead of repeating its status. */
export function runShowsResult(run: HomeBackgroundRun, sharedActivity?: string): boolean {
  return runResult(run, sharedActivity) !== "" && !runIsHandedOff(run);
}

export function runCanExpand(run: HomeBackgroundRun, sharedActivity?: string): boolean {
  const result = runResult(run, sharedActivity);
  return runShowsResult(run, sharedActivity) && !runIsRunning(run) && ([...result].length > 120 || result.includes("\n"));
}

export function runTabTitle(run: HomeBackgroundRun): string | null {
  const handoff = runTabHandoff(run);
  if (!handoff) return null;
  return trimmed(handoff.tabTitle) || "its project tab";
}

function repeatsText(repeats: number | undefined): string {
  return (repeats ?? 0) > 0 ? ` · reported ${(repeats ?? 0) + 1} times` : "";
}

/** "Scheduled task · Done 13 hours ago · took 2m 54s". `now` is milliseconds. */
export function runDetail(run: HomeBackgroundRun, now: number, locale?: string): string {
  const kind = run.kind === "incident" ? "Incident" : "Scheduled task";
  const nowApple = now / 1000 - APPLE_EPOCH;
  const elapsed = elapsedLabel(run.startedAt, run.finishedAt, nowApple);
  const repeats = repeatsText(run.repeats);
  const tab = runTabTitle(run);
  if (runIsRunning(run)) {
    if (tab) {
      const state = runTabHandoff(run)?.status === "queued" ? "Queued in" : "Running in";
      return `${kind} · ${state} ${tab} for ${elapsed}${repeats}`;
    }
    return `${kind} · Running for ${elapsed}${repeats}`;
  }
  const when = relativeNamed(new Date(appleToUnix(run.finishedAt ?? run.startedAt) * 1000), now, locale);
  if (run.status === "skipped") return `${kind} · Skipped ${when}${repeats}`;
  const place = tab ? ` in ${tab}` : "";
  return `${kind} · ${runStatusText(run)}${place} ${when} · took ${elapsed}${repeats}`;
}

export function queuedRunDetail(item: HomeBackgroundQueuedRun): string {
  const kind = item.kind === "incident" ? "Incident" : "Scheduled task";
  return `${kind} · ${trimmed(item.reason) || "Waiting"}${repeatsText(item.repeats)}`;
}

// MARK: Tabs' background tasks (CantripTabBackgroundGroup in CantripHomeBackground.swift)

/** Tabs with running background agents, as the Mac listed them. */
export function listedTabTasks(snapshot: HomeBackgroundSnapshot | null | undefined): TabBackgroundTasks[] {
  return (snapshot?.tabTasks ?? []).filter((tab) => Array.isArray(tab.tasks) && tab.tasks.length > 0);
}

/** "1 background task running", for tab rows read aloud. */
export function tabBackgroundLabel(count: number): string {
  return `${count} background ${count === 1 ? "task" : "tasks"} running`;
}

// MARK: Build queue (CantripBuildQueueFormat in CantripHomeBackground.swift)

/** The build queue when it lists anything; dates are UnixSeconds. */
export function listedBuilds(snapshot: HomeBackgroundSnapshot | null | undefined): BuildQueueSnapshot | null {
  const builds = snapshot?.builds;
  return builds && (builds.running?.length || builds.waiting?.length) ? builds : null;
}

/** "Docs site", "Child tab · Docs", "CI · app · TestFlight", "Home background run", "Started outside Cantrip". */
export function buildQueueOrigin(build: BuildQueueBuild): string {
  const tab = trimmed(build.tabTitle);
  switch (build.source) {
    case "ci": return build.job ? `CI · ${build.job}` : "CI job";
    case "background": return "Home background run";
    case "child": return tab ? `Child tab · ${tab}` : "Child tab";
    case "other": return "Started outside Cantrip";
    default: return tab || "A tab";
  }
}

const BUILD_STATES: Record<string, string> = { waitingOnDisk: "Waiting on disk", idle: "Idle", paused: "Paused" };

/** "Waiting on disk", "Idle" or "Paused"; null while it simply runs. */
export function buildQueueState(build: BuildQueueBuild): string | null {
  return BUILD_STATES[build.state ?? ""] ?? null;
}

/** "Now: compile_shaders.py" and the last line of its log; null when neither is known. */
export function buildQueueExtra(build: BuildQueueBuild): string | null {
  const lines = [build.step ? `Now: ${build.step}` : "", build.logLine ? `${build.logFile || "Log"}: ${build.logLine}` : ""].filter(Boolean);
  return lines.length ? lines.join("\n") : null;
}

/** A step's name, or "Step 6" until the job names it. */
export function buildQueueStepName(pipeline: BuildQueuePipeline, step: number): string {
  return (pipeline.steps[step - 1] ?? "").trim() || `Step ${step}`;
}

export function buildQueuePercent(fraction: number | undefined): string | null {
  return typeof fraction === "number" ? `${Math.floor(Math.min(Math.max(fraction, 0), 1) * 100)}%` : null;
}

export type BuildQueueStep = { step: number; name: string; kind: "done" | "now" | "todo"; text: string };

/** Each step with whether it's done, the one it's on or still to come, and its text: "pack", "shaders 99%", "Step 6". */
export function buildQueueSteps(pipeline: BuildQueuePipeline): BuildQueueStep[] {
  const total = pipeline.steps.length;
  const current = Math.min(Math.max(Math.trunc(pipeline.current) || 1, 1), Math.max(total, 1));
  const percent = buildQueuePercent(pipeline.fraction);
  return pipeline.steps.map((_, index) => {
    const step = index + 1, name = buildQueueStepName(pipeline, step);
    const kind = step < current ? "done" : step === current ? "now" : "todo";
    const text = kind === "now" && percent ? `${name} ${percent}` : name;
    return { step, name, kind, text };
  });
}

/** "Step 5 of 6: shaders, 99%. Done: pack, check. Next: Step 6." */
export function buildQueuePipelineLabel(pipeline: BuildQueuePipeline): string {
  const steps = buildQueueSteps(pipeline);
  const now = steps.find((step) => step.kind === "now");
  if (!now) return "";
  const percent = buildQueuePercent(pipeline.fraction);
  const done = steps.filter((step) => step.kind === "done").map((step) => step.name);
  const next = steps.filter((step) => step.kind === "todo").map((step) => step.name);
  return [`Step ${now.step} of ${steps.length}: ${now.name}${percent ? `, ${percent}` : ""}.`,
    done.length ? `Done: ${done.join(", ")}.` : "", next.length ? `Next: ${next.join(", ")}.` : ""].filter(Boolean).join(" ");
}

export function buildQueueOrdinal(n: number): string {
  const suffix = [11, 12, 13].includes(n % 100) ? "th" : ({ 1: "st", 2: "nd", 3: "rd" } as Record<number, string>)[n % 10] ?? "th";
  return `${n}${suffix}`;
}

/** Running (place 0): "Docs site · 3m 12s", "Waiting on disk · A tab · atlas · 2h 00m". Waiting for a slot:
 * "Waiting · 2nd in line · CI job · 45s". Paused: "Paused · A tab · 1h 00m". `now` in UnixSeconds. */
export function buildQueueDetail(build: BuildQueueBuild, place: number, now: number): string {
  const elapsed = elapsedLabel(build.since, undefined, now);
  if (!place || build.state === "paused") {
    return [buildQueueState(build), buildQueueOrigin(build), build.project, elapsed].filter(Boolean).join(" · ");
  }
  return `Waiting · ${place === 1 ? "Next" : `${buildQueueOrdinal(place)} in line`} · ${buildQueueOrigin(build)} · ${elapsed}`;
}

export function buildQueueFootnote(builds: BuildQueueSnapshot): string {
  const order = "Your tabs go first, then child tabs and CI, then Home's background runs.";
  if (!builds.enabled) return "Long jobs running on your Mac. The build queue is off, so builds don't take turns.";
  if (builds.limit < builds.slots) {
    return `1 build at a time while ${builds.reason || "the Mac is busy"} (normally ${builds.slots}). ${order}`;
  }
  return `Up to ${builds.slots === 1 ? "1 build" : `${builds.slots} builds`} at once on your Mac. ${order}`;
}

export type RunIcon = "needsInput" | "tabQueued" | "spinner" | "succeeded" | "failed" | "skipped" | "stopped";

export function runIcon(run: HomeBackgroundRun): RunIcon {
  switch (run.status) {
    case "running":
      if (runNeedsInput(run)) return "needsInput";
      return runTabHandoff(run)?.status === "queued" ? "tabQueued" : "spinner";
    case "succeeded": return "succeeded";
    case "failed": return "failed";
    case "skipped": return "skipped";
    default: return "stopped";
  }
}

/** The VoiceOver announcement after answering a run's request in place. */
export function answerResultText(decision: InputDecision): string {
  switch (decision) {
    case "approve": return "Approved";
    case "deny": return "Denied";
    case "cancel": return "Skipped";
    default: return "Answered";
  }
}

// MARK: "Summary:" sections (CantripHomeRunSummaryText)

export function summaryLines(summary: string): string[] {
  return summary.split(/\r\n|\r|\n/).map((line) => line.replace(/^[ \t]+|[ \t]+$/g, "")).filter((line) => line !== "");
}

/** The "Label: " prefix of a summary line (≤40 characters before ": ", not Markdown syntax). */
export function summaryLabel(line: string): { label: string; rest: string } | null {
  const first = line[0];
  if (!first || "*_#-+>|`[".includes(first)) return null;
  const colon = line.indexOf(": ");
  if (colon < 0 || [...line.slice(0, colon)].length > 40) return null;
  return { label: line.slice(0, colon + 2), rest: line.slice(colon + 2) };
}

/** Lines that each start with a short "Label: ", as a "Summary:" section's do; a full Markdown report isn't. */
export function isLabelledSummary(summary: string): boolean {
  const lines = summaryLines(summary);
  return lines.length >= 2 && lines.length <= 12 && lines.every((line) => summaryLabel(line) !== null);
}

// MARK: Handoff cards (CantripHandoffCard)

type HandoffLike = Pick<HomeBackgroundHandoff, "status" | "latestStatus" | "tabTitle" | "summary" | "prompt"> & { needsInput?: boolean };

export function handoffIsActive(handoff: Pick<HomeBackgroundHandoff, "status">): boolean {
  return handoff.status === "queued" || handoff.status === "running";
}

/** Older Macs only say so in the tab's latest status. */
export function handoffNeedsAnswer(handoff: HandoffLike): boolean {
  if (handoff.status !== "running") return false;
  const latest = trimmed(handoff.latestStatus);
  return handoff.needsInput === true || latest === "Needs your answer" || latest === "Waiting for your input";
}

export function handoffStatusText(handoff: HandoffLike): string {
  if (handoffNeedsAnswer(handoff)) return "Needs your answer";
  switch (handoff.status) {
    case "queued": return "Queued in tab";
    case "running": return "Working in tab";
    case "completed": return "Done in tab";
    case "failed": return "Failed in tab";
    case "cancelled": return "Stopped";
    default: return "Handed off";
  }
}

export function handoffTabTitle(handoff: HandoffLike): string {
  return trimmed(handoff.tabTitle) || "Project tab";
}

export function handoffSummary(handoff: HandoffLike): string {
  return plainMentions(trimmed(handoff.summary) || trimmed(handoff.prompt));
}

// MARK: Queue (CantripQueueView / PromptText)

export const PROMPT_PREVIEW_LIMIT = 1200;
export const PROMPT_PAGE_LIMIT = 4000;

export function promptPreview(text: string): { preview: string; isLong: boolean } {
  const characters = [...text];
  const isLong = characters.length > PROMPT_PREVIEW_LIMIT;
  return { preview: isLong ? characters.slice(0, PROMPT_PREVIEW_LIMIT).join("") : text, isLong };
}

/** The Full prompt reader's pages. */
export function promptPages(text: string): string[] {
  const characters = [...text];
  if (!characters.length) return [""];
  const pages: string[] = [];
  for (let index = 0; index < characters.length; index += PROMPT_PAGE_LIMIT) {
    pages.push(characters.slice(index, index + PROMPT_PAGE_LIMIT).join(""));
  }
  return pages;
}

export function queuePositionLabel(index: number): string {
  return index === 0 ? "Next in queue" : `Queue position ${index + 1}`;
}

/** A queued message as people read it (mention tokens as "@Label"). */
export function queuedText(prompt: { text: string; displayText?: string }): string {
  return plainMentions(prompt.displayText ?? prompt.text);
}

export type QueueTone = "accent" | "info" | "waiting" | "warning" | "danger" | "neutral";

export interface QueuePill {
  id: string;
  label: string;
  icon: "bell" | "pause.circle" | "arrow.triangle.branch" | "hourglass" | "arrow.up.circle" | "link" | "square.stack.3d.up" | "clock";
  tone: QueueTone;
}

export interface QueueItemSummary {
  title: string;
  excerpt: string | null;
  isHandoff: boolean;
  isWaitNotice: boolean;
  dependsOn: string[];
  mergedCount: number | null;
  batchedWithCount: number | null;
  plain: string;
}

export interface QueueBannerSpec {
  kind: "paused" | "failedHold" | "childMergeHold" | "activeWait" | "streaming" | "otherHold";
  icon: "pause.circle" | "exclamationmark.triangle" | "arrow.triangle.branch" | "hourglass" | "bolt" | "clock";
  tone: QueueTone;
  title: string;
  subtitle: string | null;
  waitTitles: string[];
  action: "resume" | "pause" | null;
}

const MAX_QUEUE_PILLS = 3;

function stripMarkdownLine(line: string): string {
  return line
    .trim()
    .replace(/^>+\s*/, "")
    .replace(/^#{1,6}\s+/, "")
    .replace(/^([-*+]|\d{1,9}[.)])\s+/, "")
    .trim();
}

function shortenLabel(text: string, limit: number): string {
  const single = text.replace(/\s+/g, " ").trim();
  if (single.length <= limit) return single;
  const slice = single.slice(0, limit);
  const space = slice.lastIndexOf(" ");
  const cut = space > limit / 2 ? slice.slice(0, space) : slice;
  return `${cut.replace(/[\s.,;:!?-]+$/, "")}…`;
}

function firstSentence(line: string): string {
  if (line.length <= 72) return line;
  const match = line.match(/^(.{18,}?[.!?])(?=\s|$)/);
  return match ? match[1] : line;
}

function extractQueueDependencies(text: string): string[] {
  const out: string[] = [];
  const seen = new Set<string>();
  for (const para of text.split("\n\n")) {
    const t = para.trim();
    if (!t.startsWith("Depends on:")) continue;
    const body = t.slice("Depends on:".length).trim();
    if (body && !seen.has(body.toLowerCase())) {
      seen.add(body.toLowerCase());
      out.push(body);
    }
  }
  return out;
}

function cleanQueueBody(plain: string): string {
  const paragraphs = plain.split("\n\n").map((p) => p.trim()).filter(Boolean);
  if (paragraphs[0]?.startsWith("(Handed off by")) paragraphs.shift();
  const kept = paragraphs.filter((p) =>
    !p.startsWith("Depends on:")
    && !p.startsWith("The user's message in Cantrip Home")
    && !p.startsWith("When you finish, end your final reply")
    && !p.startsWith("(Coding Specialist Agents")
    && !p.startsWith("(Persistent memory"));
  if (!kept.length) return plain;
  if (kept[0].startsWith("Goal:")) kept[0] = kept[0].slice(5).trim();
  else if (kept[0].startsWith("Consolidated request (")) {
    const colon = kept[0].indexOf(":");
    if (colon >= 0) {
      const tail = kept[0].slice(colon + 1).trim();
      if (tail) kept[0] = tail;
    }
  }
  return kept.join("\n\n");
}

export function queueItemSummary(prompt: {
  text: string;
  displayText?: string;
  images?: { id: string }[];
  plan?: { title?: string };
  handoffID?: string;
  handoffSummary?: string;
  dependsOn?: string[];
  isWaitNotice?: boolean;
  waitNoticeTitle?: string;
  mergedCount?: number;
  batchedWithCount?: number;
}): QueueItemSummary {
  const plain = queuedText(prompt).replace(/\r\n/g, "\n").trim();
  const isHandoff = Boolean(prompt.handoffID || plain.startsWith("(Handed off by"));
  const isWaitNotice = Boolean(prompt.isWaitNotice || plain.startsWith("(Automated: your wait "));
  const deps = prompt.dependsOn?.filter((d) => d.trim()).length
    ? prompt.dependsOn.filter((d) => d.trim())
    : extractQueueDependencies(plain);
  const mergedMatch = plain.match(/merged from (\d+) queued items/);
  const rawMerged = prompt.mergedCount ?? (mergedMatch ? Number(mergedMatch[1]) : null);
  const body = cleanQueueBody(plain);

  const autoNotice = parseAutomatedNotice(plain);
  let title = "";
  if (isWaitNotice && trimmed(prompt.waitNoticeTitle)) title = trimmed(prompt.waitNoticeTitle);
  else if (autoNotice?.title) title = shortenLabel(autoNotice.title, 96);
  else if (trimmed(prompt.handoffSummary)) title = shortenLabel(trimmed(prompt.handoffSummary), 96);
  else if (trimmed(prompt.plan?.title)) title = shortenLabel(trimmed(prompt.plan?.title), 96);
  else {
    const first = body.split("\n").map(stripMarkdownLine).find(Boolean) ?? "";
    title = first ? shortenLabel(firstSentence(first), 96) : (prompt.images?.length ? `${prompt.images.length} attached ${prompt.images.length === 1 ? "image" : "images"}` : "Queued prompt");
  }

  const condensed = autoNotice
    ? (autoNotice.detail || autoNotice.compactPreview)
    : body.split("\n").map(stripMarkdownLine).filter(Boolean).slice(0, 4).join(" ").replace(/\s+/g, " ").trim();
  const normTitle = title.replace(/[….]+$/, "").toLowerCase();
  const normBody = condensed.replace(/[….]+$/, "").toLowerCase();
  let excerpt: string | null = null;
  if (condensed && normBody !== normTitle) {
    if (normBody.startsWith(normTitle)) {
      const rest = condensed.slice(normTitle.length).replace(/^[\s.:—-]+/, "").trim();
      excerpt = rest ? shortenLabel(rest, 160) : null;
    } else {
      excerpt = shortenLabel(condensed, 160);
    }
  }

  return {
    title,
    excerpt,
    isHandoff,
    isWaitNotice,
    dependsOn: deps,
    mergedCount: rawMerged && rawMerged >= 2 ? rawMerged : null,
    batchedWithCount: prompt.batchedWithCount && prompt.batchedWithCount >= 2 ? prompt.batchedWithCount : null,
    plain,
  };
}

export function isQueueItemForkEligible(
  prompt: { text: string },
  summary: QueueItemSummary,
  supportsChildTabs: boolean,
  unavailableReason: string | null,
): boolean {
  if (!supportsChildTabs || unavailableReason) return false;
  if (summary.isWaitNotice || summary.dependsOn.length > 0) return false;
  const raw = prompt.text.trim();
  return !raw.startsWith("/") && !raw.startsWith("!");
}

export function queueItemPills(
  prompt: { plan?: { kind?: string } },
  summary: QueueItemSummary,
  index: number,
  options: { isPaused: boolean; activeWaitHold: boolean; childMergeHold: boolean },
): { visible: QueuePill[]; overflowCount: number } {
  const all: QueuePill[] = [];
  if (summary.isWaitNotice) {
    all.push({ id: "wait-notice", label: "Wait notice", icon: "bell", tone: "info" });
  } else if (index === 0) {
    if (options.isPaused) all.push({ id: "paused", label: "Paused", icon: "pause.circle", tone: "warning" });
    else if (options.childMergeHold) all.push({ id: "child-merge", label: "Child merging", icon: "arrow.triangle.branch", tone: "info" });
    else if (options.activeWaitHold) all.push({ id: "wait-hold", label: "Waiting on wait", icon: "hourglass", tone: "waiting" });
    else all.push({ id: "next", label: "Next", icon: "arrow.up.circle", tone: "accent" });
  }
  if (summary.dependsOn.length === 1) {
    all.push({ id: "depends", label: `Depends on: ${shortenLabel(summary.dependsOn[0], 34)}`, icon: "link", tone: "warning" });
  } else if (summary.dependsOn.length > 1) {
    all.push({ id: "depends", label: `Blocked by ${summary.dependsOn.length}`, icon: "link", tone: "warning" });
  }
  if (summary.mergedCount) {
    all.push({ id: "merged", label: `Merged ×${summary.mergedCount}`, icon: "arrow.triangle.branch", tone: "info" });
  }
  if (summary.batchedWithCount) {
    all.push({ id: "batch", label: `Batch ×${summary.batchedWithCount}`, icon: "square.stack.3d.up", tone: "info" });
  } else if (prompt.plan?.kind === "batch") {
    all.push({ id: "batch", label: "Batched", icon: "square.stack.3d.up", tone: "info" });
  }
  if (prompt.plan?.kind === "fork" && !summary.dependsOn.length && !summary.isWaitNotice) {
    all.push({ id: "plan-fork", label: "Child tab suggested", icon: "arrow.triangle.branch", tone: "info" });
  } else if (prompt.plan?.kind === "wait") {
    all.push({ id: "plan-wait", label: "Waiting", icon: "clock", tone: "neutral" });
  }
  return {
    visible: all.slice(0, MAX_QUEUE_PILLS),
    overflowCount: Math.max(0, all.length - MAX_QUEUE_PILLS),
  };
}

export function queueBanner(session: {
  queuedCount: number;
  isStreaming: boolean;
  status?: string;
  deliveryStatus?: string;
  queuePaused?: boolean;
  queueHoldReason?: string;
  activeWaitCount?: number;
  activeWaitTitles?: string[];
  childMergeHold?: boolean;
  queueHeldByFailedRun?: boolean;
  currentTaskSummary?: string;
  supportsQueuePauseControl?: boolean;
}): QueueBannerSpec | null {
  const count = session.queuedCount;
  const countLabel = `${count} ${count === 1 ? "message" : "messages"}`;
  const canPause = session.supportsQueuePauseControl === true && count > 0;

  if (session.queuePaused === true) {
    return {
      kind: "paused",
      icon: "pause.circle",
      tone: "warning",
      title: "Queue paused",
      subtitle: session.isStreaming
        ? "Current work continues unaffected; queued items wait for Resume."
        : "Resume to run from #1, or Send now on a single item.",
      waitTitles: [],
      action: "resume",
    };
  }
  if (session.queueHeldByFailedRun === true) {
    return {
      kind: "failedHold",
      icon: "exclamationmark.triangle",
      tone: "danger",
      title: "Queue stopped after an error",
      subtitle: session.currentTaskSummary || session.deliveryStatus || "Continue the stopped run in chat, or Send now on a queued item.",
      waitTitles: [],
      action: null,
    };
  }
  if (session.childMergeHold === true) {
    return {
      kind: "childMergeHold",
      icon: "arrow.triangle.branch",
      tone: "info",
      title: "Waiting for child tab to merge",
      subtitle: session.currentTaskSummary || "Queued items resume automatically once the merge finishes.",
      waitTitles: [],
      action: canPause ? "pause" : null,
    };
  }
  const waitTitles = (session.activeWaitTitles ?? []).filter((t) => t.trim());
  const waitCount = Math.max(session.activeWaitCount ?? 0, waitTitles.length);
  if (waitCount > 0) {
    return {
      kind: "activeWait",
      icon: "hourglass",
      tone: "waiting",
      title: waitCount === 1 && waitTitles[0]
        ? `Waiting for “${waitTitles[0]}”`
        : waitCount > 1
          ? `Waiting on ${waitCount} active waits`
          : "Waiting on an active wait",
      subtitle: `${countLabel} will run once ${waitCount === 1 ? "this wait finishes" : "all waits finish"}.`,
      waitTitles,
      action: canPause ? "pause" : null,
    };
  }
  if (session.isStreaming) {
    return {
      kind: "streaming",
      icon: "bolt",
      tone: "accent",
      title: "Current task running",
      subtitle: session.currentTaskSummary
        || (session.status ? `${session.status} · ${countLabel} will follow` : `${countLabel} will follow in order.`),
      waitTitles: [],
      action: canPause ? "pause" : null,
    };
  }
  if (session.queueHoldReason) {
    return {
      kind: "otherHold",
      icon: "clock",
      tone: "warning",
      title: "Queue held",
      subtitle: session.deliveryStatus || `Waiting: ${session.queueHoldReason}.`,
      waitTitles: [],
      action: null,
    };
  }
  return null;
}

export function orderedMergeIDs(selected: ReadonlySet<string>, queued: readonly { id: string }[]): string[] {
  return queued.map((q) => q.id).filter((id) => selected.has(id));
}

export function movedToEdge(id: string, toTop: boolean, queued: readonly { id: string }[]): string[] {
  const ids = queued.map((q) => q.id);
  const index = ids.indexOf(id);
  if (index < 0) return ids;
  ids.splice(index, 1);
  if (toTop) ids.unshift(id);
  else ids.push(id);
  return ids;
}
