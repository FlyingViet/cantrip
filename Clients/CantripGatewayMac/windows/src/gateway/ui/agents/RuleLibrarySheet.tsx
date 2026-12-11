// Shared Rule Library modal (matching CantripSharedRuleLibraryView.swift).
import type { JSX } from "preact";
import { useEffect, useState } from "preact/hooks";
import type { AgentRuleKind, SharedRule } from "../../api/agentsAndSpaces";
import {
  patchRule,
  refreshRules,
  removeRule,
  runPolishRule,
  saveNewRule,
  sharedRules,
} from "../../state/agentsAndSpaces";
import { Icon } from "../icons";
import { confirmDialog, Sheet, toast } from "../kit";

export function RuleLibrarySheet(props: { onClose: () => void }): JSX.Element {
  const [filter, setFilter] = useState<"all" | "guardrail" | "guidance">("all");
  const [query, setQuery] = useState("");
  const [title, setTitle] = useState("");
  const [instruction, setInstruction] = useState("");
  const [kind, setKind] = useState<AgentRuleKind>("guidance");
  const [autoAttach, setAutoAttach] = useState(false);
  const [busy, setBusy] = useState(false);

  useEffect(() => { void refreshRules(); }, []);

  const rules = sharedRules.value.filter((r) => {
    if (filter !== "all" && r.kind !== filter) return false;
    if (query.trim() && !`${r.title} ${r.instruction} ${r.category}`.toLowerCase().includes(query.trim().toLowerCase())) return false;
    return true;
  });

  async function onPolish(): Promise<void> {
    if (!instruction.trim() || busy) return;
    setBusy(true);
    try {
      const res = await runPolishRule({ instruction: instruction.trim(), kind, title: title.trim() || undefined });
      setTitle(res.title);
      setInstruction(res.instruction);
      setKind(res.kind);
      toast(res.summary || "Polished rule.");
    } catch (e) {
      toast(`Polish failed: ${(e as Error).message}`);
    } finally {
      setBusy(false);
    }
  }

  async function onAdd(): Promise<void> {
    if (!instruction.trim() || busy) return;
    setBusy(true);
    try {
      await saveNewRule({
        title: title.trim() || instruction.trim().slice(0, 64),
        instruction: instruction.trim(),
        kind,
        category: "general",
        enabled: true,
        autoAttachToNewAgents: autoAttach,
      });
      setTitle("");
      setInstruction("");
      setAutoAttach(false);
      toast("Added shared rule.");
    } catch (e) {
      toast(`Add failed: ${(e as Error).message}`);
    } finally {
      setBusy(false);
    }
  }

  async function onToggleEnabled(rule: SharedRule): Promise<void> {
    try { await patchRule(rule.id, { enabled: !rule.enabled }); } catch (e) { toast(`Update failed: ${(e as Error).message}`); }
  }

  async function onDelete(rule: SharedRule): Promise<void> {
    const linked = rule.linkedAgentIDs?.length ?? 0;
    const ok = await confirmDialog({
      title: `Delete shared rule "${rule.title}"?`,
      message: linked > 0
        ? `This permanently deletes the rule and unlinks it from ${linked} Specialist Agent${linked === 1 ? "" : "s"}.`
        : "This permanently removes the shared rule from the library.",
      confirm: "Delete Rule",
      destructive: true,
    });
    if (!ok) return;
    try { await removeRule(rule.id); toast(`Deleted "${rule.title}".`); } catch (e) { toast(`Delete failed: ${(e as Error).message}`); }
  }

  return (
    <Sheet
      title="Shared Rule Library"
      wide
      onClose={props.onClose}
      footer={<button type="button" class="btn primary" onClick={props.onClose}>Done</button>}
    >
      <div class="rule-library">
        <div class="rule-add-card">
          <div class="field-grid-2">
            <input type="text" class="text-input" value={title} placeholder="Short rule title (optional)"
              onInput={(e) => setTitle((e.target as HTMLInputElement).value)} />
            <select class="select-input" value={kind} onChange={(e) => setKind((e.target as HTMLSelectElement).value as AgentRuleKind)}>
              <option value="guidance">Guidance (prompt rule)</option>
              <option value="guardrail">Guardrail (enforced policy)</option>
            </select>
          </div>
          <textarea class="text-area" rows={2} value={instruction} placeholder="Write a reusable rule (e.g. Never commit secrets, or Always confirm before spending)…"
            onInput={(e) => setInstruction((e.target as HTMLTextAreaElement).value)} />
          <div class="rule-add-actions">
            <label class="check-row">
              <input type="checkbox" checked={autoAttach} onChange={(e) => setAutoAttach((e.target as HTMLInputElement).checked)} />
              <span>Auto-attach to new agents</span>
            </label>
            <div class="rule-add-btns">
              <button type="button" class="btn small" disabled={!instruction.trim() || busy} onClick={() => void onPolish()}>
                <Icon name="sparkles" size={12} />
                <span>Polish</span>
              </button>
              <button type="button" class="btn small primary" disabled={!instruction.trim() || busy} onClick={() => void onAdd()}>
                Add Rule
              </button>
            </div>
          </div>
        </div>

        <div class="rule-filter-bar">
          <div class="inspector-seg compact">
            {(["all", "guardrail", "guidance"] as const).map((f) => (
              <button key={f} type="button" class={`inspector-seg-btn${filter === f ? " active" : ""}`} onClick={() => setFilter(f)}>
                {f === "all" ? `All (${sharedRules.value.length})` : f === "guardrail" ? "Guardrails" : "Guidance"}
              </button>
            ))}
          </div>
          <input type="search" class="text-input compact" value={query} placeholder="Search rules…"
            onInput={(e) => setQuery((e.target as HTMLInputElement).value)} />
        </div>

        {rules.length === 0 ? (
          <div class="insp-empty padded">No shared rules match this filter yet.</div>
        ) : (
          <div class="rule-list">
            {rules.map((r) => (
              <div key={r.id} class={`rule-item${r.enabled ? "" : " paused"}`}>
                <div class="rule-item-main">
                  <div class="insp-rule-top">
                    <span class={`insp-pill ${r.kind === "guardrail" ? "danger" : "accent"}`}>{r.kind}</span>
                    <strong>{r.title}</strong>
                    {r.autoAttachToNewAgents ? <span class="insp-pill">Auto-attach</span> : null}
                    <span class="muted">{r.activeAgentCount ?? 0} active agent{(r.activeAgentCount ?? 0) === 1 ? "" : "s"}</span>
                  </div>
                  <p class="insp-rule-text">{r.instruction}</p>
                </div>
                <div class="insp-rule-btns">
                  <button type="button" class="btn small" onClick={() => void onToggleEnabled(r)}>{r.enabled ? "Enabled" : "Paused"}</button>
                  <button type="button" class="btn small danger" aria-label={`Delete ${r.title}`} onClick={() => void onDelete(r)}>
                    <Icon name="trash" size={12} />
                  </button>
                </div>
              </div>
            ))}
          </div>
        )}
      </div>
    </Sheet>
  );
}
