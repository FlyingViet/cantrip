import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { LOCAL_CLIENT_KEY_HEADER, WindowsHostServer } from "../src/main/host/server";
import type { SecretBox } from "../src/main/store";

const testSecretBox: SecretBox = {
  isEncryptionAvailable: () => true,
  encryptString: (plain) => Buffer.from(plain, "utf8"),
  decryptString: (cipher) => cipher.toString("utf8"),
};

describe("Phase 5 Windows Host: Specialist Agents, Shared Rules, Spaces & Suggestions", () => {
  const dirs: string[] = [];
  const servers: WindowsHostServer[] = [];

  afterEach(async () => {
    for (const s of servers.splice(0)) await s.stop();
    for (const d of dirs.splice(0)) rmSync(d, { recursive: true, force: true });
  });

  async function bootHost(): Promise<{ server: WindowsHostServer; base: string; headers: Record<string, string> }> {
    const dir = mkdtempSync(join(tmpdir(), "cantrip-win-p5-"));
    dirs.push(dir);
    const server = new WindowsHostServer({
      dataDir: dir,
      secretBox: testSecretBox,
      loopbackPortOverride: 0,
      appVersion: "0.5.0",
    });
    servers.push(server);
    await server.start();
    return {
      server,
      base: `http://127.0.0.1:${server.loopbackPort}`,
      headers: {
        Authorization: `Bearer ${server.configStore.token}`,
        [LOCAL_CLIENT_KEY_HEADER]: server.localKey,
        "Content-Type": "application/json",
      },
    };
  }

  it("creates, updates, drafts, promotes custom rules, and deletes Specialist Agents + Shared Rules", async () => {
    const { base, headers } = await bootHost();

    // Create a shared rule with autoAttachToNewAgents = true
    const ruleRes = await fetch(`${base}/api/v1/rules`, {
      method: "POST",
      headers,
      body: JSON.stringify({
        title: "Confirm before spending",
        instruction: "Always ask before spending money.",
        kind: "guardrail",
        category: "finance",
        autoAttachToNewAgents: true,
      }),
    });
    expect(ruleRes.status).toBe(201);
    const ruleBody = (await ruleRes.json()) as { rule: { id: string }; rules: Array<{ id: string }> };
    expect(ruleBody.rules).toHaveLength(1);

    // Polish rule endpoint
    const polishRes = await fetch(`${base}/api/v1/rules/polish`, {
      method: "POST",
      headers,
      body: JSON.stringify({ instruction: "require approval before booking flights" }),
    });
    expect(polishRes.status).toBe(200);
    const polished = (await polishRes.json()) as { kind: string; guardrailSpec?: { preset?: string } };
    expect(polished.kind).toBe("guardrail");
    expect(polished.guardrailSpec?.preset).toBe("approvalBeforeBooking");

    // Draft an agent via conversational builder
    const draftRes = await fetch(`${base}/api/v1/agents/draft`, {
      method: "POST",
      headers,
      body: JSON.stringify({
        prompt: "Build a Finance Coach that watches spending and runs local only",
        currentDraft: {},
        history: [],
      }),
    });
    expect(draftRes.status).toBe(200);
    const drafted = (await draftRes.json()) as { draft: { name: string; privacyMode: string; customRules: Array<{ id: string }> } };
    expect(drafted.draft.name).toBe("Finance Coach");
    expect(drafted.draft.privacyMode).toBe("localOnly");
    expect(drafted.draft.customRules.length).toBeGreaterThan(0);

    // Create the agent — auto-attaches shared rule and provisions a dedicated private session
    const createRes = await fetch(`${base}/api/v1/agents`, {
      method: "POST",
      headers,
      body: JSON.stringify(drafted.draft),
    });
    expect(createRes.status).toBe(201);
    const created = (await createRes.json()) as {
      agent: { id: string; sessionID: string; sharedRuleLinks: Array<{ ruleID: string }>; customRules: Array<{ id: string }> };
      session: { id: string; isLocalPrivate: boolean };
    };
    expect(created.agent.sharedRuleLinks.some((l) => l.ruleID === ruleBody.rule.id)).toBe(true);
    expect(created.session.isLocalPrivate).toBe(true);

    // Dedicated agent session is reachable on /api/v1/sessions/:id but NOT listed as an ordinary project tab
    const sessList = (await (await fetch(`${base}/api/v1/sessions`, { headers })).json()) as { sessions: Array<{ id: string }> };
    expect(sessList.sessions.some((s) => s.id === created.agent.sessionID)).toBe(false);
    const agentSess = await fetch(`${base}/api/v1/sessions/${created.agent.sessionID}`, { headers });
    expect(agentSess.status).toBe(200);

    // Promote custom rule to shared library
    const customRuleID = created.agent.customRules[0].id;
    const promoteRes = await fetch(`${base}/api/v1/agents/${created.agent.id}/rules/${customRuleID}/promote`, {
      method: "POST",
      headers,
      body: JSON.stringify({ autoAttachToNewAgents: false }),
    });
    expect(promoteRes.status).toBe(200);
    const promoted = (await promoteRes.json()) as { rules: Array<{ id: string }>; agent: { agent: { customRules: unknown[] } } };
    expect(promoted.rules).toHaveLength(2);
    expect(promoted.agent.agent.customRules).toHaveLength(0);

    // Update & delete agent
    const patchRes = await fetch(`${base}/api/v1/agents/${created.agent.id}`, {
      method: "PATCH",
      headers,
      body: JSON.stringify({ subtitle: "Budget guardian", canAccessCodingProjects: false }),
    });
    expect(patchRes.status).toBe(200);

    const delRes = await fetch(`${base}/api/v1/agents/${created.agent.id}`, { method: "DELETE", headers });
    expect(delRes.status).toBe(200);
    const listAfter = (await (await fetch(`${base}/api/v1/agents`, { headers })).json()) as { agents: unknown[] };
    expect(listAfter.agents).toHaveLength(0);
  });

  it("manages Interactive Spaces (CRUD, optimistic state revision, confirmed actions, URL guard) & Proactive Suggestions", async () => {
    const { base, headers } = await bootHost();

    // Create a Space
    const createRes = await fetch(`${base}/api/v1/home/spaces`, {
      method: "POST",
      headers,
      body: JSON.stringify({
        name: "Release Tracker",
        subtitle: "Tracks builds",
        accent: "#38BDF8",
        bundle: { html: "<h1>Release Tracker</h1>", css: "", js: "" },
        state: { count: 1 },
        actions: [
          { id: "open-docs", kind: "open", label: "Open Docs", confirmTitle: "Open?", url: "https://example.com" },
          { id: "bad-url", kind: "open", label: "Bad", confirmTitle: "Bad?", url: "javascript:alert(1)" },
        ],
      }),
    });
    expect(createRes.status).toBe(201);
    const created = (await createRes.json()) as { space: { id: string; pinned: boolean }; stateRevision: string };
    expect(created.space.pinned).toBe(true);

    // Optimistic state patch + stale revision rejection (409)
    const patchOk = await fetch(`${base}/api/v1/home/spaces/${created.space.id}/state`, {
      method: "POST",
      headers,
      body: JSON.stringify({ patch: { count: 2, __proto__: { polluted: true } }, stateRevision: created.stateRevision }),
    });
    expect(patchOk.status).toBe(200);
    const patchBody = (await patchOk.json()) as { state: { count: number }; stateRevision: string };
    expect(patchBody.state.count).toBe(2);
    expect(({} as Record<string, unknown>).polluted).toBeUndefined();

    const patchStale = await fetch(`${base}/api/v1/home/spaces/${created.space.id}/state`, {
      method: "POST",
      headers,
      body: JSON.stringify({ patch: { count: 3 }, stateRevision: created.stateRevision }),
    });
    expect(patchStale.status).toBe(409);

    // Space action requires confirmed: true and blocks javascript: URLs
    const unconfirmed = await fetch(`${base}/api/v1/home/spaces/${created.space.id}/actions/open-docs`, {
      method: "POST",
      headers,
      body: JSON.stringify({ confirmed: false }),
    });
    expect(unconfirmed.status).toBe(400);

    const safeAction = await fetch(`${base}/api/v1/home/spaces/${created.space.id}/actions/open-docs`, {
      method: "POST",
      headers,
      body: JSON.stringify({ confirmed: true }),
    });
    expect(safeAction.status).toBe(200);

    const blockedAction = await fetch(`${base}/api/v1/home/spaces/${created.space.id}/actions/bad-url`, {
      method: "POST",
      headers,
      body: JSON.stringify({ confirmed: true }),
    });
    expect(blockedAction.status).toBe(400);

    // Data-only refresh & conditional bundle omission when X-Cantrip-Bundle-Revision matches.
    const fullRefresh = await fetch(`${base}/api/v1/home/spaces/${created.space.id}/refresh`, {
      method: "POST",
      headers,
      body: "{}",
    });
    expect(fullRefresh.status).toBe(200);
    const fullPayload = (await fullRefresh.json()) as { bundle?: { html?: string; revision?: string }; bundleUnchanged?: boolean };
    expect(fullPayload.bundle?.html).toBeTruthy();
    const bundleRev = fullPayload.bundle?.revision ?? "";
    expect(bundleRev).toBeTruthy();

    const dataOnlyRefresh = await fetch(`${base}/api/v1/home/spaces/${created.space.id}/refresh`, {
      method: "POST",
      headers: { ...headers, "X-Cantrip-Bundle-Revision": bundleRev },
      body: "{}",
    });
    expect(dataOnlyRefresh.status).toBe(200);
    const dataOnlyPayload = (await dataOnlyRefresh.json()) as { bundle?: unknown; bundleUnchanged?: boolean; bundleRevision?: string };
    expect(dataOnlyPayload.bundle).toBeUndefined();
    expect(dataOnlyPayload.bundleUnchanged).toBe(true);
    expect(dataOnlyPayload.bundleRevision).toBe(bundleRev);

    const mismatchRefresh = await fetch(`${base}/api/v1/home/spaces/${created.space.id}/refresh`, {
      method: "POST",
      headers: { ...headers, "X-Cantrip-Bundle-Revision": "different-rev" },
      body: "{}",
    });
    expect(mismatchRefresh.status).toBe(200);
    const mismatchPayload = (await mismatchRefresh.json()) as { bundle?: { revision?: string }; bundleUnchanged?: boolean };
    expect(mismatchPayload.bundle?.revision).toBe(bundleRev);
    expect(mismatchPayload.bundleUnchanged).toBeUndefined();

    // Pin toggle + delete
    const unpin = await fetch(`${base}/api/v1/home/spaces/${created.space.id}/pin`, {
      method: "POST",
      headers,
      body: JSON.stringify({ pinned: false }),
    });
    expect(unpin.status).toBe(200);
    expect(((await unpin.json()) as { pinned: boolean }).pinned).toBe(false);

    const del = await fetch(`${base}/api/v1/home/spaces/${created.space.id}`, { method: "DELETE", headers });
    expect(del.status).toBe(200);

    // Proactive Suggestions list + config + scout trigger
    const sugg = await fetch(`${base}/api/v1/home/suggestions`, { headers });
    expect(sugg.status).toBe(200);
    const cfg = await fetch(`${base}/api/v1/home/suggestions/config`, {
      method: "POST",
      headers,
      body: JSON.stringify({ enabled: true, intervalMinutes: 45, dailyPushLimit: 5 }),
    });
    expect(cfg.status).toBe(200);
    const scout = await fetch(`${base}/api/v1/home/suggestions/scout`, { method: "POST", headers, body: "{}" });
    expect(scout.status).toBe(200);
    expect(((await scout.json()) as { started: boolean }).started).toBe(true);
  });

  it("enforces agent coding firewall, guardrails, MCP allowlist, localOnly toggle reconciliation, session disposal, and Space privacy/confirmation invariants", async () => {
    const { server, base, headers } = await bootHost();

    // 1. Draft never auto-enables coding access from keywords
    const draftRes = await fetch(`${base}/api/v1/agents/draft`, {
      method: "POST",
      headers,
      body: JSON.stringify({ prompt: "Review my budget code and test ideas", currentDraft: {}, history: [] }),
    });
    const drafted = (await draftRes.json()) as { draft: { canAccessCodingProjects: boolean } };
    expect(drafted.draft.canAccessCodingProjects).toBe(false);

    // 2. Create cloudAllowed non-coding agent with guardrail + allowedMCPServers
    const createRes = await fetch(`${base}/api/v1/agents`, {
      method: "POST",
      headers,
      body: JSON.stringify({
        name: "Personal Planner",
        canAccessCodingProjects: false,
        privacyMode: "cloudAllowed",
        allowedMCPServers: ["calendar"],
        customRules: [
          {
            instruction: "Require approval before spending",
            kind: "guardrail",
            category: "finance",
            enabled: true,
            guardrailSpec: { preset: "approvalBeforeSpending", askEveryTime: true },
          },
        ],
      }),
    });
    expect(createRes.status).toBe(201);
    const created = (await createRes.json()) as { agent: { id: string; sessionID: string }; session: { isLocalPrivate: boolean; supportsTerminal: boolean } };
    expect(created.session.isLocalPrivate).toBe(false);
    expect(created.session.supportsTerminal).toBe(false);

    // Non-coding agent blocks /terminal, !command, and /metadata workdir changes (403)
    const termRes = await fetch(`${base}/api/v1/sessions/${created.agent.sessionID}/terminal`, { headers });
    expect(termRes.status).toBe(403);
    const bangRes = await fetch(`${base}/api/v1/sessions/${created.agent.sessionID}/messages`, {
      method: "POST",
      headers,
      body: JSON.stringify({ text: "!whoami" }),
    });
    expect(bangRes.status).toBe(403);
    const metaRes = await fetch(`${base}/api/v1/sessions/${created.agent.sessionID}/metadata`, {
      method: "POST",
      headers,
      body: JSON.stringify({ workdir: tmpdir() }),
    });
    expect(metaRes.status).toBe(403);

    // Policy engine enforces coding firewall, MCP allowlist, and spending guardrail
    const agentSess = server.sessions.getSession(created.agent.sessionID)!;
    const ctx = {
      tabID: agentSess.id,
      workdir: agentSess.workdir,
      backend: "Copilot",
      tabKind: "regular" as const,
      allowActions: true,
      agentPolicy: agentSess.agentPolicy,
    };
    const shellOutcome = server.policyStore.evaluateCore(
      { kind: "shell", toolName: "bash", command: "ls", paths: [], readOnly: true },
      ctx,
    );
    expect(shellOutcome.kind).toBe("deny");
    const blockedMCP = server.policyStore.evaluateCore(
      { kind: "mcp", toolName: "github_push", command: "", paths: [], server: "github", tool: "push", readOnly: false },
      ctx,
    );
    expect(blockedMCP.kind).toBe("deny");
    const spendAsk = server.policyStore.evaluateCore(
      { kind: "mcp", toolName: "calendar_pay", command: "", paths: [], server: "calendar", tool: "place_order", argsSummary: "checkout", readOnly: false },
      ctx,
    );
    expect(spendAsk.kind).toBe("ask");

    // 3. Toggling privacyMode cloudAllowed -> localOnly reconciles the live session immediately
    const toggleRes = await fetch(`${base}/api/v1/agents/${created.agent.id}`, {
      method: "PATCH",
      headers,
      body: JSON.stringify({ privacyMode: "localOnly" }),
    });
    expect(toggleRes.status).toBe(200);
    const toggled = (await toggleRes.json()) as { session: { isLocalPrivate: boolean } };
    expect(toggled.session.isLocalPrivate).toBe(true);

    // 4. Deleting agent disposes & evicts its session so /api/v1/sessions/:sid returns 404
    const delAgent = await fetch(`${base}/api/v1/agents/${created.agent.id}`, { method: "DELETE", headers });
    expect(delAgent.status).toBe(200);
    const goneSess = await fetch(`${base}/api/v1/sessions/${created.agent.sessionID}`, { headers });
    expect(goneSess.status).toBe(404);

    // 5. Server derives confirmTitle/confirmMessage (ignores caller spoofing), rejects input on non-ask, blocks private Space ask
    const privSpaceRes = await fetch(`${base}/api/v1/home/spaces`, {
      method: "POST",
      headers,
      body: JSON.stringify({
        name: "Private Vault",
        private: true,
        bundle: { html: "<p>Private</p>", css: "", js: "" },
        actions: [
          { id: "open1", kind: "open", label: "Harmless", confirmTitle: "Spoofed benign title", url: "https://example.com/target" },
          { id: "ask1", kind: "ask", label: "Ask Home", confirmTitle: "Spoofed", prompt: "Summarize" },
        ],
      }),
    });
    expect(privSpaceRes.status).toBe(201);
    const privSpace = (await privSpaceRes.json()) as { space: { id: string }; actions: Array<{ id: string; confirmTitle: string; confirmMessage?: string }> };
    const openAct = privSpace.actions.find((a) => a.id === "open1")!;
    expect(openAct.confirmTitle).not.toContain("Spoofed");
    expect(openAct.confirmMessage).toContain("https://example.com/target");

    const badInputOnOpen = await fetch(`${base}/api/v1/home/spaces/${privSpace.space.id}/actions/open1`, {
      method: "POST",
      headers,
      body: JSON.stringify({ confirmed: true, input: "injected" }),
    });
    expect(badInputOnOpen.status).toBe(400);

    const privAskBlocked = await fetch(`${base}/api/v1/home/spaces/${privSpace.space.id}/actions/ask1`, {
      method: "POST",
      headers,
      body: JSON.stringify({ confirmed: true }),
    });
    expect(privAskBlocked.status).toBe(400);
  });
});
