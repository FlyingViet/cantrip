// Specialist Agent Profile Editor sheet (matching CantripAgentProfileEditorView.swift).
import type { JSX } from "preact";
import { useState } from "preact/hooks";
import type { AgentCustomRule, AgentDraft, AgentRuleKind } from "../../api/agentsAndSpaces";
import {
  agents,
  availableMCPServers,
  patchAgent,
  promoteAgentCustomRule,
  removeAgent,
  sharedRules,
} from "../../state/agentsAndSpaces";
import * as nav from "../../state/nav";
import { Icon, symbolIcon } from "../icons";
import { confirmDialog, Sheet, toast } from "../kit";

const ACCENT_SWATCHES = ["#4C9DFF", "#34C759", "#A855F7", "#F59E0B", "#EC4899", "#38BDF8", "#EF4444"];

export function AgentProfileSheet(props: { agentID: string; onClose: () => void }): JSX.Element {
  const existing = agents.value.find((a) => a.id === props.agentID);
  const [form, setForm] = useState<AgentDraft>(() => existing ? {
    name: existing.name,
    subtitle: existing.subtitle,
    icon: existing.icon,
    accent: existing.accent,
    expertise: existing.expertise,
    sharedRuleLinks: [...existing.sharedRuleLinks],
    customRules: [...existing.customRules],
    allowedMCPServers: [...existing.allowedMCPServers],
    ownedSpaceIDs: [...existing.ownedSpaceIDs],
    ownedTaskIDs: [...existing.ownedTaskIDs],
    collaborateWithAgents: existing.collaborateWithAgents,
    allowedCollaborators: [...existing.allowedCollaborators],
    showInCantrip: existing.showInCantrip,
    canAccessCodingProjects: existing.canAccessCodingProjects,
    modelTier: existing.modelTier,
    privacyMode: existing.privacyMode,
    notificationTarget: existing.notificationTarget,
  } : {
    name: "", subtitle: "", icon: "sparkles", accent: "#4C9DFF", expertise: "",
    sharedRuleLinks: [], customRules: [], allowedMCPServers: [], ownedSpaceIDs: [], ownedTaskIDs: [],
    collaborateWithAgents: true, allowedCollaborators: [], showInCantrip: true,
    canAccessCodingProjects: false, modelTier: "standard", privacyMode: "cloudAllowed", notificationTarget: "familiar",
  });
  const [newRuleText, setNewRuleText] = useState("");
  const [newRuleKind, setNewRuleKind] = useState<AgentRuleKind>("guidance");
  const [saving, setSaving] = useState(false);

  if (!existing) {
    return (
      <Sheet title="Agent Profile" fit width={420} onClose={props.onClose}
        footer={<button type="button" class="btn primary" onClick={props.onClose}>Done</button>}>
        <p class="muted">That Specialist Agent is no longer available.</p>
      </Sheet>
    );
  }

  function addCustomRule(): void {
    const text = newRuleText.trim();
    if (!text) return;
    const rule: AgentCustomRule = {
      id: typeof crypto !== "undefined" && crypto.randomUUID ? crypto.randomUUID().toUpperCase() : String(Date.now()),
      instruction: text,
      kind: newRuleKind,
      category: "general",
      enabled: true,
      origin: "user",
    };
    setForm({ ...form, customRules: [...form.customRules, rule] });
    setNewRuleText("");
  }

  function toggleSharedLink(ruleID: string): void {
    const linked = form.sharedRuleLinks.some((l) => l.ruleID === ruleID);
    setForm({
      ...form,
      sharedRuleLinks: linked
        ? form.sharedRuleLinks.filter((l) => l.ruleID !== ruleID)
        : [...form.sharedRuleLinks, { ruleID, paused: false }],
    });
  }

  async function onPromote(ruleID: string): Promise<void> {
    try {
      const res = await promoteAgentCustomRule(existing!.id, ruleID);
      setForm({
        ...form,
        customRules: res.agent.agent.customRules,
        sharedRuleLinks: res.agent.agent.sharedRuleLinks,
      });
      toast("Promoted custom rule to Shared Rule Library.");
    } catch (e) {
      toast(`Promote failed: ${(e as Error).message}`);
    }
  }

  async function onSave(): Promise<void> {
    if (!form.name.trim() || saving) return;
    setSaving(true);
    try {
      await patchAgent(existing!.id, form);
      toast(`Saved ${form.name}.`);
      props.onClose();
    } catch (e) {
      toast(`Save failed: ${(e as Error).message}`);
    } finally {
      setSaving(false);
    }
  }

  async function onDelete(): Promise<void> {
    const ok = await confirmDialog({
      title: `Delete "${existing!.name}"?`,
      message: "Removes this Specialist Agent profile from the host. Shared library rules stay intact.",
      confirm: "Delete Agent",
      destructive: true,
    });
    if (!ok) return;
    try {
      await removeAgent(existing!.id);
      if (nav.openAgentID.value === existing!.id) nav.showHome("chat");
      toast(`Deleted ${existing!.name}.`);
      props.onClose();
    } catch (e) {
      toast(`Delete failed: ${(e as Error).message}`);
    }
  }

  return (
    <Sheet
      title={`Edit ${existing.name}`}
      wide
      locked={saving}
      onClose={props.onClose}
      footer={
        <>
          <button type="button" class="btn danger" disabled={saving} onClick={() => void onDelete()}>Delete Agent</button>
          <span class="spacer" />
          <button type="button" class="btn" disabled={saving} onClick={props.onClose}>Cancel</button>
          <button type="button" class="btn primary" disabled={!form.name.trim() || saving} onClick={() => void onSave()}>
            {saving ? "Saving…" : "Save Changes"}
          </button>
        </>
      }
    >
      <div class="agent-editor-stack">
        <div class="field-grid-2">
          <label class="field-label">
            <span>Name</span>
            <input type="text" class="text-input" value={form.name} onInput={(e) => setForm({ ...form, name: (e.target as HTMLInputElement).value })} />
          </label>
          <label class="field-label">
            <span>Subtitle</span>
            <input type="text" class="text-input" value={form.subtitle} onInput={(e) => setForm({ ...form, subtitle: (e.target as HTMLInputElement).value })} />
          </label>
        </div>

        <div class="swatch-row">
          {ACCENT_SWATCHES.map((hex) => (
            <button key={hex} type="button" class={`swatch${form.accent.toUpperCase() === hex ? " selected" : ""}`}
              style={{ background: hex }} aria-label={`Accent ${hex}`} onClick={() => setForm({ ...form, accent: hex })} />
          ))}
        </div>

        <label class="field-label">
          <span>Expertise</span>
          <textarea class="text-area" rows={3} value={form.expertise}
            onInput={(e) => setForm({ ...form, expertise: (e.target as HTMLTextAreaElement).value })} />
        </label>

        <div class="field-grid-3">
          <label class="field-label">
            <span>Model Tier</span>
            <select class="select-input" value={form.modelTier} onChange={(e) => setForm({ ...form, modelTier: (e.target as HTMLSelectElement).value })}>
              <option value="standard">Standard</option>
              <option value="fast">Fast</option>
              <option value="deep">Deep</option>
            </select>
          </label>
          <label class="field-label">
            <span>Privacy</span>
            <select class="select-input" value={form.privacyMode} onChange={(e) => setForm({ ...form, privacyMode: (e.target as HTMLSelectElement).value })}>
              <option value="cloudAllowed">Cloud Allowed</option>
              <option value="localOnly">Local-Only</option>
            </select>
          </label>
          <label class="field-label">
            <span>Notifications</span>
            <select class="select-input" value={form.notificationTarget}
              onChange={(e) => setForm({ ...form, notificationTarget: (e.target as HTMLSelectElement).value as AgentDraft["notificationTarget"] })}>
              <option value="familiar">Familiar</option>
              <option value="cantrip">Cantrip</option>
              <option value="both">Both</option>
            </select>
          </label>
        </div>

        <div class="field-grid-2">
          <label class="check-row">
            <input type="checkbox" checked={form.canAccessCodingProjects}
              onChange={(e) => setForm({ ...form, canAccessCodingProjects: (e.target as HTMLInputElement).checked })} />
            <span>Coding project access</span>
          </label>
          <label class="check-row">
            <input type="checkbox" checked={form.showInCantrip}
              onChange={(e) => setForm({ ...form, showInCantrip: (e.target as HTMLInputElement).checked })} />
            <span>Show in Cantrip sidebar</span>
          </label>
        </div>

        <div class="field-label">
          <span>Shared Rules Attached ({form.sharedRuleLinks.length}/{sharedRules.value.length})</span>
          {sharedRules.value.length === 0 ? (
            <p class="muted">No shared rules in the library yet.</p>
          ) : (
            <div class="insp-chip-wrap">
              {sharedRules.value.map((r) => {
                const on = form.sharedRuleLinks.some((l) => l.ruleID === r.id);
                return (
                  <button key={r.id} type="button" class={`chip-btn${on ? " active" : ""}`} onClick={() => toggleSharedLink(r.id)}>
                    <Icon name={r.kind === "guardrail" ? "lock.shield.fill" : "sparkles"} size={12} />
                    <span>{r.title}</span>
                  </button>
                );
              })}
            </div>
          )}
        </div>

        <div class="field-label">
          <span>Agent-Specific Rules ({form.customRules.length})</span>
          <div class="agent-rule-add">
            <select class="select-input compact" value={newRuleKind}
              onChange={(e) => setNewRuleKind((e.target as HTMLSelectElement).value as AgentRuleKind)}>
              <option value="guidance">Guidance</option>
              <option value="guardrail">Guardrail</option>
            </select>
            <input type="text" class="text-input" value={newRuleText} placeholder="Add a standing rule for this agent…"
              onInput={(e) => setNewRuleText((e.target as HTMLInputElement).value)}
              onKeyDown={(e) => { if (e.key === "Enter") { e.preventDefault(); addCustomRule(); } }} />
            <button type="button" class="btn small" onClick={addCustomRule}>Add</button>
          </div>
          {form.customRules.map((r) => (
            <div key={r.id} class="insp-rule-row">
              <div class="insp-rule-info">
                <span class={`insp-pill ${r.kind === "guardrail" ? "danger" : "accent"}`}>{r.kind}</span>
                <span class="insp-rule-text">{r.instruction}</span>
              </div>
              <div class="insp-rule-btns">
                {existing.customRules.some((c) => c.id === r.id) ? (
                  <button type="button" class="btn small" title="Promote to Shared Rule Library" onClick={() => void onPromote(r.id)}>Promote</button>
                ) : null}
                <button type="button" class="btn small danger" aria-label="Remove rule"
                  onClick={() => setForm({ ...form, customRules: form.customRules.filter((x) => x.id !== r.id) })}>
                  <Icon name="xmark" size={12} />
                </button>
              </div>
            </div>
          ))}
        </div>

        {availableMCPServers.value.length > 0 ? (
          <div class="field-label">
            <span>Allowed MCP Servers</span>
            <div class="insp-chip-wrap">
              {availableMCPServers.value.map((srv) => {
                const on = form.allowedMCPServers.includes(srv);
                return (
                  <button key={srv} type="button" class={`chip-btn${on ? " active" : ""}`}
                    onClick={() => setForm({
                      ...form,
                      allowedMCPServers: on ? form.allowedMCPServers.filter((x) => x !== srv) : [...form.allowedMCPServers, srv],
                    })}>
                    {srv}
                  </button>
                );
              })}
            </div>
          </div>
        ) : null}
      </div>
    </Sheet>
  );
}
