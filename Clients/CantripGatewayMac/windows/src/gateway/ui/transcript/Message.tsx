// One transcript row (Hermes TurnView): prompt bubbles, replies with their lane badge, reasoning steps,
// MCP apps, finished subagents placed where they ended, handoff cards, errors and fresh-start dividers.
import type { ComponentChildren, JSX } from "preact";
import { useEffect, useRef, useState } from "preact/hooks";
import { cachedImage, loadImage } from "../../api/client";
import type {
  MessageImageRef, PromptUsage, RemoteDelegation, RemoteHandoffResult, RemoteMessage, RemoteReasoningStep,
  RemoteSessionSummary, RemoteSubagent,
} from "../../api/types";
import { now } from "../../state/clock";
import { canDeleteMessage, DELETE_MESSAGE_CONFIRMATION, DELETE_MESSAGE_LABEL } from "../../state/deleteMessage";
import { makeReplyDraft, selectedQuoteInElement, type ReplyDraft } from "../../state/messageReply";
import { clockTime, compactTokens, elapsed, isBusy, subagentLive } from "../../state/format";
import * as nav from "../../state/nav";
import * as remote from "../../state/remote";
import { homeSpaces, matchMentionedSpace } from "../../state/agentsAndSpaces";
import { mentionSafeCut, plainMentions, plainMentionsDeep } from "../../state/tabMentions";
import { threadReplies, threadTag, type ThreadLine } from "../../state/threads";
import { SubagentStack } from "../activity/Subagents";
import {
  buildTurnActivityModel,
  formatActivityClock,
  standaloneConsultationModel,
  TurnActivityStrip,
} from "../activity/TurnActivity";
import { hasTurnReasoning, TurnReasoningChip } from "../activity/ReasoningInspector";
import { Icon, StatusIcon, symbolIcon } from "../icons";
import { Pip } from "../pip/Pip";
import { mascotOutfit } from "../pip/prefs";
import { sanitizeAccentHex } from "../spaces/spaceKit";
import { confirmDialog, MenuButton, openMenu, Spinner, toast, type MenuEntry } from "../kit";
import { copyImage, openViewer } from "../viewer";
import { ChildResultCard } from "./ChildTabs";
import { AutomatedNoticeRow } from "./AutomatedNotice";
import { parseAutomatedNotice } from "./automatedNoticeLogic";
import { TurnEndLine } from "./TurnEndLine";
import { MCPAppStack } from "./MCPApp";
import { BrowserCard, latestBrowserActivityKey, showsBrowserPreview } from "./BrowserPreview";
import { MentionText } from "./TabMentions";
import { MuseRequestCard } from "./MuseRequest";
import { ActionBrokerCard } from "./ActionBrokerCard";
import { Markdown, type InlineImages } from "./Markdown";
import { ReplyMarkdown } from "./ReplyMarkdown";
import { checkpointTitle, countCheckpoints, replyPieces } from "./replyCheckpoints";
import { latestNote, replyBlockStarts, workFold, workSummary, type WorkFold } from "./workNotes";
import { CardStack } from "./Cards";
import { PrivacyBadgeLine } from "./PrivacyBadge";
import { LinkPreviewStack, PlaceCardView, WeatherCardView } from "./RichCards";
import { ThreadLaneRow, ThreadQuote, ThreadRepliesButton } from "./ThreadTags";

export type Lane = "home" | "tab";

// MARK: Images

/** A Mac image (generated preview or attachment) loaded through the API as a thumbnail. */
export function MacImage(props: { sessionID: string; image: MessageImageRef; label: string; kind: "preview" | "attachment" | "input"; index?: number }): JSX.Element {
  const { sessionID, image } = props;
  const key = `${sessionID}:${image.id}:thumb`;
  const [src, setSrc] = useState<string | null>(cachedImage(key) ?? null);
  const [error, setError] = useState<string | null>(null);
  const [attempt, setAttempt] = useState(0);
  const ref = useRef<HTMLButtonElement>(null);

  useEffect(() => {
    if (src) return;
    let live = true;
    const start = () => loadImage(sessionID, image.id).then((url) => { if (live) setSrc(url); }, (failure: Error) => { if (live) setError(failure.message); });
    // Load when close to the viewport, like the web client.
    const node = ref.current;
    if (!node || !("IntersectionObserver" in window)) { void start(); return () => { live = false; }; }
    const observer = new IntersectionObserver((entries) => {
      if (entries.some((entry) => entry.isIntersecting)) { observer.disconnect(); void start(); }
    }, { rootMargin: "900px 0px" });
    observer.observe(node);
    return () => { live = false; observer.disconnect(); };
  }, [sessionID, image.id, attempt]);

  const open = () => {
    if (src) openViewer({ title: props.label, placeholder: src, load: () => loadImage(sessionID, image.id, true) });
    else if (error) { setError(null); setAttempt((value) => value + 1); }
  };
  const copy = () => {
    loadImage(sessionID, image.id, true)
      .catch(() => src)
      .then((resolved) => {
        if (!resolved) throw new Error("Image isn't loaded yet.");
        return copyImage(resolved);
      })
      .then(() => toast("Copied the image."), (failure: Error) => toast(`Couldn't copy the image: ${failure.message}`));
  };
  const onContextMenu = (event: MouseEvent) => {
    if (!src) return;
    event.preventDefault();
    event.stopPropagation();
    openMenu({ x: event.clientX, y: event.clientY }, [
      { label: "Copy Image", icon: "doc.on.doc", onSelect: copy },
      { label: "View Full Size", icon: "photo", onSelect: open },
    ], { label: props.label });
  };
  return (
    <button ref={ref} type="button" class={`mac-image ${props.kind}${error ? " failed" : ""}`} onClick={open}
      onContextMenu={onContextMenu}
      aria-label={error ? `${props.label}. Could not load. Activate to retry.` : src ? `${props.label}. View full image.` : `${props.label}. Loading.`}
      title={error ?? undefined}>
      {src ? <img src={src} alt="" /> : error ? (
        props.kind === "preview" ? (
          <span class="mac-image-error"><span class="row"><Icon name="photo" /> Preview unavailable</span><span>{error}</span><strong>Click to retry</strong></span>
        ) : <span class="mac-image-error small"><Icon name="photo" /><span class="caption">Retry</span></span>
      ) : props.kind === "preview" ? <span class="mac-image-loading"><Spinner /> Loading preview…</span> : <Spinner />}
    </button>
  );
}

function ImageGallery(props: { sessionID: string; images: MessageImageRef[] }): JSX.Element | null {
  if (!props.images.length) return null;
  return (
    <div class="image-gallery">
      {props.images.map((image, index) => (
        <MacImage key={image.id} sessionID={props.sessionID} image={image} kind="attachment" label={`Attached image ${index + 1}`} index={index} />
      ))}
    </div>
  );
}

export function inlineImages(sessionID: string, images: MessageImageRef[] | undefined): InlineImages | null {
  if (!images?.length) return null;
  return {
    sessionID,
    images: new Map(images.map((image) => [image.id, image])),
    render: (image, alt) => <MacImage sessionID={sessionID} image={image} kind="preview" label={alt || image.altText || "Generated image"} />,
    link: (image, children) => (
      <button type="button" class="preview-link" onClick={() => openViewer({
        title: image.altText || "Preview", placeholder: cachedImage(`${sessionID}:${image.id}:thumb`),
        load: () => loadImage(sessionID, image.id, true),
      })}>{children}</button>
    ),
  };
}

// MARK: Prompts

const PREVIEW_LIMIT = 1200;

function PromptText(props: { text: string }): JSX.Element {
  const long = props.text.length > PREVIEW_LIMIT;
  const preview = long ? props.text.slice(0, mentionSafeCut(props.text, PREVIEW_LIMIT)) : props.text;
  return (
    <div class="prompt-text">
      <div class={`selectable${long ? " clipped" : ""}`}><MentionText text={preview} /></div>
      {long ? (
        <button type="button" class="read-full" title="Only the preview is shortened. The complete prompt is sent."
          onClick={() => { nav.sheet.value = { kind: "promptReader", title: "Full prompt", text: plainMentions(props.text) }; }}>
          Read full prompt
        </button>
      ) : null}
    </div>
  );
}

function usageSummary(usage: PromptUsage): string {
  if (usage.contextTokens != null) {
    const limit = usage.contextLimit && usage.contextLimit > 0 ? ` · ${percent(usage.contextTokens, usage.contextLimit)} of ${compactTokens(usage.contextLimit)}` : "";
    return `${compactTokens(usage.contextTokens)} tokens of context${limit}`;
  }
  if (usage.messageTokens != null) return `About ${compactTokens(usage.messageTokens)} tokens sent`;
  return `${compactTokens(usage.inputTokens || 0)} input tokens`;
}

function percent(part: number, whole: number): string {
  if (!(whole > 0)) return "0%";
  const value = (part / whole) * 100;
  return value > 0 && value < 1 ? "<1%" : `${Math.round(value)}%`;
}

const USAGE_FOOTNOTE = "Token counts come from the model provider. “This message” includes memory and context Cantrip added, estimated at about 4 characters per token. Run totals include subagents and every step’s model call.";

function PromptUsageLine(props: { usage: PromptUsage }): JSX.Element {
  const [open, setOpen] = useState(false);
  const u = props.usage;
  const n = (value: number) => value.toLocaleString();
  const sent = [
    u.contextTokens != null && ["Total", n(u.contextTokens) + (u.contextLimit && u.contextLimit > 0 ? ` of ${n(u.contextLimit)}` : "")],
    u.systemTokens != null && ["System instructions", n(u.systemTokens)],
    u.toolTokens != null && ["Tool definitions", n(u.toolTokens)],
    u.conversationTokens != null && ["Conversation", n(u.conversationTokens)],
    u.messageTokens != null && ["This message", `≈ ${n(u.messageTokens)}`],
    u.messageTokens != null && (u.addedTokens ?? 0) > 0 && ["Added by Cantrip", `≈ ${n(u.addedTokens!)}`],
  ].filter(Boolean) as [string, string][];
  const run: [string, string][] = [];
  if (u.modelCalls > 0) {
    run.push(["Model calls", n(u.modelCalls)],
      ["Input tokens", n(u.inputTokens) + (u.inputTokens > 0 && u.cachedInputTokens > 0 ? ` (${percent(u.cachedInputTokens, u.inputTokens)} cached)` : "")],
      ["Output tokens", n(u.outputTokens)]);
  }
  if (u.latestContextTokens != null && u.latestContextTokens !== u.contextTokens) run.push(["Latest context", n(u.latestContextTokens)]);
  return (
    <Popover open={open} onClose={() => setOpen(false)} align="end" anchor={
      <button type="button" class="usage-line" aria-label={`Prompt context: ${usageSummary(u)}`} aria-expanded={open ? "true" : "false"}
        title="Shows the token breakdown" onClick={() => setOpen(!open)}>
        <Icon name="gauge.with.dots.needle.33percent" size={12} />
        <span>{usageSummary(u)}</span>
      </button>
    }>
      <div class="usage-details">
        {[["When sent", sent], ["This run", run] as const].map(([title, rows]) => (rows as [string, string][]).length ? (
          <div key={title as string} class="usage-section">
            <div class="usage-title">{title as string}</div>
            {(rows as [string, string][]).map(([label, value]) => <div key={label} class="usage-row"><span>{label}</span><span class="mono-digits">{value}</span></div>)}
          </div>
        ) : null)}
        <p class="caption muted">{USAGE_FOOTNOTE}</p>
      </div>
    </Popover>
  );
}

/** A small popover panel anchored under its button; Escape or a click outside closes it. */
export function Popover(props: { open: boolean; onClose: () => void; anchor: JSX.Element; children: ComponentChildren; align?: "start" | "end" }): JSX.Element {
  const ref = useRef<HTMLSpanElement>(null);
  useEffect(() => {
    if (!props.open) return;
    const onDown = (event: PointerEvent) => { if (!ref.current?.contains(event.target as Node)) props.onClose(); };
    const onKey = (event: KeyboardEvent) => { if (event.key === "Escape") { event.stopPropagation(); props.onClose(); } };
    document.addEventListener("pointerdown", onDown, true);
    document.addEventListener("keydown", onKey, true);
    return () => { document.removeEventListener("pointerdown", onDown, true); document.removeEventListener("keydown", onKey, true); };
  }, [props.open]);
  return (
    <span class="popover-anchor" ref={ref}>
      {props.anchor}
      {props.open ? <div class={`popover ${props.align ?? "start"}`} role="dialog">{props.children}</div> : null}
    </span>
  );
}

// MARK: Replies

function LaneBadge(props: { lane: Lane; clock?: string }): JSX.Element {
  const badge = props.lane === "home"
    ? <span class="lane-badge home"><Icon name="house" size={12} />Home · Cantrip</span>
    : <span class="lane-badge tab"><Icon name="rectangle.stack" size={12} />Tab · Cantrip</span>;
  if (!props.clock) return badge;
  return <span class="lane-with-clock">{badge}<span class="msg-clock mono-digits">{props.clock}</span></span>;
}

function stepLabel(count: number): string {
  return `${count} ${count === 1 ? "step" : "steps"}`;
}

/** Host steps, or the whole reasoning as one step from Macs that don't split it. */
function reasoningSteps(message: RemoteMessage): RemoteReasoningStep[] {
  const steps = (message.reasoning ?? []).filter((step) => step.title || step.text);
  if (steps.length) return steps;
  const text = message.thinking?.trim() ?? "";
  return text ? [{ title: "Reasoning", text, number: 1 }] : [];
}

/** `load`: the steps are titles only (the Mac sent `reasoningBytes`); their text loads once it's opened. */
function ReasoningSteps(props: { steps: RemoteReasoningStep[]; streaming: boolean;
  load?: () => Promise<RemoteReasoningStep[]> }): JSX.Element {
  const [expanded, setExpanded] = useState(false);
  const [loaded, setLoaded] = useState<RemoteReasoningStep[] | null>(null);
  const [loading, setLoading] = useState(false);
  const [failure, setFailure] = useState<string | null>(null);
  const [attempt, setAttempt] = useState(0);
  const shown = remote.mergedReasoning(props.steps, loaded);
  const latest = shown[shown.length - 1];
  const hasLoader = Boolean(props.load);
  const hasDetails = shown.some((step) => step.text.trim().length > 0);
  const liveStepCount = props.streaming ? props.steps.length : 0;
  const previousSteps = useRef(props.steps);
  useEffect(() => {
    const prev = previousSteps.current;
    previousSteps.current = props.steps;
    if (prev.some((step) => step.text.length > 0) && props.steps.every((step) => !step.text)) {
      setLoaded((existing) => remote.mergedReasoning(prev, existing));
    }
  }, [props.steps]);
  // Opening it (or crossing into summary mode / receiving new steps while open, or Retry) loads the text; a reply still being written refreshes without clearing loaded steps.
  useEffect(() => {
    if (!expanded || !props.load || (loaded && !props.streaming)) return;
    let current = true;
    setLoading(true);
    setFailure(null);
    props.load().then((steps) => { if (current) setLoaded(steps); })
      .catch((error: unknown) => { if (current) setFailure(`Couldn't load the reasoning. ${error instanceof Error ? error.message : ""}`.trim()); })
      .finally(() => { if (current) setLoading(false); });
    return () => { current = false; };
  }, [expanded, attempt, hasLoader, liveStepCount]);
  return (
    <div class="reasoning">
      <button type="button" class="reasoning-toggle" aria-expanded={expanded ? "true" : "false"}
        title={expanded ? "Hides the reasoning steps" : "Shows each reasoning step"} onClick={() => setExpanded(!expanded)}>
        <Icon name={expanded ? "chevron.down" : "chevron.right"} size={12} class="disclosure-chevron" />
        {props.streaming ? <Spinner size="small" /> : <Icon name="brain" size={14} class="muted" />}
        <strong>Reasoning</strong>
        <span class="grow" />
        <span class="muted">{stepLabel(shown.length)}</span>
      </button>
      {props.streaming && !expanded && latest?.title ? <div class="reasoning-now" aria-label={`Now: ${latest.title}`}><Markdown text={latest.title} /></div> : null}
      {expanded ? (
        <div class="reasoning-steps">
          {shown.map((step, index) => (
            <ReasoningStepRow key={step.number ?? index + 1} step={step} number={step.number ?? index + 1}
              current={props.streaming && index === shown.length - 1} />
          ))}
          {loading && !hasDetails ? <div class="reasoning-loading muted" role="status"><Spinner size="small" /> Loading the reasoning…</div> : null}
          {!loading && failure ? (
            <div class="reasoning-loading muted" role="alert">{failure}{" "}
              <button type="button" class="link" onClick={() => setAttempt(attempt + 1)}>Retry</button></div>
          ) : null}
        </div>
      ) : null}
    </div>
  );
}

function ReasoningStepRow(props: { step: RemoteReasoningStep; number: number; current: boolean }): JSX.Element {
  const [open, setOpen] = useState(false);
  const title = props.step.title || `Step ${props.number}`;
  const details = props.step.text.trim().length > 0;
  const body = (
    <>
      <span class={`step-number${props.current ? " current" : ""}`}>{props.number}</span>
      <span class="step-body">
        <span class="step-title"><Markdown text={title} /></span>
        {open && details ? <span class="step-text"><Markdown text={props.step.text} /></span> : null}
      </span>
      {details ? <Icon name={open ? "chevron.down" : "chevron.right"} size={12} class="muted" /> : null}
    </>
  );
  return details ? (
    <button type="button" class="reasoning-step" aria-expanded={open ? "true" : "false"} onClick={() => setOpen(!open)}
      aria-label={`Step ${props.number}, ${title}${props.current ? ", in progress" : ""}`}>{body}</button>
  ) : <div class="reasoning-step">{body}</div>;
}

/** Reply text with each finished subagent card after the block it ended on; `base` blocks came before `text`. */
function ReplyParts(props: { text: string; message: RemoteMessage; session: RemoteSessionSummary; settled: RemoteSubagent[]; base: number; streaming: boolean; checkpointsBefore?: number }): JSX.Element {
  const { message, session, text } = props;
  const images = session.isLocalPrivate ? null : inlineImages(session.id, message.images);
  let checkpoints = props.checkpointsBefore ?? 0;
  const part = (value: string, key: string) => {
    if (!value.trim()) return null;
    const checkpointsBefore = checkpoints;
    checkpoints += countCheckpoints(value);
    // Private Local renders Markdown like other tabs but never loads an image.
    return session.isLocalPrivate || message.isLocalPrivate
      ? <ReplyMarkdown key={key} text={value} remoteImages={false} streaming={props.streaming} checkpointsBefore={checkpointsBefore} />
      : <ReplyMarkdown key={key} text={value} images={images} streaming={props.streaming} checkpointsBefore={checkpointsBefore} />;
  };
  if (!props.settled.length) return <>{part(text, "t")}</>;
  const groups = new Map<number, RemoteSubagent[]>();
  for (const agent of props.settled) {
    const block = Math.max(0, (agent.textBlock ?? 0) - props.base);
    groups.set(block, [...(groups.get(block) ?? []), agent]);
  }
  const starts = replyBlockStarts(text);
  const out: ComponentChildren[] = [];
  let from = 0;
  for (const block of [...groups.keys()].sort((a, b) => a - b)) {
    const to = Math.max(from, block === 0 ? 0 : block < starts.length ? starts[block] : text.length);
    out.push(part(text.slice(from, to).replace(/\s+$/, ""), `t${block}`));
    from = to;
    out.push(<SubagentStack key={`s${block}`} sessionID={session.id} subagents={groups.get(block)!} />);
  }
  out.push(part(text.slice(from), "tail"));
  return <>{out}</>;
}

/** The newest note's text, or the name of the checkpoint it is: a row's label never quotes one. */
function latestNoteLabel(notes: string): string {
  const last = replyPieces(latestNote(notes), true, checkpointsBeforeLatestNote(notes)).at(-1);
  return last && "part" in last ? checkpointTitle(last.part) : latestNote(notes);
}

function checkpointsBeforeLatestNote(notes: string): number {
  return Math.max(0, countCheckpoints(notes) - countCheckpoints(latestNote(notes)));
}

/** The newest note while the reply runs; a checkpoint is its row. */
function LatestNote(props: { notes: string }): JSX.Element {
  const note = latestNote(props.notes);
  const checkpointsBefore = checkpointsBeforeLatestNote(props.notes);
  return countCheckpoints(note)
    ? <ReplyMarkdown text={note} streaming checkpointsBefore={checkpointsBefore} />
    : <div class="reasoning-now"><Markdown text={note} /></div>;
}

/** The folded notes above a reply's answer: Working and the latest note while it runs, "3 notes · 12 steps" when done. */
function WorkNotes(props: { fold: WorkFold; children: ComponentChildren }): JSX.Element {
  const [expanded, setExpanded] = useState(false);
  const { fold } = props;
  const latest = fold.working ? latestNoteLabel(fold.notes) : "";
  return (
    <div class="reasoning work-notes">
      <button type="button" class="reasoning-toggle" aria-expanded={expanded ? "true" : "false"}
        title={expanded ? "Hides the progress notes" : "Shows the progress notes written while working"} onClick={() => setExpanded(!expanded)}>
        <Icon name={expanded ? "chevron.down" : "chevron.right"} size={12} class="disclosure-chevron" />
        {fold.working ? <Spinner size="small" /> : <Icon name="checkmark.circle" size={14} class="muted" />}
        <strong>{fold.working ? "Working" : workSummary(fold.work)}</strong>
        <span class="grow" />
        {fold.working ? <span class="muted">{stepLabel(fold.work.steps)}</span> : null}
      </button>
      {fold.working && !expanded && latest ? <div class="reasoning-now" aria-label={`Now: ${latest}`}><Markdown text={latest} /></div> : null}
      {expanded ? <div class="work-notes-body">{props.children}</div> : null}
    </div>
  );
}

function ReplyText(props: { message: RemoteMessage; session: RemoteSessionSummary; settled: RemoteSubagent[]; streaming: boolean }): JSX.Element {
  const { message, session, settled } = props;
  const text = (message.images?.length ? message.displayText : undefined) ?? message.displayText ?? message.text ?? "";
  const fold = session.isLocalPrivate || message.isLocalPrivate ? null : workFold(text, message.work, props.streaming);
  const spaceHit = !props.streaming ? matchMentionedSpace(text, homeSpaces.value) : null;
  const spaceLaunch = spaceHit ? (
    <button type="button" class="space-launch-card" onClick={() => nav.openSpace(spaceHit.id)}>
      <span class="space-badge small" style={{ background: `${sanitizeAccentHex(spaceHit.accent)}24`, color: sanitizeAccentHex(spaceHit.accent) }}>
        <Icon name={symbolIcon(spaceHit.icon) ?? "sparkles"} size={14} />
      </span>
      <span class="space-launch-info">
        <strong>{spaceHit.name}</strong>
        {spaceHit.subtitle ? <span class="muted">{spaceHit.subtitle}</span> : null}
      </span>
      <span class="space-launch-cta">Open Space ›</span>
    </button>
  ) : null;
  if (!fold) return <><ReplyParts text={text} message={message} session={session} settled={settled} base={0} streaming={props.streaming} />{spaceLaunch}</>;
  return (
    <>
      <WorkNotes fold={fold}>
        <ReplyParts text={fold.notes} message={message} session={session} base={0} streaming={false}
          settled={settled.filter((agent) => (agent.textBlock ?? 0) <= fold.noteBlocks)} />
      </WorkNotes>
      <ReplyParts text={fold.answer} message={message} session={session} base={fold.noteBlocks} streaming={props.streaming}
        checkpointsBefore={countCheckpoints(fold.notes)}
        settled={settled.filter((agent) => (agent.textBlock ?? 0) > fold.noteBlocks)} />
      {spaceLaunch}
    </>
  );
}

// MARK: Handoffs

function trimmed(value: string | undefined): string {
  return (value ?? "").trim();
}

function handoffNeedsAnswer(handoff: RemoteDelegation): boolean {
  if (handoff.status !== "running") return false;
  const latest = trimmed(handoff.latestStatus);
  return Boolean(handoff.needsInput) || latest === "Needs your answer" || latest === "Waiting for your input";
}

function HandoffIcon(props: { state: string }): JSX.Element {
  switch (props.state) {
    case "needsInput": return <Icon name="questionmark.circle" size={18} class="tint-active" />;
    case "queued": return <Icon name="clock" size={16} class="muted" />;
    case "running":
    case "working": return <Spinner size="small" />;
    case "completed": return <StatusIcon kind="succeeded" size={16} />;
    case "failed": return <Icon name="exclamationmark.triangle" size={16} class="orange" />;
    case "cancelled": return <StatusIcon kind="cancelled" size={16} />;
    default: return <Icon name="info.circle" size={16} class="muted" />;
  }
}

function OpenTabButton(props: { tabID: string; title: string }): JSX.Element | null {
  if (!trimmed(props.tabID)) return null;
  return (
    <button type="button" class="btn plain handoff-open" aria-label={`Open ${props.title} tab`}
      onClick={() => {
        if (!remote.sessions.value.some((item) => item.id === props.tabID)) { toast("That tab is no longer open."); return; }
        nav.openTab(props.tabID);
      }}>
      <Icon name="arrow.up.forward.square" size={14} />Open tab
    </button>
  );
}

function HandoffCard(props: { handoff: RemoteDelegation }): JSX.Element {
  const { handoff } = props;
  const needs = handoffNeedsAnswer(handoff);
  const isAgent = handoff.isAgent === true;
  const statusText = needs ? "Needs Input" : (isAgent ? {
    queued: "Queued", running: "Working", completed: "Complete", failed: "Failed", cancelled: "Stopped",
  } : {
    queued: "Queued in tab", running: "Working in tab", completed: "Done in tab", failed: "Failed in tab", cancelled: "Stopped",
  } as Record<string, string>)[handoff.status] ?? "Handed off";
  const tab = trimmed(handoff.tabTitle) || (isAgent ? "Specialist Agent" : "Project tab");
  const summary = plainMentions(trimmed(handoff.summary) || trimmed(handoff.prompt));
  const active = handoff.status === "queued" || handoff.status === "running";
  const time = elapsed(handoff.startedAt, handoff.finishedAt, active ? now.value / 1000 : undefined);
  return (
    <section class="handoff-card" aria-label={`${statusText}, ${tab}: ${summary}. ${time}`}>
      <div class="handoff-head">
        <span class="handoff-icon"><HandoffIcon state={needs ? "needsInput" : handoff.status} /></span>
        <div class="handoff-main">
          <div class="handoff-status">
            <span class={needs ? "strong" : ""}>{statusText}</span>
            <span class="tab-chip"><Icon name="rectangle.stack" size={12} />{tab}</span>
            {handoff.batchTotal && handoff.batchTotal > 1 ? (
              <span class="pill accent">Step {handoff.batchIndex}/{handoff.batchTotal}</span>
            ) : null}
            {handoff.onCompleteSummary ? (
              <span class="pill neutral">{handoff.onCompleteSummary}</span>
            ) : null}
          </div>
          <div class="handoff-summary">{summary}</div>
        </div>
      </div>
      <div class="handoff-foot"><span class="caption muted">{time}</span><span class="grow" /><OpenTabButton tabID={handoff.tabID} title={tab} /></div>
    </section>
  );
}

const RESULT_TEXT: Record<string, string> = {
  working: "Working in tab", needsInput: "Needs your answer", completed: "Done in tab", failed: "Failed in tab", cancelled: "Stopped",
};

const AGENT_RESULT_TEXT: Record<string, string> = {
  working: "Working", needsInput: "Needs Input", completed: "Complete", failed: "Failed", cancelled: "Stopped",
};

/** A `tab ask` question's card (CantripHomeHandoffResult.headline on the Mac). */
const ASK_TEXT: Record<string, string> = {
  working: "Asked tab", needsInput: "Needs your answer first", completed: "Answer from tab", failed: "Couldn't answer", cancelled: "Question stopped",
};

export function handoffResultStatus(result: Pick<RemoteHandoffResult, "state" | "kind" | "isAgent">): string {
  if (result.isAgent) return AGENT_RESULT_TEXT[result.state] ?? "Updated";
  if (result.kind === "ask") return ASK_TEXT[result.state] ?? "Question update";
  return RESULT_TEXT[result.state] ?? "Handoff update";
}

/**
 * What came before a handoff's current run, e.g. "Failed 1:05 PM · resumed 1:20 PM" (the Mac's
 * `CantripHomeHandoffRunEvent.line`). The card's status is the latest run's; an event from another
 * day carries its date.
 */
export function handoffHistoryText(history: RemoteHandoffResult["history"], today = new Date()): string {
  if (!Array.isArray(history)) return "";
  const line = history.filter((event) => event && event.at && event.event).map((event) => {
    const date = new Date(event.at * 1000);
    const time = date.toDateString() === today.toDateString()
      ? clockTime(date)
      : date.toLocaleString([], { month: "short", day: "numeric", hour: "numeric", minute: "2-digit" });
    return `${event.event} ${time}`;
  }).join(" · ");
  return line ? line[0].toUpperCase() + line.slice(1) : "";
}

function AgentResultCard(props: { result: RemoteHandoffResult }): JSX.Element {
  const { result } = props;
  const statusText = handoffResultStatus(result);
  const tab = trimmed(result.tabTitle) || "Specialist Agent";
  const labelTitle = result.kind === "ask" ? `Consulted @${tab}` : tab;
  const summary = plainMentions(trimmed(result.summary));
  const markdown = trimmed(result.fullOutput ?? "") || trimmed(result.detail);
  const hasOutput = Boolean(markdown);
  const consulted = (result.consultedAgents ?? []).filter(Boolean);
  const canExpand = hasOutput || Boolean(summary) || consulted.length > 0;
  const canOpenModal = hasOutput && result.state !== "working";
  const canOpenChat = result.kind !== "ask" && Boolean(trimmed(result.tabID));
  const [expanded, setExpanded] = useState(result.state === "needsInput" && canExpand);
  useEffect(() => {
    if (result.state === "needsInput" && canExpand) setExpanded(true);
  }, [result.state, canExpand]);
  let time = "";
  if (result.state === "working" && !result.finishedAt && result.startedAt) time = elapsed(result.startedAt, undefined, now.value / 1000);
  else if (result.finishedAt) {
    const clock = clockTime(new Date(result.finishedAt * 1000));
    time = result.startedAt ? `Finished ${clock} · ${elapsed(result.startedAt, result.finishedAt)}` : `Finished ${clock}`;
  } else if (result.updatedAt) time = `Updated ${clockTime(new Date(result.updatedAt * 1000))}`;
  const openModal = () => { nav.sheet.value = { kind: "agentOutput", result }; };
  const bodyID = `agent-body-${result.delegationID}`;
  const headInner = (
    <>
      <span class="handoff-icon" aria-hidden="true"><HandoffIcon state={result.state} /></span>
      <span class="agent-result-main">
        <span class="handoff-status">
          <span class="strong agent-result-name">{labelTitle}</span>
          <span class={`agent-status-pill ${result.state}`}>{statusText}</span>
        </span>
        {!expanded && (time || summary) ? (
          <span class="caption muted agent-result-subline">
            {time ? <span class="agent-result-time">{time}</span> : null}
            {time && summary ? <span aria-hidden="true">·</span> : null}
            {summary ? <span class="agent-result-sub">{summary}</span> : null}
          </span>
        ) : null}
      </span>
      {canExpand ? <span class={`agent-chevron${expanded ? " open" : ""}`} aria-hidden="true">›</span> : null}
    </>
  );
  return (
    <section class={`handoff-card result agent-result ${result.state}`}
      aria-label={`${labelTitle}, ${statusText}${summary ? `: ${summary}` : ""}`}>
      <div class="handoff-tint" aria-hidden="true" />
      <div class="handoff-content agent-result-content">
        <div class="agent-result-row">
          {canExpand ? (
            <button type="button" class="agent-result-toggle" aria-expanded={expanded ? "true" : "false"} aria-controls={bodyID}
              onClick={() => setExpanded((value) => !value)}>
              {headInner}
            </button>
          ) : (
            <div class="agent-result-static">{headInner}</div>
          )}
          {!expanded && canOpenModal ? (
            <button type="button" class="btn-ghost agent-read-btn" aria-label={`Read full output from ${tab}`} onClick={openModal}>
              Read
            </button>
          ) : !expanded && canOpenChat ? (
            <OpenTabButton tabID={result.tabID} title={tab} />
          ) : null}
        </div>
        {expanded ? (
          <div id={bodyID} class="agent-result-body">
            {consulted.length ? <div class="caption muted">Consulted {consulted.map((name) => `@${name}`).join(", ")} (read-only)</div> : null}
            {summary ? <div class="handoff-summary">{result.kind === "ask" ? `“${summary}”` : summary}</div> : null}
            {hasOutput ? <Markdown text={markdown} remoteImages={false} /> : null}
            <div class="handoff-foot agent-result-foot">
              {time ? <span class="caption muted">{time}</span> : null}
              <span class="grow" />
              {canOpenModal ? <button type="button" class="btn-ghost handoff-open" onClick={openModal}>Open full view</button> : null}
              {canOpenChat ? <OpenTabButton tabID={result.tabID} title={tab} /> : null}
            </div>
          </div>
        ) : null}
      </div>
    </section>
  );
}

export function HandoffResultCard(props: { result: RemoteHandoffResult }): JSX.Element {
  if (props.result.isAgent) return <AgentResultCard result={props.result} />;
  const { result } = props;
  const statusText = handoffResultStatus(result);
  const tab = trimmed(result.tabTitle) || (result.isAgent ? "Specialist Agent" : "Project tab");
  const summary = plainMentions(trimmed(result.summary));
  const detail = plainMentions(trimmed(result.detail));
  const consulted = (result.consultedAgents ?? []).filter(Boolean);
  const history = handoffHistoryText(result.history);
  let time = "";
  if (result.state === "working" && !result.finishedAt && result.startedAt) time = elapsed(result.startedAt, undefined, now.value / 1000);
  else if (result.finishedAt) {
    const clock = clockTime(new Date(result.finishedAt * 1000));
    time = result.startedAt ? `Finished ${clock} · took ${elapsed(result.startedAt, result.finishedAt)}` : `Finished ${clock}`;
  } else if (result.updatedAt) time = `Updated ${clockTime(new Date(result.updatedAt * 1000))}`;
  return (
    <section class={`handoff-card result ${result.state}`} aria-label={`${result.kind === "ask" ? "Question" : "Handoff"}. ${statusText}, ${tab}${summary ? `: ${summary}` : ""}`}>
      <div class="handoff-tint" aria-hidden="true" />
      <div class="handoff-content">
        <div class="handoff-head">
          <span class="handoff-icon"><HandoffIcon state={result.state} /></span>
          <div class="handoff-main">
            <div class="handoff-status"><span class={result.state === "needsInput" ? "strong" : ""}>{statusText}</span><span class="tab-chip"><Icon name="rectangle.stack" size={12} />{tab}</span></div>
            {consulted.length ? <div class="caption muted">Consulted {consulted.map((name) => `@${name}`).join(", ")} (read-only)</div> : null}
            {summary ? <div class="handoff-summary">{summary}</div> : null}
          </div>
        </div>
        {detail ? <p class="handoff-detail selectable">{detail}</p> : null}
        {history ? <p class="handoff-history caption muted">{history}</p> : null}
        <div class="handoff-foot"><span class="caption muted">{time}</span><span class="grow" /><OpenTabButton tabID={result.tabID} title={tab} /></div>
      </div>
    </section>
  );
}

// MARK: Rows

/** Continue under a failed run's error: picks the task up from where it stopped (Cantrip Agent's error row). */
function ContinueAction(props: { session: RemoteSessionSummary; messageID: string }): JSX.Element {
  const { session, messageID } = props;
  return (
    <div class="row error-actions">
      <button type="button" class="btn primary" disabled={remote.isMutating.value || isBusy(session)}
        title="Pick this task up from where it stopped"
        onClick={() => void remote.continueFromMessage(session.id, messageID).catch((error) => toast(`Continue failed: ${error.message}`))}>
        <Icon name="play" size={14} />Continue
      </button>
    </div>
  );
}

function RepeatedErrorActions(props: { session: RemoteSessionSummary }): JSX.Element | null {
  const { session } = props;
  const fresh = session.supportsStartFresh === true;
  const settings = session.supportsModelSettings === true || session.isLocalPrivate;
  if (!fresh && !settings) return null;
  return (
    <div class="row error-actions">
      {fresh ? (
        <button type="button" class="btn primary" disabled={remote.isMutating.value || isBusy(session)}
          title="Keeps this tab's messages, but the next prompt won't send them to the model."
          onClick={() => void remote.startFresh(session.id).catch((error) => toast(`Start Fresh failed: ${error.message}`))}>
          <Icon name="arrow.uturn.backward" size={14} />Start Fresh
        </button>
      ) : null}
      {settings ? (
        <button type="button" class="btn" disabled={remote.isMutating.value} onClick={() => nav.openModelSettings(session)}>
          <Icon name="slider.horizontal.3" size={14} />{session.isLocalPrivate ? "Private Local Settings" : "Change Model"}
        </button>
      ) : null}
    </div>
  );
}

/** Asks first, then deletes the message and the rest of its exchange on the Mac; the returned session drops them. */
export async function confirmDeleteMessage(sessionID: string, messageID: string): Promise<boolean> {
  if (!(await confirmDialog(DELETE_MESSAGE_CONFIRMATION))) return false;
  try {
    await remote.deleteMessage(sessionID, messageID);
    return true;
  } catch (error) {
    toast(`Delete Message failed: ${(error as Error).message}`);
    return false;
  }
}

/** A prompt's, reply's or error's actions (its "⋯" button and right-click menu). */
export function messageMenu(session: RemoteSessionSummary, messageID: string, onReply?: () => void, canDelete = true): MenuEntry[] {
  const entries: MenuEntry[] = [];
  if (onReply) {
    entries.push({ label: "Reply", icon: "arrow.uturn.backward", onSelect: onReply });
  }
  if (canDelete) {
    entries.push({
      label: DELETE_MESSAGE_LABEL, icon: "trash", destructive: true, disabled: remote.isMutating.value,
      onSelect: () => void confirmDeleteMessage(session.id, messageID),
    });
  }
  return entries;
}

const MESSAGE_MENU_LABEL = "Message actions";

function MessageMenuButton(props: { session: RemoteSessionSummary; messageID: string; align: "start" | "end"; onReply?: () => void; canDelete?: boolean }): JSX.Element {
  return (
    <MenuButton class="icon-btn message-menu" label={MESSAGE_MENU_LABEL} align={props.align}
      entries={() => messageMenu(props.session, props.messageID, props.onReply, props.canDelete !== false)}>
      <Icon name="ellipsis" size={16} />
    </MenuButton>
  );
}

/** Right-click (or the context-menu key) on a row with actions; from the keyboard it opens at the row. */
function openMessageMenu(event: MouseEvent, session: RemoteSessionSummary, messageID: string, onReply?: () => void, canDelete = true): void {
  event.preventDefault();
  let point = { x: event.clientX, y: event.clientY };
  if (!point.x && !point.y) {
    const box = (event.currentTarget as HTMLElement).getBoundingClientRect();
    point = { x: box.left + 24, y: box.top + 24 };
  }
  openMenu(point, messageMenu(session, messageID, onReply, canDelete), { label: MESSAGE_MENU_LABEL });
}

export function ThinkingIndicator(props: { size?: number; class?: string; isLocalPrivate?: boolean }): JSX.Element {
  return (
    <span class={`thinking${props.class ? ` ${props.class}` : ""}`} aria-hidden="true">
      <Pip
        mood="thinking"
        outfit={mascotOutfit.value}
        size={props.size ?? 22}
        background={false}
        isLocalPrivate={props.isLocalPrivate}
      />
    </span>
  );
}

/** A child card's request and replies keep their mentions (drawn as such); its titles and status read as "@Label". */
const CHILD_CONTENT = new Set(["prompt", "replies"]);

export function MessageRow(props: {
  message: RemoteMessage;
  session: RemoteSessionSummary;
  lane: Lane;
  streaming: boolean;
  reported: Set<string>;
  /** Home: this row's place on a quoted reply's thread line (`threadLines`). */
  threadLine?: ThreadLine;
  foldedConsultations?: RemoteHandoffResult[];
  onReply?: (draft: ReplyDraft) => void;
  onJumpToMessage?: (messageID: string) => void;
}): JSX.Element | null {
  const { message, session, threadLine, onReply, onJumpToMessage } = props;
  const tag = threadTag(message);
  const line = threadLine ? ` thread-${threadLine}` : "";
  // A reply from another thread quotes its prompt above the lane badge (cards: above the card); the last row of a
  // run the line turns into the same way.
  const head = (lane?: JSX.Element) => tag
    ? <ThreadQuote sessionID={session.id} messageID={message.id} tag={tag} continues={threadLine === "start"}>{lane}</ThreadQuote>
    : threadLine === "end" ? <ThreadLaneRow>{lane}</ThreadLaneRow> : lane ?? null;
  // The run's first row: the line carries on beside the rest of the reply.
  const rest = (children: ComponentChildren) => tag && threadLine === "start" ? <div class="thread-rest">{children}</div> : children;
  if (message.childResult) {
    return (
      <div class={`turn${line}`} data-message-id={message.id}>
        {head()}
        {rest(
          <ChildResultCard
            parentID={session.id}
            child={plainMentionsDeep(message.childResult, CHILD_CONTENT)}
            supportsConversation={session.supportsChildConversation}
            onReply={onReply}
          />,
        )}
      </div>
    );
  }
  if (message.role === "handoff" && message.actionCard) {
    return <div class={`turn${line}`} data-message-id={message.id}>{head()}{rest(<ActionBrokerCard card={message.actionCard} />)}</div>;
  }
  if (message.role === "handoff" && message.museRequest) {
    return <div class={`turn${line}`} data-message-id={message.id}>{head()}{rest(<MuseRequestCard card={message.museRequest} />)}</div>;
  }
  if (message.role === "handoff" && message.handoffResult) {
    if (message.handoffResult.kind === "ask") {
      const standalone = standaloneConsultationModel(message, plainMentionsDeep(message.handoffResult), session.id);
      const selected = nav.inspectorOpen.value && nav.inspectedActivityMessageID.value === message.id
        && (nav.openAgentID.value ? nav.agentInspectorSegment.value === "activity" : nav.inspectorSegment.value === "activity");
      return (
        <div class={`turn${line}`} data-message-id={message.id}>
          {head()}
          {rest(<TurnActivityStrip model={standalone} selected={selected} onOpen={() => nav.openActivityInspector(message.id)} />)}
        </div>
      );
    }
    return <div class={`turn${line}`} data-message-id={message.id}>{head()}{rest(<HandoffResultCard result={plainMentionsDeep(message.handoffResult)} />)}</div>;
  }
  if (message.role === "freshStart") {
    const caption = message.text?.trim() || "Started fresh — earlier messages aren't sent to the model";
    return <div class="fresh-start" data-message-id={message.id} role="separator" aria-label={caption}><span />{caption}<span /></div>;
  }
  const deletable = canDeleteMessage(session, message);
  if (message.role === "user") {
    const onContextMenu = deletable ? (event: MouseEvent) => openMessageMenu(event, session, message.id) : undefined;
    const text = message.displayText ?? message.text;
    const replies = threadReplies(session, message.id);
    const autoNotice = text ? parseAutomatedNotice(text, message.automatedNotice) : null;
    if (autoNotice) {
      return (
        <div class={`turn user automated-turn${line}`} data-message-id={message.id} onContextMenu={onContextMenu}>
          {message.replyTo ? (
            <button type="button" class="quoted-reply" disabled={Boolean(message.replyTo.sourceSessionID) || !onJumpToMessage}
              onClick={() => { if (!message.replyTo?.sourceSessionID && onJumpToMessage) onJumpToMessage(message.replyTo!.messageID); }}
              aria-label={`Replying to ${message.replyTo.author || "Cantrip"}: ${message.replyTo.excerpt}`}>
              <span class="quoted-reply-head"><Icon name="arrow.uturn.backward" size={12} />Replying to {message.replyTo.author || "Cantrip"}</span>
              <span class="quoted-reply-excerpt">{message.replyTo.excerpt}</span>
            </button>
          ) : null}
          <AutomatedNoticeRow
            notice={autoNotice}
            clock={message.createdAt ? formatActivityClock(message.createdAt) : undefined}
            trailingAction={deletable ? <MessageMenuButton session={session} messageID={message.id} align="end" /> : null}
          >
            <ImageGallery sessionID={session.id} images={message.images ?? []} />
          </AutomatedNoticeRow>
          {replies ? <ThreadRepliesButton sessionID={session.id} promptID={message.id} prompt={autoNotice.compactPreview} count={replies} /> : null}
          {message.privacy ? <PrivacyBadgeLine privacy={message.privacy} /> : null}
          {message.promptUsage ? <PromptUsageLine usage={message.promptUsage} /> : null}
        </div>
      );
    }
    const bubble = (
      <div class="bubble">
        {text ? <PromptText text={text} /> : null}
        <ImageGallery sessionID={session.id} images={message.images ?? []} />
      </div>
    );
    return (
      <div class={`turn user${line}`} data-message-id={message.id} onContextMenu={onContextMenu}>
        {message.replyTo ? (
          <button type="button" class="quoted-reply" disabled={Boolean(message.replyTo.sourceSessionID) || !onJumpToMessage}
            onClick={() => { if (!message.replyTo?.sourceSessionID && onJumpToMessage) onJumpToMessage(message.replyTo!.messageID); }}
            aria-label={`Replying to ${message.replyTo.author || "Cantrip"}: ${message.replyTo.excerpt}`}>
            <span class="quoted-reply-head"><Icon name="arrow.uturn.backward" size={12} />Replying to {message.replyTo.author || "Cantrip"}</span>
            <span class="quoted-reply-excerpt">{message.replyTo.excerpt}</span>
          </button>
        ) : null}
        {deletable ? <div class="bubble-line"><MessageMenuButton session={session} messageID={message.id} align="end" />{bubble}</div> : bubble}
        {message.createdAt ? <div class="msg-clock user-clock mono-digits">{formatActivityClock(message.createdAt)}</div> : null}
        {replies ? <ThreadRepliesButton sessionID={session.id} promptID={message.id} prompt={text ?? ""} count={replies} /> : null}
        {message.privacy ? <PrivacyBadgeLine privacy={message.privacy} /> : null}
        {message.promptUsage ? <PromptUsageLine usage={message.promptUsage} /> : null}
      </div>
    );
  }
  const isError = message.role === "error";
  const subagents = message.subagents ?? [];
  const settled = subagents.filter((agent) => !subagentLive(agent));
  const steps = isError ? [] : reasoningSteps(message);
  const apps = message.apps ?? [];
  const handoffs = (message.delegations ?? []).filter((handoff) => !props.reported.has(handoff.id));
  const text = isError ? "" : (message.displayText ?? message.text ?? "");
  const activityModel = isError ? null : buildTurnActivityModel(message, props.foldedConsultations ?? [], session, props.streaming);
  const hasActivityStrip = Boolean(activityModel?.hasActivity);
  const hasReasoning = !isError && hasTurnReasoning(message);
  const reasoningSelected = Boolean(
    hasReasoning && nav.inspectorOpen.value && nav.inspectedActivityMessageID.value === message.id
      && (nav.openAgentID.value ? nav.agentInspectorSegment.value === "activity" : nav.inspectorSegment.value === "activity"),
  );
  const activitySelected = Boolean(
    hasActivityStrip && nav.inspectorOpen.value && nav.inspectedActivityMessageID.value === message.id
      && (nav.openAgentID.value ? nav.agentInspectorSegment.value === "activity" : nav.inspectorSegment.value === "activity"),
  );
  const nonBuildCards = Array.isArray(message.cards)
    ? message.cards.filter((c) => c.type !== "build" && c.type !== "transfer")
    : [];
  const canReply = Boolean(onReply && !isError && !props.streaming && text.trim());
  const triggerReply = canReply ? () => {
    const rowNode = typeof document !== "undefined"
      ? document.querySelector<HTMLElement>(`[data-message-id="${CSS.escape(message.id)}"]`)
      : null;
    onReply!(makeReplyDraft(message, {
      defaultAuthor: props.lane === "home" ? "Cantrip Home" : undefined,
      quote: selectedQuoteInElement(rowNode),
    }));
  } : undefined;
  const onContextMenu = (deletable || triggerReply)
    ? (event: MouseEvent) => openMessageMenu(event, session, message.id, triggerReply, deletable)
    : undefined;
  const clockLabel = [formatActivityClock(message.createdAt), props.streaming ? "Working" : ""].filter(Boolean).join(" · ");
  const lane = <LaneBadge lane={props.lane} clock={clockLabel || undefined} />;
  const foldForCleanAnswer = (!isError && hasActivityStrip && !(session.isLocalPrivate || message.isLocalPrivate))
    ? workFold(text, message.work, props.streaming)
    : null;
  return (
    <div class={`turn assistant${line}`} data-message-id={message.id} onContextMenu={onContextMenu}>
      {head(deletable || triggerReply ? <span class="lane-line">{lane}<MessageMenuButton session={session} messageID={message.id} align="start" onReply={triggerReply} canDelete={deletable} /></span> : lane)}
      {rest(
        <>
          {message.author ? (
            <div class={`author${message.author.startsWith("Consolidated") || message.author.startsWith("Summary · ") ? " consolidated" : ""}`}>
              {message.author}
            </div>
          ) : null}
          {!hasReasoning && !hasActivityStrip && steps.length ? <ReasoningSteps steps={steps} streaming={props.streaming}
            load={message.reasoningBytes ? () => remote.reasoningSteps(session.id, message.id, props.streaming) : undefined} /> : null}
          {apps.length ? <MCPAppStack sessionID={session.id} apps={apps} /> : null}
          {showsBrowserPreview(message.activities, props.streaming) ? (
            <BrowserCard live={props.streaming} activityKey={latestBrowserActivityKey(message.activities)} />
          ) : null}
          {!isError ? (
            foldForCleanAnswer ? (
              foldForCleanAnswer.answer.trim() ? (
                <ReplyParts text={foldForCleanAnswer.answer} message={message} session={session} settled={[]} base={foldForCleanAnswer.noteBlocks}
                  streaming={props.streaming} checkpointsBefore={countCheckpoints(foldForCleanAnswer.notes)} />
              ) : props.streaming && latestNote(foldForCleanAnswer.notes) ? (
                <LatestNote notes={foldForCleanAnswer.notes} />
              ) : null
            ) : (
              <ReplyText message={message} session={session} settled={hasActivityStrip ? [] : settled} streaming={props.streaming} />
            )
          ) : null}
          {!isError && !props.streaming ? <TurnEndLine end={message.turnEnd} /> : null}
          {hasReasoning ? (
            <TurnReasoningChip
              message={message}
              streaming={props.streaming}
              selected={reasoningSelected}
              onOpen={() => nav.openReasoningInspector(message.id)}
            />
          ) : null}
          {hasActivityStrip && activityModel ? (
            <TurnActivityStrip
              model={activityModel}
              selected={activitySelected}
              onOpen={() => nav.openActivityInspector(message.id)}
            />
          ) : null}
          {isError ? null : nonBuildCards.length ? (
            <CardStack cards={nonBuildCards} />
          ) : (
            <>
              {message.weatherCard ? <WeatherCardView card={message.weatherCard} /> : null}
              {message.placeCard ? <PlaceCardView card={message.placeCard} /> : null}
              {message.linkPreviews?.length ? <LinkPreviewStack cards={message.linkPreviews} /> : null}
            </>
          )}
          {handoffs.length ? <div class="handoff-stack">{handoffs.map((handoff) => <HandoffCard key={handoff.id} handoff={plainMentionsDeep(handoff)} />)}</div> : null}
          {triggerReply ? (
            <button type="button" class="btn plain reply-action" title="Reply to this response (select text first to quote a specific part)" onClick={triggerReply}>
              <Icon name="arrow.uturn.backward" size={12} />Reply
            </button>
          ) : null}
          {isError ? (
            <>
              <TurnEndLine end={message.turnEnd} />
              <div class="error-line selectable" role="alert"><Icon name="exclamationmark.triangle" size={14} />{message.text}</div>
              {session.continuableMessageIDs?.includes(message.id) ? <ContinueAction session={session} messageID={message.id} /> : null}
              {message.id === session.repeatedErrorMessageID ? <RepeatedErrorActions session={session} /> : null}
            </>
          ) : null}
        </>,
      )}
    </div>
  );
}
