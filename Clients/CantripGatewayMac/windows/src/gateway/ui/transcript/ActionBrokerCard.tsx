// Approval-Gated Action Broker card (ActionBrokerCard.snapshot): explicit irreversible target,
// preview, Privacy Gate/risk strip, Approve / Edit / Cancel, and in-place receipt.
import type { JSX } from "preact";
import { useState } from "preact/hooks";
import type { RemoteActionCard } from "../../api/types";
import * as remote from "../../state/remote";
import { Icon, symbolIcon } from "../icons";
import { confirmDialog, Sheet, toast } from "../kit";

/** Approves, or asks on the Mac's own screen. Returns why it didn't go through, to say on the card; null when it did. */
export async function actionCardApprove(card: RemoteActionCard, onMac = false): Promise<string | null> {
  if (!onMac && (card.requiresConfirm || card.state === "held")) {
    const ok = await confirmDialog({
      title: `Confirm: ${card.headline}?`,
      message: card.privacyNotice || card.riskLabel,
      confirm: card.verbTitle,
      destructive: card.isHighRisk,
    });
    if (!ok) return null;
  }
  try {
    await remote.actionBrokerApprove(card.id, card.revision, card.payloadDigest, card.approvalNonce ?? "", onMac);
    return null;
  } catch (error) {
    return (error as Error).message;
  }
}

export function ActionBrokerCard(props: { card: RemoteActionCard }): JSX.Element {
  const { card } = props;
  const [editing, setEditing] = useState(false);
  const [draft, setDraft] = useState("");
  const [showDetails, setShowDetails] = useState(false);
  const [busy, setBusy] = useState(false);
  const [refused, setRefused] = useState<string | null>(null);
  const open = (card.actions ?? []).includes("approve");
  const disabled = busy || remote.isMutating.value;

  const approve = async (onMac = false) => {
    setRefused(null);
    setBusy(true);
    setRefused(await actionCardApprove(card, onMac));
    setBusy(false);
  };

  const cancel = async () => {
    setBusy(true);
    try {
      await remote.actionBrokerCancel(card.id);
    } catch (error) {
      toast(`Cancel failed: ${(error as Error).message}`);
    } finally {
      setBusy(false);
    }
  };

  const saveEdit = async () => {
    let parsed: Record<string, unknown>;
    try {
      parsed = JSON.parse(draft) as Record<string, unknown>;
    } catch (error) {
      toast(`Invalid JSON: ${(error as Error).message}`);
      return;
    }
    setBusy(true);
    try {
      await remote.actionBrokerEdit(card.id, parsed);
      setEditing(false);
    } catch (error) {
      toast(`Edit failed: ${(error as Error).message}`);
    } finally {
      setBusy(false);
    }
  };

  const iconName = symbolIcon(card.symbol) ?? "checkmark.circle";

  return (
    <>
      <section class={`muse-card ${card.state}`} role="group" aria-label={card.headline}>
        <div class="row" style="align-items:center;gap:6px">
          <Icon name={iconName} size={16} />
          <span class="muse-label">{card.verbTitle}{card.edited ? ` · Edited (rev ${card.revision})` : ""}</span>
          <span class="spacer" />
          <span class="pill neutral">{card.state}</span>
        </div>
        <strong class="muse-title">{card.headline}</strong>
        {card.previewLines?.length ? (
          <pre class="muse-text selectable">{card.previewLines.join("\n")}</pre>
        ) : null}
        {open && (card.privacyNotice || card.riskLabel) ? (
          <p class="act-queue-note" role="note">{card.privacyNotice ?? card.riskLabel}</p>
        ) : null}
        <p class="muse-status">{card.statusLine}</p>
        {open && (refused ?? card.confirmation) ? <p class="act-queue-note" role="status">{refused ?? card.confirmation}</p> : null}
        {open && refused ? (
          <button type="button" class="btn small" disabled={disabled} onClick={() => void approve(true)}>Ask on the Mac Instead</button>
        ) : null}
        {open && card.cancelNote ? <p class="act-queue-note" role="note">{card.cancelNote}</p> : null}
        {open ? (
          <div class="row muse-actions">
            <button type="button" class="btn primary" disabled={disabled} onClick={() => void approve()}>
              <Icon name="checkmark.circle" size={14} />{card.state === "held" ? "Approve anyway" : "Approve"}
            </button>
            {card.actions.includes("edit") ? <button type="button" class="btn" disabled={disabled} onClick={() => {
              setDraft(JSON.stringify(card.payload ?? {}, null, 2));
              setEditing(true);
            }}>
              <Icon name="pencil" size={14} />Edit
            </button> : null}
            <button type="button" class="btn" disabled={disabled} onClick={() => void cancel()}>
              <Icon name="xmark" size={14} />Cancel
            </button>
          </div>
        ) : (
          <div>
            <button type="button" class="btn small" onClick={() => setShowDetails((v) => !v)}>
              {showDetails ? "Hide details" : "View details"}
            </button>
            {showDetails ? (
              <div class="act-footnotes" style="margin-top:6px">
                {card.executor ? <p>Approved via: {card.executor}</p> : null}
                <p>Target: {card.targetSummary}</p>
                {card.resultReference ? <p>Reference: {card.resultReference}</p> : null}
                <p>Digest: {card.payloadDigest.slice(0, 16)}… (rev {card.revision})</p>
              </div>
            ) : null}
          </div>
        )}
      </section>
      {editing ? (
        <Sheet title={`Edit: ${card.verbTitle}`} onClose={() => setEditing(false)} width={560} height={420}
          footer={<>
            <button type="button" class="btn" disabled={busy} onClick={() => setEditing(false)}>Cancel</button>
            <button type="button" class="btn primary" disabled={busy} onClick={() => void saveEdit()}>Save</button>
          </>}>
          <div class="act-content">
            <textarea class="act-edit-textarea" value={draft} autofocus
              onInput={(event) => setDraft((event.target as HTMLTextAreaElement).value)} />
          </div>
        </Sheet>
      ) : null}
    </>
  );
}
