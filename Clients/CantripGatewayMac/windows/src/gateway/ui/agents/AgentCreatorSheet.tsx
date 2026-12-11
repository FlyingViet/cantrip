// Conversational AI Agent Creator sheet (matching CantripAgentCreatorView.swift).
import type { JSX } from "preact";
import { useState } from "preact/hooks";
import { emptyAgentDraft, type AgentDraft, type AgentDraftTurn } from "../../api/agentsAndSpaces";
import { availableMCPServers, runAgentDraft, saveNewAgent } from "../../state/agentsAndSpaces";
import * as nav from "../../state/nav";
import { Icon, symbolIcon } from "../icons";
import { Sheet, toast } from "../kit";
import { sanitizeAccentHex } from "../spaces/spaceKit";

const ACCENT_SWATCHES = ["#4C9DFF", "#34C759", "#A855F7", "#F59E0B", "#EC4899", "#38BDF8", "#EF4444"];
const ICON_CHOICES = ["sparkles", "wrench", "lock.shield.fill", "dollarsign.circle", "airplane", "brain", "calendar", "bolt"];
const STARTER_PROMPTS = [
  "Build a Travel Planner agent that compares flights and always asks before booking.",
  "Build a Finance Coach that tracks spending and blocks unconfirmed purchases.",
  "Build a Security Reviewer for coding repos with read-only audit rules.",
];

export function AgentCreatorSheet(props: { onClose: () => void }): JSX.Element {
  const [draft, setDraft] = useState<AgentDraft>(emptyAgentDraft());
  const [history, setHistory] = useState<AgentDraftTurn[]>([]);
  const [prompt, setPrompt] = useState("");
  const [drafting, setDrafting] = useState(false);
  const [saving, setSaving] = useState(false);

  async function sendDraftPrompt(text?: string): Promise<void> {
    const clean = (text ?? prompt).trim();
    if (!clean || drafting) return;
    setDrafting(true);
    setPrompt("");
    const userTurn: AgentDraftTurn = { role: "user", text: clean };
    const nextHistory = [...history, userTurn];
    setHistory(nextHistory);
    try {
      const res = await runAgentDraft(clean, draft, nextHistory);
      setDraft(res.draft);
      setHistory([...nextHistory, { role: "assistant", text: res.assistantMessage, badges: res.badges }]);
    } catch (e) {
      toast(`Draft failed: ${(e as Error).message}`);
    } finally {
      setDrafting(false);
    }
  }

  async function onCreate(): Promise<void> {
    if (!draft.name.trim() || saving) return;
    setSaving(true);
    try {
      const created = await saveNewAgent(draft);
      toast(`Created Specialist Agent "${created.agent.name}".`);
      props.onClose();
      nav.openAgent(created.agent.id);
    } catch (e) {
      toast(`Create failed: ${(e as Error).message}`);
    } finally {
      setSaving(false);
    }
  }

  const accent = sanitizeAccentHex(draft.accent);

  return (
    <Sheet
      title="New Specialist Agent"
      wide
      locked={saving}
      onClose={props.onClose}
      footer={
        <>
          <button type="button" class="btn" onClick={props.onClose}>Cancel</button>
          <button type="button" class="btn primary" disabled={!draft.name.trim() || saving} onClick={() => void onCreate()}>
            {saving ? "Creating…" : "Create Agent"}
          </button>
        </>
      }
    >
      <div class="agent-creator-split">
        <div class="agent-creator-chat">
          <div class="agent-creator-hint">Describe what this specialist should do — Cantrip drafts its profile, guardrails, and permissions live.</div>
          <div class="agent-creator-starters">
            {STARTER_PROMPTS.map((s) => (
              <button key={s} type="button" class="chip-btn" disabled={drafting} onClick={() => void sendDraftPrompt(s)}>
                {s}
              </button>
            ))}
          </div>
          <div class="agent-creator-log">
            {history.map((turn, idx) => (
              <div key={idx} class={`agent-turn ${turn.role}`}>
                <p>{turn.text}</p>
                {turn.badges?.length ? (
                  <div class="insp-chip-wrap">{turn.badges.map((b) => <span key={b} class="insp-pill accent">{b}</span>)}</div>
                ) : null}
              </div>
            ))}
            {drafting ? <div class="agent-turn assistant"><span class="spinner small" /> Drafting profile…</div> : null}
          </div>
          <form class="agent-creator-input" onSubmit={(e) => { e.preventDefault(); void sendDraftPrompt(); }}>
            <input
              type="text"
              class="text-input"
              value={prompt}
              placeholder="Refine expertise, add guardrails, or choose tools…"
              onInput={(e) => setPrompt((e.target as HTMLInputElement).value)}
            />
            <button type="submit" class="btn primary" disabled={!prompt.trim() || drafting}>Draft</button>
          </form>
        </div>

        <div class="agent-creator-preview">
          <div class="agent-preview-head">
            <span class="agent-badge" style={{ background: `${accent}24`, color: accent }}>
              <Icon name={symbolIcon(draft.icon) ?? "sparkles"} size={18} />
            </span>
            <input
              type="text"
              class="text-input"
              value={draft.name}
              placeholder="Agent Name (required)"
              aria-label="Agent Name"
              onInput={(e) => setDraft({ ...draft, name: (e.target as HTMLInputElement).value })}
            />
          </div>

          <label class="field-label">
            <span>Subtitle</span>
            <input type="text" class="text-input" value={draft.subtitle} placeholder="Short role summary"
              onInput={(e) => setDraft({ ...draft, subtitle: (e.target as HTMLInputElement).value })} />
          </label>

          <div class="field-row">
            <div class="swatch-row" aria-label="Accent color">
              {ACCENT_SWATCHES.map((hex) => (
                <button key={hex} type="button" class={`swatch${draft.accent.toUpperCase() === hex ? " selected" : ""}`}
                  style={{ background: hex }} aria-label={`Accent ${hex}`}
                  onClick={() => setDraft({ ...draft, accent: hex })} />
              ))}
            </div>
            <div class="icon-row" aria-label="Icon">
              {ICON_CHOICES.map((ic) => (
                <button key={ic} type="button" class={`icon-pick${draft.icon === ic ? " selected" : ""}`}
                  aria-label={ic} onClick={() => setDraft({ ...draft, icon: ic })}>
                  <Icon name={symbolIcon(ic) ?? "sparkles"} size={14} />
                </button>
              ))}
            </div>
          </div>

          <label class="field-label">
            <span>Expertise &amp; Standing Brief</span>
            <textarea class="text-area" rows={4} value={draft.expertise} placeholder="What this specialist knows and how it works…"
              onInput={(e) => setDraft({ ...draft, expertise: (e.target as HTMLTextAreaElement).value })} />
          </label>

          <div class="field-grid-2">
            <label class="field-label">
              <span>Model Tier</span>
              <select class="select-input" value={draft.modelTier} onChange={(e) => setDraft({ ...draft, modelTier: (e.target as HTMLSelectElement).value })}>
                <option value="standard">Standard</option>
                <option value="fast">Fast</option>
                <option value="deep">Deep Reasoning</option>
              </select>
            </label>
            <label class="field-label">
              <span>Privacy Mode</span>
              <select class="select-input" value={draft.privacyMode} onChange={(e) => setDraft({ ...draft, privacyMode: (e.target as HTMLSelectElement).value })}>
                <option value="cloudAllowed">Cloud Allowed</option>
                <option value="localOnly">Local-Only Private</option>
              </select>
            </label>
          </div>

          <label class="check-row">
            <input type="checkbox" checked={draft.canAccessCodingProjects}
              onChange={(e) => setDraft({ ...draft, canAccessCodingProjects: (e.target as HTMLInputElement).checked })} />
            <span>Allow access to coding project repositories</span>
          </label>
          <label class="check-row">
            <input type="checkbox" checked={draft.collaborateWithAgents}
              onChange={(e) => setDraft({ ...draft, collaborateWithAgents: (e.target as HTMLInputElement).checked })} />
            <span>Allow consulting other Specialist Agents</span>
          </label>

          {availableMCPServers.value.length > 0 ? (
            <div class="field-label">
              <span>Allowed MCP Servers</span>
              <div class="insp-chip-wrap">
                {availableMCPServers.value.map((srv) => {
                  const on = draft.allowedMCPServers.includes(srv);
                  return (
                    <button key={srv} type="button" class={`chip-btn${on ? " active" : ""}`}
                      onClick={() => setDraft({
                        ...draft,
                        allowedMCPServers: on ? draft.allowedMCPServers.filter((x) => x !== srv) : [...draft.allowedMCPServers, srv],
                      })}>
                      {srv}
                    </button>
                  );
                })}
              </div>
            </div>
          ) : null}

          {draft.customRules.length > 0 ? (
            <div class="field-label">
              <span>Drafted Rules ({draft.customRules.length})</span>
              {draft.customRules.map((r) => (
                <div key={r.id} class="insp-rule-row">
                  <span class={`insp-pill ${r.kind === "guardrail" ? "danger" : "accent"}`}>{r.kind}</span>
                  <span class="insp-rule-text">{r.instruction}</span>
                </div>
              ))}
            </div>
          ) : null}
        </div>
      </div>
    </Sheet>
  );
}
