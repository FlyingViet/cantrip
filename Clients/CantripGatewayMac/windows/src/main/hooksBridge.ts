// The Settings window's validated bridge to GET/POST /api/v1/hooks on the paired Mac.
// The pairing token stays in the main process; only allowlisted hook management payloads pass.

export interface HooksBridgeRequest {
  method: "GET" | "POST";
  body?: string;
}

const VALID_EVENTS = new Set([
  "TurnStart", "PreToolUse", "PostToolUse", "Stop", "PreMerge", "OnApproval", "OnDone", "OnFailure",
]);

export function hooksBridgeRequest(input: unknown): HooksBridgeRequest | { error: string } {
  if (!input || typeof input !== "object") return { error: "Send a request." };
  const { method, body } = input as { method?: unknown; body?: unknown };
  if (method === "GET") {
    return body === undefined ? { method: "GET" } : { error: "A hooks list request has no body." };
  }
  if (method !== "POST" || !body || typeof body !== "object" || Array.isArray(body)) {
    return { error: "Send GET, or POST with a hooks action." };
  }
  const fields = body as Record<string, unknown>;
  const keys = Object.keys(fields);
  if (keys.length !== 1) return { error: "Send one hooks action at a time." };
  const key = keys[0];

  if (key === "enabled") {
    if (typeof fields.enabled !== "boolean") return { error: "enabled must be a boolean." };
    return { method: "POST", body: JSON.stringify({ enabled: fields.enabled }) };
  }
  if (key === "clearLogs" || key === "reload") {
    if (fields[key] !== true) return { error: `${key} must be true.` };
    return { method: "POST", body: JSON.stringify({ [key]: true }) };
  }
  if (key === "setHookEnabled") {
    const t = fields.setHookEnabled as Record<string, unknown> | null;
    if (!t || typeof t !== "object" || Array.isArray(t)) return { error: "Invalid setHookEnabled payload." };
    if (typeof t.id !== "string" || !t.id || t.id.length > 64) return { error: "Provide a valid hook id." };
    if (typeof t.enabled !== "boolean") return { error: "enabled must be a boolean." };
    const clean: Record<string, unknown> = { id: t.id, enabled: t.enabled };
    if (t.repoPath !== undefined && t.repoPath !== null) {
      if (typeof t.repoPath !== "string" || t.repoPath.length > 512) return { error: "Invalid repoPath." };
      clean.repoPath = t.repoPath;
    }
    return { method: "POST", body: JSON.stringify({ setHookEnabled: clean }) };
  }
  if (key === "trustRepo") {
    const t = fields.trustRepo as Record<string, unknown> | null;
    if (!t || typeof t !== "object" || Array.isArray(t)) return { error: "Invalid trustRepo payload." };
    if (typeof t.repoPath !== "string" || !t.repoPath || t.repoPath.length > 512) return { error: "Provide repoPath." };
    if (typeof t.sha256 !== "string" || !/^[a-f0-9]{64}$/i.test(t.sha256)) {
      return { error: "Provide the 64-character SHA-256 fingerprint to approve." };
    }
    return { method: "POST", body: JSON.stringify({ trustRepo: { repoPath: t.repoPath, sha256: t.sha256 } }) };
  }
  if (key === "revokeRepo") {
    const t = fields.revokeRepo as Record<string, unknown> | null;
    if (!t || typeof t !== "object" || Array.isArray(t)) return { error: "Invalid revokeRepo payload." };
    if (typeof t.repoPath !== "string" || !t.repoPath || t.repoPath.length > 512) return { error: "Provide repoPath." };
    return { method: "POST", body: JSON.stringify({ revokeRepo: { repoPath: t.repoPath } }) };
  }
  if (key === "testHook") {
    const t = fields.testHook as Record<string, unknown> | null;
    if (!t || typeof t !== "object" || Array.isArray(t)) return { error: "Invalid testHook payload." };
    if (typeof t.id !== "string" || !t.id || t.id.length > 64) return { error: "Provide a valid hook id." };
    const clean: Record<string, unknown> = { id: t.id };
    if (t.event !== undefined) {
      if (typeof t.event !== "string" || !VALID_EVENTS.has(t.event)) return { error: "Invalid hook event." };
      clean.event = t.event;
    }
    if (t.workdir !== undefined && t.workdir !== null) {
      if (typeof t.workdir !== "string" || t.workdir.length > 512) return { error: "Invalid workdir." };
      clean.workdir = t.workdir;
    }
    if (t.command !== undefined && t.command !== null) {
      if (typeof t.command !== "string" || t.command.length > 1000) return { error: "Invalid command." };
      clean.command = t.command;
    }
    return { method: "POST", body: JSON.stringify({ testHook: clean }) };
  }
  return { error: `Settings can't send hooks action '${key}'.` };
}
