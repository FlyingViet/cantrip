// Reply text with each context checkpoint as a collapsed row, like the Reasoning row, where it was written.
import type { JSX } from "preact";
import { useState } from "preact/hooks";
import { Icon } from "../icons";
import { Spinner } from "../kit";
import { Markdown, type InlineImages } from "./Markdown";
import { checkpointTitle, replyPieces, type ReplyCheckpoint } from "./replyCheckpoints";

export interface CheckpointRowViewProps {
  piece: ReplyCheckpoint;
  /** The agent is still writing it. */
  writing: boolean;
  expanded: boolean;
  onToggle: () => void;
}

export function CheckpointRowView(props: CheckpointRowViewProps): JSX.Element {
  const { piece, writing, expanded } = props;
  return (
    <div class="reasoning reply-checkpoint">
      <button type="button" class="reasoning-toggle" aria-expanded={expanded ? "true" : "false"}
        title={expanded ? "Hides the checkpoint" : "Shows the whole checkpoint"} onClick={props.onToggle}>
        <Icon name={expanded ? "chevron.down" : "chevron.right"} size={12} class="disclosure-chevron" />
        {writing ? <Spinner size="small" /> : <Icon name="doc.text" size={14} class="muted" />}
        <strong>{checkpointTitle(piece.part)}</strong>
      </button>
      {expanded ? <div class="reply-checkpoint-body selectable">{piece.checkpoint}</div> : null}
    </div>
  );
}

function CheckpointRow(props: { piece: ReplyCheckpoint; writing: boolean }): JSX.Element {
  const [expanded, setExpanded] = useState(false);
  return <CheckpointRowView {...props} expanded={expanded} onToggle={() => setExpanded(!expanded)} />;
}

export function ReplyMarkdown(props: {
  text: string;
  images?: InlineImages | null;
  remoteImages?: boolean;
  streaming?: boolean;
  /** Checkpoints earlier in the same reply (its folded notes). */
  checkpointsBefore?: number;
}): JSX.Element {
  const { text, streaming = false, checkpointsBefore = 0, ...rest } = props;
  return (
    <>
      {replyPieces(text, streaming, checkpointsBefore).map((piece, index) => ("part" in piece
        ? <CheckpointRow key={`c${piece.part}`} piece={piece} writing={streaming && !piece.complete} />
        : <Markdown key={`t${index}`} text={piece.text} {...rest} />))}
    </>
  );
}
