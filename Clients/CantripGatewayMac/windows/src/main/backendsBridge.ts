// The Settings window's way to the Mac's backend status (GET/POST /api/v1/backends). Like the MCP bridge,
// it never gets the pairing token: the main process checks each request against the section's own
// actions, then sends it with the token. Responses carry install, sign-in, quota and CLI update state only.

export const BACKEND_IDS = ["copilot", "claude", "antigravity", "codex"] as const;
const ACTIONS = new Set(["check", "signIn", "submitSignInCode", "cancelSignIn", "update"]);

export interface BackendsBridgeRequest {
  method: "GET" | "POST";
  /** JSON for POST. */
  body?: string;
}

/** The request Settings may make, or an error saying what's wrong with it. */
export function backendsBridgeRequest(input: unknown): BackendsBridgeRequest | { error: string } {
  if (!input || typeof input !== "object") return { error: "Send a request." };
  const { method, body } = input as { method?: unknown; body?: unknown };
  if (method === "GET") return body === undefined ? { method: "GET" } : { error: "A status request has no body." };
  if (method !== "POST" || !body || typeof body !== "object" || Array.isArray(body)) {
    return { error: "Send GET, or POST with an action." };
  }
  const fields = body as Record<string, unknown>;
  const { action, id, method: way, code } = fields;
  if (typeof action !== "string" || !ACTIONS.has(action)) return { error: "Choose check, signIn, submitSignInCode, cancelSignIn or update." };
  const keys = Object.keys(fields).sort().join();
  const wanted = action === "submitSignInCode" ? "action,code,id" : action === "signIn" && way !== undefined ? "action,id,method" : "action,id";
  // Only "check" may leave out the backend (it checks them all).
  if (keys !== wanted && !(action === "check" && keys === "action")) return { error: "That request has fields it shouldn't." };
  if (keys !== "action" && !BACKEND_IDS.includes(id as (typeof BACKEND_IDS)[number])) {
    return { error: "Choose Copilot CLI, Claude Code, Antigravity or Codex." };
  }
  if (action === "submitSignInCode") {
    // The code only passes through: never logged or kept, and errors don't repeat it.
    if (typeof code !== "string" || code.length > 4096) return { error: "Paste the sign-in code." };
    return { method: "POST", body: JSON.stringify({ action, id, code }) };
  }
  if (way !== undefined) {
    if (way !== "code" && way !== "terminal") return { error: "Sign in with a code or with Terminal." };
    return { method: "POST", body: JSON.stringify({ action, id, method: way }) };
  }
  return { method: "POST", body: JSON.stringify(action === "check" && id === undefined ? { action } : { action, id }) };
}
