import { describe, expect, it } from "vitest";
import { hooksBridgeRequest } from "../src/main/hooksBridge";

describe("hooksBridgeRequest", () => {
  it("accepts GET and allowlisted POST actions", () => {
    expect(hooksBridgeRequest({ method: "GET" })).toEqual({ method: "GET" });
    expect(hooksBridgeRequest({ method: "POST", body: { enabled: false } })).toEqual({
      method: "POST",
      body: JSON.stringify({ enabled: false }),
    });
    expect(
      hooksBridgeRequest({ method: "POST", body: { setHookEnabled: { id: "gate-1", enabled: true } } }),
    ).toEqual({ method: "POST", body: JSON.stringify({ setHookEnabled: { id: "gate-1", enabled: true } }) });
    const sha = "a".repeat(64);
    expect(
      hooksBridgeRequest({ method: "POST", body: { trustRepo: { repoPath: "/tmp/repo", sha256: sha } } }),
    ).toEqual({ method: "POST", body: JSON.stringify({ trustRepo: { repoPath: "/tmp/repo", sha256: sha } }) });
    expect(
      hooksBridgeRequest({ method: "POST", body: { testHook: { id: "gate-1", event: "PreToolUse" } } }),
    ).toEqual({ method: "POST", body: JSON.stringify({ testHook: { id: "gate-1", event: "PreToolUse" } }) });
    expect(hooksBridgeRequest({ method: "POST", body: { clearLogs: true } })).toEqual({
      method: "POST",
      body: JSON.stringify({ clearLogs: true }),
    });
  });

  it("rejects unknown actions, bad SHA-256, and extra fields", () => {
    expect("error" in hooksBridgeRequest({ method: "GET", body: {} })).toBe(true);
    expect("error" in hooksBridgeRequest({ method: "POST", body: { enabled: true, reload: true } })).toBe(true);
    expect("error" in hooksBridgeRequest({ method: "POST", body: { trustRepo: { repoPath: "/tmp/repo", sha256: "short" } } })).toBe(true);
    expect("error" in hooksBridgeRequest({ method: "POST", body: { testHook: { id: "gate-1", event: "InvalidEvent" } } })).toBe(true);
    expect("error" in hooksBridgeRequest({ method: "POST", body: { arbitrary: 1 } })).toBe(true);
  });
});
