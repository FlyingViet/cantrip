import { randomUUID } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const SAFE_HEX_RE = /^#[0-9a-f]{6}$/i;

export type HostAgentRuleKind = "guidance" | "guardrail";
export type HostNotificationTarget = "familiar" | "cantrip" | "both";

export interface HostGuardrailSpec {
  preset: string;
  mcpServers?: string[];
  effect?: string;
  commands?: string[];
  mcp?: string[];
  verbs?: string[];
  tools?: string[];
  kinds?: string[];
  askEveryTime?: boolean;
}

export interface HostAgentRuleLink {
  ruleID: string;
  paused: boolean;
}

export interface HostAgentCustomRule {
  id: string;
  instruction: string;
  kind: HostAgentRuleKind;
  category: string;
  enabled: boolean;
  guardrailSpec?: HostGuardrailSpec | null;
  origin?: string;
  createdAt?: string;
  updatedAt?: string;
}

export interface HostSharedRule {
  id: string;
  title: string;
  instruction: string;
  kind: HostAgentRuleKind;
  category: string;
  enabled: boolean;
  autoAttachToNewAgents: boolean;
  guardrailSpec?: HostGuardrailSpec | null;
  createdAt: string;
  updatedAt: string;
}

export interface HostSpecialistAgent {
  id: string;
  name: string;
  subtitle: string;
  icon: string;
  accent: string;
  expertise: string;
  sharedRuleLinks: HostAgentRuleLink[];
  customRules: HostAgentCustomRule[];
  allowedMCPServers: string[];
  ownedSpaceIDs: string[];
  ownedTaskIDs: string[];
  collaborateWithAgents: boolean;
  allowedCollaborators: string[];
  showInCantrip: boolean;
  canAccessCodingProjects: boolean;
  modelTier: string;
  privacyMode: string;
  notificationTarget: HostNotificationTarget;
  sessionID?: string;
  lastActivityAt?: string;
  createdAt: string;
  updatedAt: string;
}

export interface HostAgentCommsEvent {
  id: string;
  kind: "consult" | "delegate" | "handoff";
  fromID?: string;
  fromLabel: string;
  toID: string;
  toLabel: string;
  summary: string;
  hopDepth: number;
  status: string;
  createdAt: string;
}

interface PersistedAgentsDoc {
  version: number;
  revision: string;
  agents: HostSpecialistAgent[];
  comms: HostAgentCommsEvent[];
}

interface PersistedRulesDoc {
  version: number;
  revision: string;
  rules: HostSharedRule[];
}

function writeAtomicJSON(filePath: string, payload: unknown): void {
  mkdirSync(dirname(filePath), { recursive: true, mode: 0o700 });
  const tmp = `${filePath}.tmp`;
  writeFileSync(tmp, JSON.stringify(payload, null, 2), { mode: 0o600 });
  renameSync(tmp, filePath);
}

function cleanStr(v: unknown, max = 200): string {
  return typeof v === "string" ? v.replace(/[\u0000-\u001f\u007f]/g, " ").trim().slice(0, max) : "";
}

function cleanAccent(v: unknown): string {
  const s = typeof v === "string" ? v.trim() : "";
  return SAFE_HEX_RE.test(s) ? s.toUpperCase() : "#4C9DFF";
}

function cleanKind(v: unknown): HostAgentRuleKind {
  return v === "guardrail" ? "guardrail" : "guidance";
}

function cleanNotificationTarget(v: unknown): HostNotificationTarget {
  return v === "cantrip" || v === "both" ? v : "familiar";
}

function cleanStringArray(v: unknown, maxItems = 40, maxLen = 120): string[] {
  if (!Array.isArray(v)) return [];
  const out: string[] = [];
  for (const item of v) {
    const s = cleanStr(item, maxLen);
    if (s && !out.includes(s)) out.push(s);
    if (out.length >= maxItems) break;
  }
  return out;
}

function cleanCustomRules(v: unknown): HostAgentCustomRule[] {
  if (!Array.isArray(v)) return [];
  const now = new Date().toISOString();
  const out: HostAgentCustomRule[] = [];
  for (const raw of v as Array<Record<string, unknown>>) {
    if (!raw || typeof raw !== "object") continue;
    const instruction = typeof raw.instruction === "string" ? raw.instruction.trim().slice(0, 1200) : "";
    if (!instruction) continue;
    out.push({
      id: typeof raw.id === "string" && raw.id.trim() ? raw.id.trim() : randomUUID().toUpperCase(),
      instruction,
      kind: cleanKind(raw.kind),
      category: cleanStr(raw.category, 40) || "general",
      enabled: raw.enabled !== false,
      guardrailSpec: raw.guardrailSpec && typeof raw.guardrailSpec === "object" ? (raw.guardrailSpec as HostGuardrailSpec) : null,
      origin: cleanStr(raw.origin, 30) || "user",
      createdAt: typeof raw.createdAt === "string" ? raw.createdAt : now,
      updatedAt: now,
    });
    if (out.length >= 60) break;
  }
  return out;
}

function cleanRuleLinks(v: unknown, validRuleIDs: Set<string>): HostAgentRuleLink[] {
  if (!Array.isArray(v)) return [];
  const seen = new Set<string>();
  const out: HostAgentRuleLink[] = [];
  for (const raw of v as Array<Record<string, unknown>>) {
    const ruleID = typeof raw?.ruleID === "string" ? raw.ruleID.trim() : "";
    if (!ruleID || seen.has(ruleID) || !validRuleIDs.has(ruleID)) continue;
    seen.add(ruleID);
    out.push({ ruleID, paused: raw.paused === true });
  }
  return out;
}

export interface AgentsEngineHooks {
  availableMCPServers: () => string[];
  ensureAgentSession: (agent: HostSpecialistAgent, guardrailPresets: string[]) => Record<string, unknown>;
  disposeAgentSession: (sessionID: string) => void;
  getAgentSessionSummary: (sessionID: string) => Record<string, unknown> | null;
  getSpacesForIDs: (ids: string[]) => Array<Record<string, unknown>>;
  getTasksForIDs: (ids: string[]) => Array<Record<string, unknown>>;
}

/**
 * Windows Host Specialist Agents & Shared Rule Library Engine (`/api/v1/agents*`, `/api/v1/rules*`),
 * matching macOS `CantripRemoteAgents.swift` and `CantripRemoteAPI+Agents.swift`.
 */
export class HostAgentsEngine {
  private readonly agentsFile: string;
  private readonly rulesFile: string;
  private agentsDoc: PersistedAgentsDoc;
  private rulesDoc: PersistedRulesDoc;

  constructor(dataDir: string, private readonly hooks: AgentsEngineHooks) {
    this.agentsFile = join(dataDir, "agents.json");
    this.rulesFile = join(dataDir, "shared-rules.json");
    this.rulesDoc = this.loadRules();
    this.agentsDoc = this.loadAgents();
  }

  private loadRules(): PersistedRulesDoc {
    if (existsSync(this.rulesFile)) {
      try {
        const parsed = JSON.parse(readFileSync(this.rulesFile, "utf8")) as Partial<PersistedRulesDoc>;
        if (Array.isArray(parsed.rules)) {
          return { version: 1, revision: typeof parsed.revision === "string" ? parsed.revision : randomUUID(), rules: parsed.rules };
        }
      } catch { /* start clean */ }
    }
    return { version: 1, revision: randomUUID(), rules: [] };
  }

  private loadAgents(): PersistedAgentsDoc {
    if (existsSync(this.agentsFile)) {
      try {
        const parsed = JSON.parse(readFileSync(this.agentsFile, "utf8")) as Partial<PersistedAgentsDoc>;
        if (Array.isArray(parsed.agents)) {
          return {
            version: 1,
            revision: typeof parsed.revision === "string" ? parsed.revision : randomUUID(),
            agents: parsed.agents,
            comms: Array.isArray(parsed.comms) ? parsed.comms : [],
          };
        }
      } catch { /* start clean */ }
    }
    return { version: 1, revision: randomUUID(), agents: [], comms: [] };
  }

  private saveAgents(): void {
    this.agentsDoc.revision = randomUUID();
    writeAtomicJSON(this.agentsFile, this.agentsDoc);
  }

  private saveRules(): void {
    this.rulesDoc.revision = randomUUID();
    writeAtomicJSON(this.rulesFile, this.rulesDoc);
  }

  private resolveRulesFor(agent: HostSpecialistAgent): Array<Record<string, unknown>> {
    const out: Array<Record<string, unknown>> = [];
    for (const link of agent.sharedRuleLinks) {
      const rule = this.rulesDoc.rules.find((r) => r.id === link.ruleID);
      if (!rule) continue;
      const linkedCount = this.agentsDoc.agents.filter((a) => a.sharedRuleLinks.some((l) => l.ruleID === rule.id)).length;
      out.push({
        id: rule.id,
        source: "shared",
        sharedRuleID: rule.id,
        title: rule.title,
        instruction: rule.instruction,
        kind: rule.kind,
        category: rule.category,
        guardrailSpec: rule.guardrailSpec ?? null,
        globallyEnabled: rule.enabled,
        locallyPaused: link.paused,
        effectivelyActive: rule.enabled && !link.paused,
        syncedAgentCount: linkedCount,
        origin: "library",
      });
    }
    for (const custom of agent.customRules) {
      out.push({
        id: custom.id,
        source: "custom",
        sharedRuleID: null,
        title: custom.instruction.slice(0, 80),
        instruction: custom.instruction,
        kind: custom.kind,
        category: custom.category,
        guardrailSpec: custom.guardrailSpec ?? null,
        globallyEnabled: custom.enabled,
        locallyPaused: !custom.enabled,
        effectivelyActive: custom.enabled,
        syncedAgentCount: 1,
        origin: custom.origin ?? "user",
      });
    }
    return out;
  }

  private enrichAgent(agent: HostSpecialistAgent): Record<string, unknown> {
    const resolved = this.resolveRulesFor(agent);
    const activeRuleCount = resolved.filter((r) => r.effectivelyActive === true).length;
    const sess = agent.sessionID ? this.hooks.getAgentSessionSummary(agent.sessionID) : null;
    return {
      ...agent,
      activeRuleCount,
      totalRuleCount: resolved.length,
      resolvedRules: resolved,
      isStreaming: Boolean(sess?.isStreaming),
      pendingInputCount: Number(sess?.pendingInputCount ?? 0),
      status: typeof sess?.status === "string" ? sess.status : undefined,
    };
  }

  // MARK: - Agents CRUD

  listAgents(): Record<string, unknown> {
    const sessions: Record<string, Record<string, unknown>> = {};
    for (const agent of this.agentsDoc.agents) {
      if (agent.sessionID) {
        const s = this.hooks.getAgentSessionSummary(agent.sessionID);
        if (s) sessions[agent.id] = s;
      }
    }
    return {
      revision: this.agentsDoc.revision,
      rulesRevision: this.rulesDoc.revision,
      agents: this.agentsDoc.agents.map((a) => this.enrichAgent(a)),
      sessions,
      availableMCPServers: this.hooks.availableMCPServers(),
    };
  }

  private activeGuardrailPresets(agent: HostSpecialistAgent): string[] {
    const resolved = this.resolveRulesFor(agent);
    const out: string[] = [];
    for (const r of resolved) {
      if (r.effectivelyActive !== true || r.kind !== "guardrail") continue;
      const spec = r.guardrailSpec as HostGuardrailSpec | null | undefined;
      if (spec?.preset && !out.includes(spec.preset)) out.push(spec.preset);
    }
    return out;
  }

  private syncSessionPolicy(agent: HostSpecialistAgent): Record<string, unknown> {
    const session = this.hooks.ensureAgentSession(agent, this.activeGuardrailPresets(agent));
    if (typeof session.id === "string" && agent.sessionID !== session.id) {
      agent.sessionID = session.id;
    }
    return session;
  }

  getAgentDetail(id: string): { status: number; body: Record<string, unknown> } {
    const agent = this.agentsDoc.agents.find((a) => a.id.toUpperCase() === id.toUpperCase());
    if (!agent) return { status: 404, body: { error: "Specialist Agent not found." } };
    const beforeSid = agent.sessionID;
    const session = this.syncSessionPolicy(agent);
    if (agent.sessionID !== beforeSid) this.saveAgents();
    const resolvedRules = this.resolveRulesFor(agent);
    const comms = this.agentsDoc.comms.filter((c) => c.toID === agent.id || c.fromID === agent.id).slice(0, 40);
    return {
      status: 200,
      body: {
        agent: this.enrichAgent(agent),
        resolvedRules,
        comms,
        spaces: this.hooks.getSpacesForIDs(agent.ownedSpaceIDs),
        tasks: this.hooks.getTasksForIDs(agent.ownedTaskIDs),
        session,
        availableMCPServers: this.hooks.availableMCPServers(),
        agentsRevision: this.agentsDoc.revision,
        rulesRevision: this.rulesDoc.revision,
      },
    };
  }

  createAgent(body: Record<string, unknown>): { status: number; body: Record<string, unknown> } {
    const name = cleanStr(body.name, 80);
    if (!name) return { status: 400, body: { error: "Provide a Specialist Agent name." } };
    const now = new Date().toISOString();
    const validRuleIDs = new Set(this.rulesDoc.rules.map((r) => r.id));
    const explicitLinks = cleanRuleLinks(body.sharedRuleLinks, validRuleIDs);
    // Auto-attach shared rules marked `autoAttachToNewAgents`.
    for (const rule of this.rulesDoc.rules) {
      if (rule.autoAttachToNewAgents && !explicitLinks.some((l) => l.ruleID === rule.id)) {
        explicitLinks.push({ ruleID: rule.id, paused: false });
      }
    }

    const agent: HostSpecialistAgent = {
      id: randomUUID().toUpperCase(),
      name,
      subtitle: cleanStr(body.subtitle, 140),
      icon: cleanStr(body.icon, 50) || "sparkles",
      accent: cleanAccent(body.accent),
      expertise: typeof body.expertise === "string" ? body.expertise.trim().slice(0, 4000) : "",
      sharedRuleLinks: explicitLinks,
      customRules: cleanCustomRules(body.customRules),
      allowedMCPServers: cleanStringArray(body.allowedMCPServers),
      ownedSpaceIDs: cleanStringArray(body.ownedSpaceIDs),
      ownedTaskIDs: cleanStringArray(body.ownedTaskIDs),
      collaborateWithAgents: body.collaborateWithAgents !== false,
      allowedCollaborators: cleanStringArray(body.allowedCollaborators),
      showInCantrip: body.showInCantrip !== false,
      canAccessCodingProjects: body.canAccessCodingProjects === true,
      modelTier: cleanStr(body.modelTier, 32) || "standard",
      privacyMode: body.privacyMode === "localOnly" ? "localOnly" : "cloudAllowed",
      notificationTarget: cleanNotificationTarget(body.notificationTarget),
      createdAt: now,
      updatedAt: now,
    };

    this.syncSessionPolicy(agent);
    this.agentsDoc.agents.push(agent);
    this.saveAgents();
    const det = this.getAgentDetail(agent.id);
    return { status: 201, body: det.body };
  }

  updateAgent(id: string, body: Record<string, unknown>): { status: number; body: Record<string, unknown> } {
    const agent = this.agentsDoc.agents.find((a) => a.id.toUpperCase() === id.toUpperCase());
    if (!agent) return { status: 404, body: { error: "Specialist Agent not found." } };
    const validRuleIDs = new Set(this.rulesDoc.rules.map((r) => r.id));

    if ("name" in body) {
      const nextName = cleanStr(body.name, 80);
      if (!nextName) return { status: 400, body: { error: "Agent name cannot be empty." } };
      agent.name = nextName;
    }
    if ("subtitle" in body) agent.subtitle = cleanStr(body.subtitle, 140);
    if ("icon" in body) agent.icon = cleanStr(body.icon, 50) || "sparkles";
    if ("accent" in body) agent.accent = cleanAccent(body.accent);
    if (typeof body.expertise === "string") agent.expertise = body.expertise.trim().slice(0, 4000);
    if ("sharedRuleLinks" in body) agent.sharedRuleLinks = cleanRuleLinks(body.sharedRuleLinks, validRuleIDs);
    if ("customRules" in body) agent.customRules = cleanCustomRules(body.customRules);
    if ("allowedMCPServers" in body) agent.allowedMCPServers = cleanStringArray(body.allowedMCPServers);
    if ("ownedSpaceIDs" in body) agent.ownedSpaceIDs = cleanStringArray(body.ownedSpaceIDs);
    if ("ownedTaskIDs" in body) agent.ownedTaskIDs = cleanStringArray(body.ownedTaskIDs);
    if (typeof body.collaborateWithAgents === "boolean") agent.collaborateWithAgents = body.collaborateWithAgents;
    if ("allowedCollaborators" in body) agent.allowedCollaborators = cleanStringArray(body.allowedCollaborators);
    if (typeof body.showInCantrip === "boolean") agent.showInCantrip = body.showInCantrip;
    if (typeof body.canAccessCodingProjects === "boolean") agent.canAccessCodingProjects = body.canAccessCodingProjects;
    if (typeof body.modelTier === "string" && body.modelTier.trim()) agent.modelTier = cleanStr(body.modelTier, 32);
    if (body.privacyMode === "localOnly" || body.privacyMode === "cloudAllowed") agent.privacyMode = body.privacyMode;
    if ("notificationTarget" in body) agent.notificationTarget = cleanNotificationTarget(body.notificationTarget);
    agent.updatedAt = new Date().toISOString();
    this.syncSessionPolicy(agent);
    this.saveAgents();
    return this.getAgentDetail(agent.id);
  }

  deleteAgent(id: string): { status: number; body: Record<string, unknown> } {
    const target = this.agentsDoc.agents.find((a) => a.id.toUpperCase() === id.toUpperCase());
    if (!target) return { status: 404, body: { error: "Specialist Agent not found." } };
    if (target.sessionID) this.hooks.disposeAgentSession(target.sessionID);
    this.agentsDoc.agents = this.agentsDoc.agents.filter((a) => a.id !== target.id);
    this.saveAgents();
    return { status: 200, body: { deleted: true, agentsRevision: this.agentsDoc.revision } };
  }

  promoteCustomRule(agentID: string, customRuleID: string, autoAttachToNewAgents = false): { status: number; body: Record<string, unknown> } {
    const agent = this.agentsDoc.agents.find((a) => a.id.toUpperCase() === agentID.toUpperCase());
    if (!agent) return { status: 404, body: { error: "Specialist Agent not found." } };
    const idx = agent.customRules.findIndex((r) => r.id.toUpperCase() === customRuleID.toUpperCase());
    if (idx < 0) return { status: 404, body: { error: "Custom rule not found." } };
    const [custom] = agent.customRules.splice(idx, 1);
    const now = new Date().toISOString();
    const shared: HostSharedRule = {
      id: randomUUID().toUpperCase(),
      title: custom.instruction.slice(0, 72),
      instruction: custom.instruction,
      kind: custom.kind,
      category: custom.category,
      enabled: custom.enabled,
      autoAttachToNewAgents: Boolean(autoAttachToNewAgents),
      guardrailSpec: custom.guardrailSpec ?? null,
      createdAt: now,
      updatedAt: now,
    };
    this.rulesDoc.rules.unshift(shared);
    agent.sharedRuleLinks.push({ ruleID: shared.id, paused: !custom.enabled });
    agent.updatedAt = now;
    this.saveRules();
    this.saveAgents();
    const det = this.getAgentDetail(agent.id);
    return {
      status: 200,
      body: {
        rule: this.enrichRule(shared),
        agent: det.body,
        rules: this.rulesDoc.rules.map((r) => this.enrichRule(r)),
        rulesRevision: this.rulesDoc.revision,
        agentsRevision: this.agentsDoc.revision,
      },
    };
  }

  /** Conversational AI Agent Creator draft builder (deterministic local synthesis so drafting works offline & instantly). */
  draftAgent(body: Record<string, unknown>): { status: number; body: Record<string, unknown> } {
    const prompt = typeof body.prompt === "string" ? body.prompt.trim() : "";
    if (!prompt) return { status: 400, body: { error: "Describe the Specialist Agent you want to create." } };
    const base = (body.currentDraft && typeof body.currentDraft === "object" ? body.currentDraft : {}) as Record<string, unknown>;
    const lower = prompt.toLowerCase();

    const isCoding = /\b(cod\w*|repo\w*|git|pr|security|review\w*|perf\w*|debug\w*|qa|test\w*|swift|typescript|rust)\b/.test(lower);
    const isFinance = /\b(financ\w*|budget\w*|spend\w*|expens\w*|bill\w*|money|tax\w*|invest\w*)\b/.test(lower);
    const isTravel = /\b(travel\w*|flight\w*|trip\w*|hotel\w*|itinerar\w*|vacation\w*|airport\w*|book\w*)\b/.test(lower);
    const isLocal = /\b(private|local only|localonly|offline|confidential)\b/.test(lower);

    const inferredName = cleanStr(base.name, 80) || (
      isFinance ? "Finance Coach"
        : isTravel ? "Travel Planner"
          : isCoding ? "Engineering Reviewer"
            : prompt.split(/[.!?\n]/)[0].split(/\s+/).slice(0, 4).join(" ").replace(/^[^A-Za-z0-9]+/, "") || "Specialist Agent"
    );
    const icon = cleanStr(base.icon, 50) || (isFinance ? "dollarsign.circle" : isTravel ? "airplane" : isCoding ? "wrench" : "sparkles");
    const accent = SAFE_HEX_RE.test(String(base.accent ?? ""))
      ? String(base.accent).toUpperCase()
      : isFinance ? "#34C759" : isTravel ? "#38BDF8" : isCoding ? "#A855F7" : "#4C9DFF";

    const existingRules = cleanCustomRules(base.customRules);
    const badges: string[] = [];
    if (isFinance && !existingRules.some((r) => r.guardrailSpec?.preset === "approvalBeforeSpending")) {
      existingRules.push({
        id: randomUUID().toUpperCase(),
        instruction: "Require explicit confirmation before any spending, transfer, or payment action.",
        kind: "guardrail",
        category: "finance",
        enabled: true,
        guardrailSpec: { preset: "approvalBeforeSpending", askEveryTime: true },
        origin: "draft",
      });
      badges.push("Added spending guardrail");
    }
    if (isTravel && !existingRules.some((r) => r.guardrailSpec?.preset === "approvalBeforeBooking")) {
      existingRules.push({
        id: randomUUID().toUpperCase(),
        instruction: "Require explicit approval before booking flights, hotels, or reservations.",
        kind: "guardrail",
        category: "travel",
        enabled: true,
        guardrailSpec: { preset: "approvalBeforeBooking", askEveryTime: true },
        origin: "draft",
      });
      badges.push("Added booking guardrail");
    }
    if (isCoding) badges.push("Coding workspace enabled");
    if (isLocal) badges.push("Local-only privacy mode");

    const draft = {
      name: inferredName,
      subtitle: cleanStr(base.subtitle, 140) || prompt.slice(0, 120),
      icon,
      accent,
      expertise: cleanStr(base.expertise, 4000) ? `${cleanStr(base.expertise, 3200)}\n${prompt}` : prompt,
      sharedRuleLinks: Array.isArray(base.sharedRuleLinks) ? base.sharedRuleLinks : [],
      customRules: existingRules,
      allowedMCPServers: cleanStringArray(base.allowedMCPServers),
      ownedSpaceIDs: cleanStringArray(base.ownedSpaceIDs),
      ownedTaskIDs: cleanStringArray(base.ownedTaskIDs),
      collaborateWithAgents: base.collaborateWithAgents !== false,
      allowedCollaborators: cleanStringArray(base.allowedCollaborators),
      showInCantrip: base.showInCantrip !== false,
      // Fail-closed coding firewall: never auto-grant coding repo access from prompt keywords alone.
      canAccessCodingProjects: base.canAccessCodingProjects === true,
      modelTier: cleanStr(base.modelTier, 32) || (isCoding ? "deep" : "standard"),
      privacyMode: isLocal ? "localOnly" : (base.privacyMode === "localOnly" ? "localOnly" : "cloudAllowed"),
      notificationTarget: cleanNotificationTarget(base.notificationTarget ?? (isCoding ? "cantrip" : "familiar")),
    };

    return {
      status: 200,
      body: {
        draft,
        assistantMessage: `Updated the draft for ${draft.name}. Review its expertise, rules, and permissions on the right, or refine it further before creating.`,
        badges,
        usedBackend: "Windows Local Builder",
      },
    };
  }

  // MARK: - Shared Rule Library CRUD

  private enrichRule(rule: HostSharedRule): Record<string, unknown> {
    const linked = this.agentsDoc.agents.filter((a) => a.sharedRuleLinks.some((l) => l.ruleID === rule.id));
    const paused = linked.filter((a) => a.sharedRuleLinks.some((l) => l.ruleID === rule.id && l.paused));
    return {
      ...rule,
      linkedAgentIDs: linked.map((a) => a.id),
      activeAgentCount: linked.length - paused.length,
      pausedAgentIDs: paused.map((a) => a.id),
    };
  }

  listRules(): Record<string, unknown> {
    return {
      revision: this.rulesDoc.revision,
      rules: this.rulesDoc.rules.map((r) => this.enrichRule(r)),
      totalAgents: this.agentsDoc.agents.length,
      agentsRevision: this.agentsDoc.revision,
    };
  }

  createRule(body: Record<string, unknown>): { status: number; body: Record<string, unknown> } {
    const instruction = typeof body.instruction === "string" ? body.instruction.trim().slice(0, 1200) : "";
    if (!instruction) return { status: 400, body: { error: "Provide rule instruction text." } };
    const now = new Date().toISOString();
    const rule: HostSharedRule = {
      id: randomUUID().toUpperCase(),
      title: cleanStr(body.title, 100) || instruction.slice(0, 72),
      instruction,
      kind: cleanKind(body.kind),
      category: cleanStr(body.category, 40) || "general",
      enabled: body.enabled !== false,
      autoAttachToNewAgents: body.autoAttachToNewAgents === true,
      guardrailSpec: body.guardrailSpec && typeof body.guardrailSpec === "object" ? (body.guardrailSpec as HostGuardrailSpec) : null,
      createdAt: now,
      updatedAt: now,
    };
    this.rulesDoc.rules.unshift(rule);
    if (Array.isArray(body.assignedAgentIDs)) {
      const assigned = new Set(body.assignedAgentIDs.map((x) => String(x).toUpperCase()));
      for (const agent of this.agentsDoc.agents) {
        if (assigned.has(agent.id.toUpperCase()) && !agent.sharedRuleLinks.some((l) => l.ruleID === rule.id)) {
          agent.sharedRuleLinks.push({ ruleID: rule.id, paused: false });
        }
      }
      this.saveAgents();
    }
    this.saveRules();
    return { status: 201, body: { ...this.listRules(), rule: this.enrichRule(rule) } };
  }

  updateRule(id: string, body: Record<string, unknown>): { status: number; body: Record<string, unknown> } {
    if (!UUID_RE.test(id)) return { status: 400, body: { error: "Invalid rule ID." } };
    const rule = this.rulesDoc.rules.find((r) => r.id.toUpperCase() === id.toUpperCase());
    if (!rule) return { status: 404, body: { error: "Shared rule not found." } };

    if (typeof body.title === "string" && body.title.trim()) rule.title = cleanStr(body.title, 100);
    if (typeof body.instruction === "string" && body.instruction.trim()) rule.instruction = body.instruction.trim().slice(0, 1200);
    if ("kind" in body) rule.kind = cleanKind(body.kind);
    if (typeof body.category === "string") rule.category = cleanStr(body.category, 40) || "general";
    if (typeof body.enabled === "boolean") rule.enabled = body.enabled;
    if (typeof body.autoAttachToNewAgents === "boolean") rule.autoAttachToNewAgents = body.autoAttachToNewAgents;
    if (body.clearGuardrailSpec === true) rule.guardrailSpec = null;
    else if (body.guardrailSpec && typeof body.guardrailSpec === "object") rule.guardrailSpec = body.guardrailSpec as HostGuardrailSpec;
    rule.updatedAt = new Date().toISOString();

    if (Array.isArray(body.assignedAgentIDs)) {
      const assigned = new Set(body.assignedAgentIDs.map((x) => String(x).toUpperCase()));
      for (const agent of this.agentsDoc.agents) {
        const has = agent.sharedRuleLinks.some((l) => l.ruleID === rule.id);
        const wants = assigned.has(agent.id.toUpperCase());
        if (wants && !has) agent.sharedRuleLinks.push({ ruleID: rule.id, paused: false });
        else if (!wants && has) agent.sharedRuleLinks = agent.sharedRuleLinks.filter((l) => l.ruleID !== rule.id);
      }
      this.saveAgents();
    }
    this.saveRules();
    for (const agent of this.agentsDoc.agents) {
      if (agent.sessionID) this.syncSessionPolicy(agent);
    }
    return { status: 200, body: { ...this.listRules(), rule: this.enrichRule(rule) } };
  }

  deleteRule(id: string): { status: number; body: Record<string, unknown> } {
    if (!UUID_RE.test(id)) return { status: 400, body: { error: "Invalid rule ID." } };
    const before = this.rulesDoc.rules.length;
    this.rulesDoc.rules = this.rulesDoc.rules.filter((r) => r.id.toUpperCase() !== id.toUpperCase());
    if (this.rulesDoc.rules.length === before) return { status: 404, body: { error: "Shared rule not found." } };
    let unlinked = 0;
    for (const agent of this.agentsDoc.agents) {
      const prev = agent.sharedRuleLinks.length;
      agent.sharedRuleLinks = agent.sharedRuleLinks.filter((l) => l.ruleID.toUpperCase() !== id.toUpperCase());
      if (agent.sharedRuleLinks.length !== prev) unlinked += 1;
    }
    if (unlinked > 0) this.saveAgents();
    this.saveRules();
    return { status: 200, body: { ...this.listRules(), deleted: true, unlinkedAgentCount: unlinked } };
  }

  polishRule(body: Record<string, unknown>): { status: number; body: Record<string, unknown> } {
    const raw = typeof body.instruction === "string" ? body.instruction.trim() : "";
    if (!raw) return { status: 400, body: { error: "Provide rule text to polish." } };
    const normalized = raw.replace(/\s+/g, " ").replace(/^[a-z]/, (c) => c.toUpperCase());
    const instruction = /[.!?]$/.test(normalized) ? normalized : `${normalized}.`;
    const lower = instruction.toLowerCase();
    const inferredKind: HostAgentRuleKind =
      body.kind === "guardrail" || /\b(never|block|forbid|deny|require approval|confirm before|no shell|read-only)\b/.test(lower)
        ? "guardrail"
        : "guidance";
    const category = cleanStr(body.category, 40) || (
      /\b(spend\w*|pay\w*|buy\w*|purchas\w*|budget\w*)\b/.test(lower) ? "finance"
        : /\b(book\w*|flight\w*|hotel\w*|reserv\w*)\b/.test(lower) ? "travel"
          : /\b(shell|git|cod\w*|push\w*|file\w*)\b/.test(lower) ? "engineering"
            : "general"
    );
    let guardrailSpec: HostGuardrailSpec | null = null;
    if (inferredKind === "guardrail") {
      if (/\b(spend\w*|pay\w*|buy\w*|purchas\w*)\b/.test(lower)) guardrailSpec = { preset: "approvalBeforeSpending", askEveryTime: true };
      else if (/\b(book\w*|flight\w*|hotel\w*|reserv\w*)\b/.test(lower)) guardrailSpec = { preset: "approvalBeforeBooking", askEveryTime: true };
      else if (/\b(messag\w*|email\w*|sms|post\w*)\b/.test(lower)) guardrailSpec = { preset: "approvalBeforeMessaging", askEveryTime: true };
      else if (/\bno shell\b/.test(lower)) guardrailSpec = { preset: "noShell" };
      else if (/\bread[- ]?only\b/.test(lower)) guardrailSpec = { preset: "readOnlyMCP" };
    }
    return {
      status: 200,
      body: {
        title: instruction.slice(0, 64).replace(/\.$/, ""),
        instruction,
        kind: inferredKind,
        category,
        guardrailSpec,
        summary: inferredKind === "guardrail" ? "Formatted as a deterministic policy guardrail." : "Formatted as clear standing guidance.",
        usedBackend: "Windows Local Polisher",
      },
    };
  }
}
