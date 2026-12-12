import type { ComponentChildren, JSX } from "preact";
import { useState } from "preact/hooks";
import { plainMentions } from "../../state/tabMentions";
import { Icon, type IconName } from "../icons";
import type { AutomatedNotice } from "./automatedNoticeLogic";

function noticeIcon(notice: AutomatedNotice): IconName {
  if (notice.tone === "warning") return "exclamationmark.triangle";
  if (notice.tone === "success") return "checkmark.circle";
  if (notice.kind === "scheduledStep") return "calendar";
  if (notice.kind === "automated") return "bolt";
  return "clock.arrow.circlepath";
}

export function AutomatedNoticeRow(props: {
  notice: AutomatedNotice;
  clock?: string;
  trailingAction?: ComponentChildren;
  children?: ComponentChildren;
}): JSX.Element {
  const { notice, clock, trailingAction, children } = props;
  const [expanded, setExpanded] = useState(false);
  const [copied, setCopied] = useState(false);

  const plainRaw = plainMentions(notice.rawText);
  const logBase = notice.logPath ? (notice.logPath.split(/[\\/]/).pop() || notice.logPath) : null;
  const ariaLabel = [notice.summary, notice.statusChip, notice.durationChip, notice.earlierChip, clock]
    .filter(Boolean)
    .join(", ");

  const copyRaw = () => {
    if (typeof navigator !== "undefined" && navigator.clipboard?.writeText) {
      void navigator.clipboard.writeText(plainRaw).then(() => {
        setCopied(true);
      }).catch(() => {});
    }
  };

  return (
    <div class={`automated-notice ${notice.tone}${expanded ? " open" : ""}`}>
      <div class="automated-notice-bar">
        <button
          type="button"
          class="automated-notice-toggle"
          aria-expanded={expanded ? "true" : "false"}
          aria-label={ariaLabel}
          title={expanded ? "Hide full automated prompt and log output" : "Inspect full automated prompt and log output"}
          onClick={() => {
            setExpanded((prev) => {
              if (prev) setCopied(false);
              return !prev;
            });
          }}
        >
          <span class="automated-notice-icon" aria-hidden="true">
            <Icon name={noticeIcon(notice)} size={14} />
          </span>
          <span class="automated-notice-title">{notice.summary}</span>
          <span class="automated-notice-meta mono-digits">
            {notice.statusChip ? (
              <span class={`automated-notice-chip${notice.tone !== "neutral" ? ` ${notice.tone}` : ""}`}>
                {notice.statusChip}
              </span>
            ) : null}
            {notice.durationChip ? <span class="automated-notice-chip">{notice.durationChip}</span> : null}
            {notice.earlierChip ? <span class="automated-notice-chip">{notice.earlierChip}</span> : null}
            {clock ? <span class="automated-notice-clock">{clock}</span> : null}
            <Icon name={expanded ? "chevron.down" : "chevron.right"} size={12} class="automated-notice-chev" />
          </span>
        </button>
        {trailingAction}
      </div>

      {expanded ? (
        <div class="automated-notice-body">
          <div class="automated-notice-head">
            <div class="automated-notice-detail">
              {notice.detail ? <span>{notice.detail}</span> : null}
              {logBase ? (
                <span class="automated-notice-log" title={notice.logPath ?? undefined}>
                  <Icon name="doc.text" size={12} /> {logBase}
                </span>
              ) : null}
            </div>
            <button type="button" class="btn-ghost automated-notice-copy" onClick={copyRaw}>
              <Icon name={copied ? "checkmark" : "doc.on.doc"} size={12} />
              {copied ? "Copied" : "Copy"}
            </button>
          </div>
          <pre class="automated-notice-raw selectable">{plainRaw}</pre>
          {children}
        </div>
      ) : null}
    </div>
  );
}
