// Child tabs (CantripChildTabs.swift): the card a parent shows for each child tab, the banner atop a
// child's conversation, and a queued message's suggested plan.
import type { JSX } from "preact";
import { useEffect, useRef, useState } from "preact/hooks";
import type {
  ChildTabAction, QueuePlan, RemoteChildConversation, RemoteChildResult, RemoteChildTab, RemoteMessage,
} from "../../api/types";
import {
  bannerText, chipGlyph, chipTone, conflictLead, conflictOptions, excerptLineKind, extraActions, firstLine, stackedLabel, summaryText,
} from "../../state/childTabs";
import { approvalForRepository } from "../../state/approvals";
import { makeReplyDraft, selectedQuoteInElement, type ReplyDraft } from "../../state/messageReply";
import * as nav from "../../state/nav";
import * as remote from "../../state/remote";
import { plainMentions } from "../../state/tabMentions";
import { Icon } from "../icons";
import { confirmDialog, Spinner, toast } from "../kit";
import { CardStack } from "./Cards";
import { inline, Markdown } from "./Markdown";
import { ReplyMarkdown } from "./ReplyMarkdown";
import { countCheckpoints } from "./replyCheckpoints";
import { inlineImages, MacImage } from "./Message";
import { AutomatedNoticeRow } from "./AutomatedNotice";
import { parseAutomatedNotice } from "./automatedNoticeLogic";
import { TurnEndLine } from "./TurnEndLine";
import { LinkPreviewStack, PlaceCardView, WeatherCardView } from "./RichCards";
import { MentionText } from "./TabMentions";
import { workFold, workSummary } from "./workNotes";

const VERBS: Record<ChildTabAction, string> = {
  open: "open it", requeue: "move it back to this tab", discard: "discard it", resolve: "start the merge", keepParent: "keep that version",
  keepChild: "keep that version", leave: "leave it unmerged", retry: "try the merge again", merge: "merge it", moveToBase: "move it onto the base branch",
};

async function runAction(parentID: string, child: RemoteChildResult, action: ChildTabAction): Promise<void> {
  const listed = remote.sessions.peek().some((session) => session.id === child.id);
  if (action === "open" && listed) {
    nav.openTab(child.id);
    return;
  }
  if (action === "discard") {
    const ok = await confirmDialog({
      title: `Discard “${child.title}”?`,
      message: child.branch ? `Its work on ${child.branch} is deleted. The conversation stays in history.` : "The conversation stays in history.",
      confirm: "Discard", destructive: true,
    });
    if (!ok) return;
  }
  if (action === "requeue") {
    const ok = await confirmDialog({
      title: `Run “${child.title}” in this tab instead?`,
      message: `The child tab stops${child.branch ? ` and its work on ${child.branch} is deleted` : ""}. The request goes back to the front of this tab's queue.`,
      confirm: "Run Here Instead",
    });
    if (!ok) return;
  }
  try {
    await remote.childAction(parentID, child.id, action);
    if (action === "open") nav.openTab(child.id);
  } catch (error) {
    toast(`Couldn't ${VERBS[action]}: ${(error as Error).message}`, 5000);
  }
}

/** Opens the merge-check card a child waits for, in the Inspector's Live pane. */
function reviewApproval(child: { repoName?: string }): void {
  nav.openApproval(approvalForRepository(child.repoName));
}

export function ChildChip(props: { child: RemoteChildResult }): JSX.Element {
  const { child } = props;
  if (child.waitsForApproval) {
    return (
      <button type="button" class={`child-chip approval ${chipTone(child.state)}`} title="Show the approval in the Inspector"
        onClick={() => reviewApproval(child)}>
        <span aria-hidden="true">{chipGlyph(child.state)}</span>
        {child.statusLine}
        <Icon name="chevron.right" size={12} />
      </button>
    );
  }
  const working = child.state === "working" || child.state === "merging";
  return (
    <span class={`child-chip ${chipTone(child.state)}`}>
      <span class={working ? "child-pulse" : undefined} aria-hidden="true">{chipGlyph(child.state)}</span>
      {child.statusLine}
    </span>
  );
}

function ConflictExcerpt(props: { text: string }): JSX.Element {
  return (
    <pre class="child-excerpt selectable" tabIndex={0} aria-label="Conflicting lines">
      {props.text.split("\n").map((line, index) => (
        <span key={index} class={excerptLineKind(line)}>{index ? "\n" : ""}{line}</span>
      ))}
    </pre>
  );
}

function ChildQuestion(props: { parentID: string; child: RemoteChildResult; busy: boolean }): JSX.Element {
  const { child } = props;
  const titleID = `child-question-${child.id}`;
  return (
    <div class="child-question" role="group" aria-labelledby={titleID}>
      <h4 id={titleID}>Merge needs your answer</h4>
      <p>Merging <strong>{child.title}</strong> into <code>{child.baseBranch || "the parent's branch"}</code>. {conflictLead(child)}</p>
      {child.conflictExcerpt ? <ConflictExcerpt text={child.conflictExcerpt} /> : null}
      {child.note ? <p class="child-note">{child.note}</p> : null}
      <div class="child-options">
        {conflictOptions(child).map((option) => (
          <button key={option.action} type="button" class={`btn${option.primary ? " primary" : ""}`} disabled={props.busy}
            onClick={() => void runAction(props.parentID, child, option.action)}>
            {option.label}
          </button>
        ))}
      </div>
    </div>
  );
}

function ChildConversationMessage(props: {
  child: RemoteChildResult;
  message: RemoteMessage;
  onReply?: (draft: ReplyDraft) => void;
}): JSX.Element | null {
  const { child, message, onReply } = props;
  const rowRef = useRef<HTMLDivElement>(null);
  const [notesOpen, setNotesOpen] = useState(false);

  if (message.role === "freshStart") {
    const caption = message.text?.trim() || "Started fresh — earlier messages aren't sent to the model";
    return <div class="fresh-start" role="separator" aria-label={caption}><span />{caption}<span /></div>;
  }
  if (message.role === "user") {
    const text = message.displayText ?? message.text ?? "";
    const images = message.images ?? [];
    const autoNotice = text ? parseAutomatedNotice(text, message.automatedNotice) : null;
    if (autoNotice) {
      return (
        <div class="child-user-turn">
          <AutomatedNoticeRow notice={autoNotice}>
            {images.length > 0 ? (
              <div class="image-gallery">
                {images.map((image, idx) => (
                  <MacImage key={image.id} sessionID={child.id} image={image} kind="attachment" label={`Attached image ${idx + 1}`} index={idx} />
                ))}
              </div>
            ) : null}
          </AutomatedNoticeRow>
        </div>
      );
    }
    return (
      <div class="child-user-turn">
        <div class="child-prompt selectable">
          {text ? <MentionText text={text} /> : null}
          {images.length ? (
            <div class="image-gallery">
              {images.map((image, index) => (
                <MacImage key={image.id} sessionID={child.id} image={image} kind="attachment" label={`Attached image ${index + 1}`} index={index} />
              ))}
            </div>
          ) : null}
        </div>
      </div>
    );
  }
  if (message.role === "error") {
    return (
      <>
        <TurnEndLine end={message.turnEnd} />
        <div class="error-line selectable" role="alert"><Icon name="exclamationmark.triangle" size={14} />{message.text}</div>
      </>
    );
  }
  const text = (message.images?.length ? message.displayText : undefined) ?? message.displayText ?? message.text ?? "";
  const local = message.isLocalPrivate === true;
  const images = local ? null : inlineImages(child.id, message.images);
  const fold = local ? null : workFold(text, message.work, false);
  const replyButton = onReply && text.trim() ? (
    <button type="button" class="btn plain reply-action"
      onClick={() => onReply(makeReplyDraft(message, {
        defaultAuthor: `Child tab · ${child.title}`,
        sourceSessionID: child.id,
        quote: selectedQuoteInElement(rowRef.current),
      }))}>
      <Icon name="arrow.uturn.backward" size={12} />Reply
    </button>
  ) : null;
  return (
    <div ref={rowRef} class="child-reply-full">
      <span class="child-who">{message.author || child.title}</span>
      {fold ? (
        <>
          <div class="reasoning work-notes">
            <button type="button" class="reasoning-toggle" aria-expanded={notesOpen ? "true" : "false"}
              onClick={() => setNotesOpen(!notesOpen)}>
              <Icon name={notesOpen ? "chevron.down" : "chevron.right"} size={12} class="disclosure-chevron" />
              <Icon name="checkmark.circle" size={14} class="muted" />
              <strong>{workSummary(fold.work)}</strong>
            </button>
            {notesOpen ? <div class="work-notes-body"><ReplyMarkdown text={fold.notes} images={images} remoteImages={!local} /></div> : null}
          </div>
          {fold.answer.trim() ? <ReplyMarkdown text={fold.answer} images={images} remoteImages={!local} checkpointsBefore={countCheckpoints(fold.notes)} /> : null}
        </>
      ) : text.trim() ? (
        <ReplyMarkdown text={text} images={images} remoteImages={!local} />
      ) : null}
      {!local ? (
        Array.isArray(message.cards) && message.cards.length ? <CardStack cards={message.cards} /> : (
          <>
            {message.weatherCard ? <WeatherCardView card={message.weatherCard} /> : null}
            {message.placeCard ? <PlaceCardView card={message.placeCard} /> : null}
            {message.linkPreviews?.length ? <LinkPreviewStack cards={message.linkPreviews} /> : null}
          </>
        )
      ) : null}
      <TurnEndLine end={message.turnEnd} />
      {replyButton}
    </div>
  );
}

/** One card per child in its parent, updated in place from start to merge. */
export function ChildResultCard(props: {
  parentID: string;
  child: RemoteChildResult;
  supportsConversation?: boolean;
  onReply?: (draft: ReplyDraft) => void;
}): JSX.Element {
  const { child, parentID, onReply } = props;
  const [open, setOpen] = useState(false);
  const [conversation, setConversation] = useState<RemoteChildConversation | null>(null);
  const [loading, setLoading] = useState(false);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [attempt, setAttempt] = useState(0);
  const listed = remote.sessions.value.some((session) => session.id === child.id);
  const busy = remote.isMutating.value || !remote.isConnected.value;
  const summary = summaryText(child);
  const tag = firstLine(plainMentions(child.prompt));
  const running = child.state === "working" || child.state === "needsInput";
  const canLoadConversation = props.supportsConversation !== false;

  useEffect(() => {
    if (!open || !canLoadConversation) return;
    if (conversation && !running && attempt === 0) return;
    let active = true;
    setLoading(true);
    setLoadError(null);
    remote.childConversation(parentID, child.id)
      .then((loaded) => { if (active) setConversation(loaded); })
      .catch((error: unknown) => {
        if (active && !conversation) setLoadError(error instanceof Error ? error.message : String(error));
      })
      .finally(() => { if (active) setLoading(false); });
    return () => { active = false; };
  }, [open, parentID, child.id, child.state, child.replies?.length, attempt, canLoadConversation]);

  return (
    <section class={`child-card ${child.state}`} role="group" aria-label={`Child tab ${child.title}`}>
      <button type="button" class="child-thread-toggle" aria-expanded={open ? "true" : "false"}
        title="Show the full conversation and generated images" onClick={() => setOpen(!open)}>
        <span class="child-lane"><Icon name="arrow.triangle.branch" size={12} />Child tab · {child.title}</span>
        {stackedLabel(child.stackedOnTitle) ? <span class="child-stacked">{stackedLabel(child.stackedOnTitle)}</span> : null}
        <span class="child-tag"><Icon name="arrow.uturn.backward" size={12} /><span class="truncate">{tag}</span>
          <Icon name="chevron.down" size={12} class={open ? "flipped" : undefined} /></span>
      </button>
      {open ? (
        <div class="child-thread">
          {conversation && conversation.messages.length ? (
            conversation.messages.map((message) => (
              <ChildConversationMessage key={message.id} child={child} message={message} onReply={onReply} />
            ))
          ) : (
            <>
              {loading ? <div class="row caption muted"><Spinner size="small" />Loading full conversation…</div> : null}
              {!loading && loadError ? (
                <div class="row caption orange" role="alert">
                  Couldn't load the full conversation: {loadError}{" "}
                  <button type="button" class="btn link caption" onClick={() => setAttempt((value) => value + 1)}>Retry</button>
                </div>
              ) : null}
              <p class="child-prompt selectable"><MentionText text={child.prompt} /></p>
              {(child.replies ?? []).map((reply, index) => (
                <div key={index} class="child-reply">
                  <span class="child-who">{child.title}</span>
                  {countCheckpoints(reply)
                    ? <ReplyMarkdown text={reply} remoteImages={false} />
                    : <p class="selectable">{inline(reply, null, `r${index}`)}</p>}
                </div>
              ))}
            </>
          )}
          {child.files?.length ? (
            <p class="child-files selectable">
              {child.files.slice(0, 8).map((file, index) => (
                <span key={file.path}>{index ? " · " : ""}<code>{file.path}</code> +{file.added} −{file.removed}</span>
              ))}
              {child.files.length > 8 ? ` · ${child.files.length - 8} more` : ""}
            </p>
          ) : null}
          {listed ? (
            <button type="button" class="btn link child-link"
              aria-label={`Open tab: ${child.title}`} onClick={() => nav.openTab(child.id)}>
              Open tab ↗
            </button>
          ) : null}
        </div>
      ) : null}
      {summary ? <p class="child-summary selectable">{inline(summary, null, "s")}</p> : null}
      {child.lastGateLabel || child.lastGateDiagnostic ? (
        <div class="child-gate-banner" role="note">
          <Icon name="lock.shield.fill" size={12} class="orange child-gate-icon" />
          <span class="selectable child-gate-text">
            <strong>Pre-merge gate{child.lastGateLabel ? ` (${child.lastGateLabel})` : ""}:</strong>{" "}
            {child.lastGateDiagnostic || "Verification held merge."}
            {child.autoFixTurnsUsed ? ` · ${child.autoFixTurnsUsed} auto-fix turn${child.autoFixTurnsUsed === 1 ? "" : "s"}` : ""}
          </span>
        </div>
      ) : null}
      {child.state === "conflict" ? <ChildQuestion parentID={parentID} child={child} busy={busy} /> : null}
      <div class="child-meta">
        <ChildChip child={child} />
        {listed ? (
          <button type="button" class="btn link child-link"
            aria-label={`Open tab: ${child.title}`} onClick={() => nav.openTab(child.id)}>
            Open tab ↗
          </button>
        ) : (
          <button type="button" class="btn link child-link"
            aria-label={`${open ? "Hide conversation" : "Open conversation"}: ${child.title}`} onClick={() => setOpen(!open)}>
            {open ? "Hide conversation" : "Open conversation"}
          </button>
        )}
        {extraActions(child).map((extra) => (
          <button key={extra.action} type="button" class={`btn small${extra.action === "discard" ? " destructive" : ""}`} disabled={busy}
            onClick={() => void runAction(parentID, child, extra.action)}>
            {extra.label}
          </button>
        ))}
      </div>
    </section>
  );
}

/** Whose child this tab is, its branch and its state, atop its conversation. */
export function ChildBanner(props: { parentID: string; child: RemoteChildTab }): JSX.Element {
  return (
    <div class="child-banner" role="note">
      <Icon name="arrow.triangle.branch" size={14} class="child-glyph" />
      <span class="grow">{bannerText(props.child)}</span>
      {props.child.waitsForApproval ? (
        <button type="button" class="btn link child-link" onClick={() => reviewApproval(props.child)}>Review Approval</button>
      ) : null}
      <button type="button" class="btn link child-link" aria-label={`Open the parent tab, ${props.child.parentTitle}`}
        onClick={() => nav.openTab(props.parentID)}>
        Open parent
      </button>
    </div>
  );
}

/** A queued message's suggested plan ("Independent: can run in a child tab"). */
export function PlanChip(props: { plan: QueuePlan }): JSX.Element {
  return <span class={`plan-chip ${props.plan.kind}`} title={props.plan.reason}>{props.plan.reason}</span>;
}
