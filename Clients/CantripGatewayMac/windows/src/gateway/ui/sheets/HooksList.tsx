// Cantrip Hooks settings panel in Cantrip Gateway Settings > Tools & sign-ins.
// Displays master toggle, global & trusted repo hooks with per-hook toggles + Test button,
// hash-pinned pending repo trust approval cards, and recent fire history (pass/block/error + durationMs).
import type { JSX } from "preact";
import { useEffect, useRef, useState } from "preact/hooks";
import { Icon } from "../icons";
import { confirmDialog, FormRow, FormSection, Spinner } from "../kit";
import { errorText, isUnsupported } from "./sheetLogic";

export interface HookRowItem {
  hookID: string;
  name: string;
  description?: string | null;
  enabled: boolean;
  scope: "global" | "repo";
  repoPath?: string | null;
  repoName?: string | null;
  events: string[];
  action: string;
  onError: string;
  timeoutSeconds: number;
  async: boolean;
  summary: string;
}

export interface HookTrustedRepoItem {
  repoPath: string;
  approvedSHA256: string;
  hookCount: number;
  approvedAt: string;
  approvedBy: string;
}

export interface HookPendingTrustItem {
  repoPath: string;
  repoName: string;
  currentSHA256: string;
  previousSHA256?: string | null;
  hookIDs: string[];
  hookSummaries: string[];
  reason: string;
  discoveredAt: string;
}

export interface HookLogEntryItem {
  id: string;
  timestamp: string;
  hookID: string;
  hookName: string;
  scope: string;
  event: string;
  backend: string;
  project: string;
  tool?: string | null;
  outcome: string;
  reason?: string | null;
  durationMs: number;
}

export interface HookTestResultItem {
  hookID: string;
  hookName: string;
  event: string;
  matched: boolean;
  outcome: string;
  decision?: string | null;
  reason?: string | null;
  additionalContext?: string | null;
  updatedCommand?: string | null;
  durationMs: number;
}

export interface HooksSnapshot {
  revision: string;
  enabled: boolean;
  file: string;
  loadError?: string | null;
  hooks: HookRowItem[];
  trustedRepos: HookTrustedRepoItem[];
  pendingRepoTrusts: HookPendingTrustItem[];
  logs: HookLogEntryItem[];
  testResult?: HookTestResultItem | null;
}

export interface HooksTransport {
  load(): Promise<HooksSnapshot>;
  act(body: Record<string, unknown>): Promise<HooksSnapshot>;
}

export function HooksList(props: { transport: HooksTransport }): JSX.Element {
  const { transport } = props;
  const [snapshot, setSnapshot] = useState<HooksSnapshot | null>(null);
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);
  const alive = useRef(true);
  useEffect(() => () => { alive.current = false; }, []);

  async function load(): Promise<void> {
    try {
      const data = await transport.load();
      if (alive.current) { setSnapshot(data); setError(""); }
    } catch (failure) {
      if (alive.current) {
        setError(isUnsupported(failure)
          ? "Update and reopen Cantrip on the Mac to manage Cantrip Hooks."
          : errorText(failure));
      }
    }
  }

  useEffect(() => { void load(); }, []);

  async function act(body: Record<string, unknown>): Promise<void> {
    setBusy(true);
    try {
      const data = await transport.act(body);
      if (alive.current) { setSnapshot(data); setError(""); }
    } catch (failure) {
      if (alive.current) setError(errorText(failure));
    } finally {
      if (alive.current) setBusy(false);
    }
  }

  async function approveRepo(pending: HookPendingTrustItem): Promise<void> {
    const ok = await confirmDialog({
      title: `Trust repo hooks in ${pending.repoName}?`,
      confirm: `Trust SHA ${pending.currentSHA256.slice(0, 12)}`,
      message: `Approves .cantrip/hooks.json (${pending.hookIDs.join(", ")}). Any change to the file or its scripts invalidates trust.`,
    });
    if (ok) await act({ trustRepo: { repoPath: pending.repoPath, sha256: pending.currentSHA256 } });
  }

  async function revokeRepo(repo: HookTrustedRepoItem): Promise<void> {
    const name = repo.repoPath.split(/[/\\]/).pop() ?? repo.repoPath;
    const ok = await confirmDialog({
      title: `Revoke trust for ${name}?`,
      confirm: "Revoke Trust",
      destructive: true,
      message: "Future tool calls in this repository will fail closed for repo hooks until re-approved.",
    });
    if (ok) await act({ revokeRepo: { repoPath: repo.repoPath } });
  }

  async function clearHistory(): Promise<void> {
    const ok = await confirmDialog({
      title: "Clear hook history?",
      confirm: "Clear History",
      destructive: true,
      message: "Removes all logged hook executions from the paired Mac.",
    });
    if (ok) await act({ clearLogs: true });
  }

  function formatOutcome(raw: string): string {
    return raw === "skippedUntrusted" ? "UNTRUSTED" : raw.toUpperCase();
  }

  function outcomeIconName(raw: string): "checkmark.circle" | "exclamationmark.triangle" {
    return raw === "pass" || raw === "notify" || raw === "inject" || raw === "modify"
      ? "checkmark.circle"
      : "exclamationmark.triangle";
  }

  return (
    <>
      <FormSection
        header="Cantrip Hooks"
        footer="Host-owned hooks run across every backend after AgentPolicyGate hard rules. Repo .cantrip/hooks.json files fail closed until explicitly hash-approved."
      >
        {error ? (
          <FormRow>
            <span class="alert-text" role="alert">
              <Icon name="exclamationmark.triangle" size={14} />{error}
            </span>
          </FormRow>
        ) : null}
        {!snapshot && !error ? (
          <FormRow><Spinner size="small" /><span class="muted">Loading Cantrip Hooks…</span></FormRow>
        ) : null}
        {snapshot ? (
          <>
            <FormRow label="Enable Cantrip Hooks">
              <div class="row" style={{ gap: "8px" }}>
                <button type="button" class="btn plain be-button" disabled={busy} onClick={() => void act({ reload: true })}>Reload</button>
                <input
                  type="checkbox"
                  role="switch"
                  class="switch"
                  checked={snapshot.enabled}
                  disabled={busy}
                  aria-label="Enable Cantrip Hooks"
                  onChange={(e) => void act({ enabled: (e.target as HTMLInputElement).checked })}
                />
              </div>
            </FormRow>
            {snapshot.loadError ? (
              <FormRow>
                <span class="alert-text" role="alert">
                  <Icon name="exclamationmark.triangle" size={14} />{snapshot.loadError}
                </span>
              </FormRow>
            ) : null}
          </>
        ) : null}
      </FormSection>

      {snapshot && snapshot.pendingRepoTrusts.length > 0 ? (
        <FormSection header={`Pending Repo Trust (${snapshot.pendingRepoTrusts.length})`}>
          {snapshot.pendingRepoTrusts.map((pending) => (
            <FormRow key={pending.repoPath} class="mac-pending">
              <div class="col grow" style={{ gap: "4px" }}>
                <div class="row" style={{ gap: "6px" }}>
                  <Icon name="exclamationmark.triangle" size={14} />
                  <strong>{pending.repoName} ({pending.currentSHA256.slice(0, 12)})</strong>
                </div>
                <span class="caption muted">{pending.reason}</span>
                {pending.hookSummaries.length ? (
                  <span class="caption muted">{pending.hookSummaries.join(" · ")}</span>
                ) : null}
              </div>
              <button type="button" class="btn primary be-button" disabled={busy} onClick={() => void approveRepo(pending)}>Approve</button>
            </FormRow>
          ))}
        </FormSection>
      ) : null}

      {snapshot ? (
        <FormSection header={`Configured Hooks (${snapshot.hooks.length})`}>
          {snapshot.hooks.length === 0 ? (
            <FormRow><span class="muted">No hooks configured in {snapshot.file}.</span></FormRow>
          ) : snapshot.hooks.map((row) => (
            <FormRow key={`${row.scope}:${row.repoPath ?? ""}:${row.hookID}`}>
              <div class="col grow" style={{ gap: "2px" }}>
                <strong>{row.name}</strong>
                <span class="caption muted">
                  {row.scope === "global" ? "Global" : `Repo: ${row.repoName ?? ""}`} · {row.events.join(", ")} · {row.action} · {row.onError} · {row.timeoutSeconds}s
                </span>
                {row.description || row.summary ? (
                  <span class="caption muted">{row.description ?? row.summary}</span>
                ) : null}
              </div>
              <div class="row" style={{ gap: "8px" }}>
                <button
                  type="button"
                  class="btn plain be-button"
                  disabled={busy}
                  onClick={() => void act({
                    testHook: {
                      id: row.hookID,
                      event: row.events[0] ?? "PreToolUse",
                      ...(row.repoPath ? { workdir: row.repoPath } : {}),
                    },
                  })}
                >
                  Test
                </button>
                <input
                  type="checkbox"
                  role="switch"
                  class="switch"
                  checked={row.enabled}
                  disabled={busy}
                  aria-label={`Toggle ${row.name}`}
                  onChange={(e) => void act({
                    setHookEnabled: {
                      id: row.hookID,
                      enabled: (e.target as HTMLInputElement).checked,
                      ...(row.repoPath ? { repoPath: row.repoPath } : {}),
                    },
                  })}
                />
              </div>
            </FormRow>
          ))}
          {snapshot.testResult ? (
            <FormRow>
              <div class="col grow" style={{ gap: "2px" }}>
                <div class="row" style={{ gap: "6px" }}>
                  <Icon name={outcomeIconName(snapshot.testResult.outcome)} size={14} />
                  <strong>Last test: {snapshot.testResult.hookName} ({snapshot.testResult.event})</strong>
                </div>
                <span class="caption muted">
                  {formatOutcome(snapshot.testResult.outcome)} · {snapshot.testResult.durationMs}ms
                  {snapshot.testResult.reason ? ` — ${snapshot.testResult.reason}` : ""}
                </span>
              </div>
            </FormRow>
          ) : null}
        </FormSection>
      ) : null}

      {snapshot && snapshot.trustedRepos.length > 0 ? (
        <FormSection header={`Trusted Repositories (${snapshot.trustedRepos.length})`}>
          {snapshot.trustedRepos.map((repo) => (
            <FormRow key={`trusted:${repo.repoPath}`}>
              <div class="col grow" style={{ gap: "2px" }}>
                <span>{repo.repoPath.split(/[/\\]/).pop()}</span>
                <span class="caption muted">sha256: {repo.approvedSHA256.slice(0, 12)} · {repo.hookCount} hook(s)</span>
              </div>
              <button type="button" class="btn plain destructive be-button" disabled={busy} onClick={() => void revokeRepo(repo)}>Revoke</button>
            </FormRow>
          ))}
        </FormSection>
      ) : null}

      {snapshot ? (
        <FormSection header={`Recent Hook Activity (${snapshot.logs.length})`}>
          <FormRow label={snapshot.logs.length > 0 ? `Latest ${Math.min(snapshot.logs.length, 15)} runs` : "No runs yet"}>
            {snapshot.logs.length > 0 ? (
              <button type="button" class="btn plain destructive be-button" disabled={busy} onClick={() => void clearHistory()}>Clear</button>
            ) : null}
          </FormRow>
          {snapshot.logs.slice(0, 15).map((entry) => (
            <FormRow key={entry.id}>
              <div class="col grow" style={{ gap: "2px" }}>
                <div class="row" style={{ gap: "6px" }}>
                  <Icon name={outcomeIconName(entry.outcome)} size={14} />
                  <span>
                    <strong>[{formatOutcome(entry.outcome)}]</strong> {entry.hookName} · {entry.event} · {entry.backend} · {entry.durationMs}ms
                  </span>
                </div>
                {entry.reason ? <span class="caption muted">{entry.reason}</span> : null}
              </div>
            </FormRow>
          ))}
        </FormSection>
      ) : null}
    </>
  );
}
