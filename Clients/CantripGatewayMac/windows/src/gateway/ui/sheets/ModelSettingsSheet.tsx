// Model Settings (CantripSessionSettingsView, CantripPrivateLocalSettings.swift): a tab's backend, model, effort
// and context window (CantripModelSettingsView, CantripModelSettings.swift), or the saved Private Local
// tab's self-hosted server (CantripPrivateLocalSettingsView). Saves check the revision first and are
// never retried: a lost reply may still have reached the Mac.
import { Fragment, type JSX } from "preact";
import { batch, computed, signal, useSignal } from "@preact/signals";
import { useEffect, useId, useRef, useState } from "preact/hooks";
import { api, pathComponent } from "../../api/client";
import type {
  ModelSelection, ModelSettingsSnapshot, PrivateLocalConfiguration, PrivateLocalModelsResponse, PrivateLocalSettingsSnapshot,
  PrivateLocalToolServer, PrivateLocalToolsResponse,
  RemoteSessionSummary, SandboxSelfTestReport, TabSandboxSnapshot, UsageFallbackRequest, UsageFallbackSnapshot,
} from "../../api/types";
import * as remote from "../../state/remote";
import { FormRow, FormSection, Sheet, Spinner } from "../kit";
import { Loading, StatusLabel, Warning, findSession, sleep, useAlive } from "./common";
import {
  DEFAULT_PRIVATE_CONFIGURATION, MAC_BACKEND, MODEL_REFRESH_POLLS, PRIVATE_LOCAL_APIS, capitalized, contextLabel, errorText, isUnsupported,
  modelInfo, modelLabel, modelSettingsQuery, modelSettingsSave, modelValidationError, parseContextTokens, pickerChoices, privateModelChoices,
  privateModelsQuery, privateServerFooter, privateToolDetail, privateToolServerUsable, privateToolsUse, privateToolsWithServer,
  privateURLField, PRIVATE_TOOLS_FOOTER, selectModel, tabBackendChoices, tabBackendName, tabBackendNote,
  tabBackendValue, tokenLabel,
  usageFallbackAdd, usageFallbackAddable, usageFallbackEfforts, usageFallbackEntries, usageFallbackLabel, usageFallbackLimitNote,
  usageFallbackLimits, usageFallbackModelChange, usageFallbackModelOptions, usageFallbackMove, usageFallbackPerModel,
  usageFallbackRemove, usageFallbackStatus, writeFailure,
} from "./sheetLogic";

export function ModelSettingsSheet(props: { sessionID: string; onClose: () => void }): JSX.Element | null {
  return <SessionSettings key={props.sessionID} sessionID={props.sessionID} onClose={props.onClose} />;
}

function SessionSettings(props: { sessionID: string; onClose: () => void }): JSX.Element {
  // Like the Mac, the sheet keeps the session it opened for.
  const [session] = useState(() => findSession(props.sessionID));
  if (!session) {
    return (
      <Sheet title="Model Settings" onClose={props.onClose} width={420} fit
        footer={<button type="button" class="btn primary" onClick={props.onClose}>Done</button>}>
        <Warning>This tab is no longer on the Mac.</Warning>
      </Sheet>
    );
  }
  return session.isLocalPrivate
    ? <PrivateLocalSettings session={session} onClose={props.onClose} />
    : <ModelSettings session={session} onClose={props.onClose} />;
}

interface Choice { value: string; label: string; disabled?: boolean }

function Picker(props: { label: string; value: string; choices: Choice[]; disabled: boolean; onChange: (value: string) => void }): JSX.Element {
  const id = useId();
  return (
    <FormRow label={<label for={id}>{props.label}</label>}>
      <select id={id} class="select" value={props.value} disabled={props.disabled}
        onChange={(event) => props.onChange(event.currentTarget.value)}>
        {props.choices.map((choice) => (
          <option key={choice.value} value={choice.value} disabled={choice.disabled} selected={choice.value === props.value}>
            {choice.label}
          </option>
        ))}
      </select>
    </FormRow>
  );
}

// MARK: Model settings

/** The sheet's draft and requests, kept out of the view so the flow runs without a page. The draft may show another
 * backend's settings (`?backend=`, saving nothing); Save still checks the revision loaded with the tab's own. */
export function modelSettingsState(session: RemoteSessionSummary) {
  const path = `/api/v1/sessions/${pathComponent(session.id)}/model-settings`;
  /** The tab's settings as loaded: the revision and backend Save checks against. */
  const saved = signal<ModelSettingsSnapshot | null>(null);
  /** The draft backend's settings: its models, defaults and why they can't change. */
  const settings = signal<ModelSettingsSnapshot | null>(null);
  /** The Backend picker: `MAC_BACKEND` or a backend's id. */
  const backend = signal(MAC_BACKEND);
  const selection = signal<ModelSelection>({ model: "", effort: "", contextTier: "" });
  const usesDefaults = signal(true);
  const loading = signal(false);
  /** Reading another backend's settings; the Backend picker stays enabled to pick again. */
  const switching = signal(false);
  const saving = signal(false);
  const error = signal<string | null>(null);
  let open = true;
  /** Each load and backend switch takes the next number, so replies to older ones land nowhere. */
  let generation = 0;
  /** The picker value `settings` belong to, to go back to when a switch fails. */
  let settled = MAC_BACKEND;

  const backendChanged = computed(() => saved.value !== null && backend.value !== tabBackendValue(saved.value));
  const validation = computed(() => {
    const current = settings.value;
    return usesDefaults.value || !current || current.unavailableReason ? null : modelValidationError(current, selection.value);
  });
  const canSave = computed(() => {
    const current = settings.value;
    if (!current || !saved.value || loading.value || switching.value || saving.value || remote.isMutating.value) return false;
    // A backend whose models can't be chosen here is still saved as the tab's backend, without a model.
    if (current.unavailableReason && !backendChanged.value) return false;
    return !(backendChanged.value && current.backendUnavailableReason) && !validation.value;
  });

  /** The tab's settings, or the ones it would have on `asked` (null = its own backend). */
  const fetchSettings = async (asked: string | null = null, refreshModels = false): Promise<ModelSettingsSnapshot> => {
    try {
      return await api<ModelSettingsSnapshot>(path + modelSettingsQuery(asked, refreshModels));
    } catch (failure) {
      if (!isUnsupported(failure)) throw failure;
      const latest = findSession(session.id) ?? session;
      throw new Error(latest.supportsModelSettings === true
        ? "This tab's model settings are no longer available."
        : "Update and reopen Cantrip on your Mac to change a tab's model, effort and context window.");
    }
  };

  /** The backend the draft shows when it isn't the tab's own, else null. */
  const draftBackend = () => (backendChanged.value ? backend.value : null);

  /** Re-reads while the catalog refreshes, then shows the latest models unless the tab changed elsewhere. */
  const settle = async (first: ModelSettingsSnapshot, asked: string | null, current: () => boolean) => {
    let value = first;
    for (let attempt = 0; attempt < MODEL_REFRESH_POLLS && value.isRefreshing; attempt++) {
      await sleep(1000);
      if (!current()) return;
      value = await fetchSettings(asked);
      if (!current()) return;
    }
    // Do not silently rebase an edited form over another device's changes.
    if (value.revision !== saved.value?.revision) {
      error.value = "Model settings changed on another device. Reload before saving.";
      return;
    }
    settings.value = value;
    error.value = value.isRefreshing ? "Model lookup is still running. Reload in a moment." : null;
  };

  /** `replaceDraft` starts over from the tab's settings (and outdates a backend switch in flight); otherwise only the
   * shown backend's models update. */
  const load = async (replaceDraft = false, refreshModels = false) => {
    if (loading.value || saving.value || (switching.value && !replaceDraft)) return;
    const ticket = ++generation;
    const current = () => open && ticket === generation;
    const asked = replaceDraft ? null : draftBackend();
    batch(() => { loading.value = true; switching.value = false; });
    try {
      const value = await fetchSettings(asked, refreshModels);
      if (!current()) return;
      if (replaceDraft || !saved.value) {
        settled = tabBackendValue(value);
        batch(() => {
          saved.value = value;
          backend.value = settled;
          selection.value = { ...value.selection };
          usesDefaults.value = value.usesDefaults;
          settings.value = value;
        });
      }
      await settle(value, asked, current);
    } catch (failure) {
      if (current()) error.value = errorText(failure);
    } finally {
      loading.value = false;
    }
  };

  /** Shows `value`'s models with the tab's own pick there (or the Mac's defaults); nothing is saved until Save. */
  const chooseBackend = async (value: string) => {
    if (loading.value || saving.value || !saved.value || value === backend.value) return;
    const ticket = ++generation;
    const current = () => open && ticket === generation;
    batch(() => { backend.value = value; switching.value = true; error.value = null; });
    try {
      const first = await fetchSettings(value);
      if (!current()) return;
      settled = value;
      batch(() => {
        selection.value = { ...first.selection };
        usesDefaults.value = first.usesDefaults;
        settings.value = first;
      });
      await settle(first, value, current);
    } catch (failure) {
      if (!current()) return;
      batch(() => { backend.value = settled; error.value = errorText(failure); });
    } finally {
      if (ticket === generation) switching.value = false;
    }
  };

  /** Saves are never retried: a lost reply may still have reached the Mac. True once the Mac took the change. */
  const save = async (): Promise<boolean> => {
    const tab = saved.value;
    const draft = settings.value;
    if (!tab || !draft || !canSave.value) return false;
    const change = modelSettingsSave(tab, { backend: backend.value, settings: draft, selection: usesDefaults.value ? null : selection.value });
    const asked = draftBackend();
    saving.value = true;
    try {
      await remote.mutate(async () => {
        const latest = await fetchSettings(asked);
        if (latest.revision !== change.revision) throw new Error("Model settings changed on another device. Reload before saving.");
        if ("backend" in change && latest.backendUnavailableReason) throw new Error(latest.backendUnavailableReason);
        if ("usesDefaults" in change && latest.unavailableReason) throw new Error(latest.unavailableReason);
        await api<ModelSettingsSnapshot>(path, { method: "POST", body: change });
      });
      return true;
    } catch (failure) {
      if (open) error.value = writeFailure(failure) || "Model settings could not be saved.";
      return false;
    } finally {
      saving.value = false;
    }
  };

  return {
    saved, settings, backend, selection, usesDefaults, loading, switching, saving, error, backendChanged, validation, canSave,
    load, chooseBackend, save,
    /** The sheet closed: replies still in flight change nothing. */
    close: () => { open = false; },
  };
}

function ModelSettings(props: { session: RemoteSessionSummary; onClose: () => void }): JSX.Element {
  const { session, onClose } = props;
  const [state] = useState(() => modelSettingsState(session));
  const { settings, selection, usesDefaults } = state;
  const alive = useAlive();
  const defaultsID = useId();

  useEffect(() => {
    void state.load(true);
    return state.close;
  }, []);

  const current = settings.value;
  const draft = selection.value;
  const info = modelInfo(current, draft);
  const unavailable = current?.unavailableReason;
  const changed = state.backendChanged.value;
  const switching = state.switching.value;
  const backendChoices = tabBackendChoices(current, state.backend.value);
  // A backend whose models can't be chosen here still saves (without a model), so its reason isn't an error then.
  const message = state.error.value ?? current?.backendUnavailableReason ?? (changed ? null : unavailable)
    ?? state.validation.value ?? current?.catalogError ?? null;
  const busy = state.loading.value || state.saving.value;
  const pickersDisabled = usesDefaults.value || !current || Boolean(unavailable) || switching;

  const save = async () => {
    if (!(await state.save())) return;
    void remote.refreshNow();
    if (alive.current) onClose();
  };

  return (
    <Sheet title="Tab Settings" onClose={onClose} locked={state.saving.value}
      footer={<>
        <button type="button" class="btn" disabled={state.saving.value} onClick={onClose}>Cancel</button>
        <button type="button" class="btn primary" disabled={!state.canSave.value} onClick={() => void save()}>Save</button>
      </>}>
      <fieldset class="sh-fieldset" disabled={busy}>
        <FormSection footer="Only this tab changes. Save while idle; the next prompt uses the new settings and continues the same conversation. Long context may cost more.">
          <FormRow><span class="sh-headline truncate">{session.title}</span></FormRow>
          {backendChoices ? (
            <Picker label="Backend" value={state.backend.value} choices={backendChoices}
              disabled={busy || Boolean(current?.backendUnavailableReason)}
              onChange={(value) => void state.chooseBackend(value)} />
          ) : null}
          {changed ? (
            <FormRow><span class="sh-footnote">{tabBackendNote(tabBackendName(current, state.backend.value))}</span></FormRow>
          ) : null}
          <FormRow label={<label for={defaultsID}>Use Mac defaults</label>}>
            <input id={defaultsID} type="checkbox" role="switch" class="switch" checked={usesDefaults.value}
              disabled={!current || Boolean(unavailable) || switching}
              onChange={(event) => {
                const inherited = event.currentTarget.checked;
                batch(() => {
                  usesDefaults.value = inherited;
                  if (inherited && settings.value) selection.value = { ...settings.value.defaults };
                });
              }} />
          </FormRow>
          {current?.routingLabel ? (
            <FormRow><span class="sh-footnote" role="status">{current.routingLabel}</span></FormRow>
          ) : null}
          <Picker label="Model" value={draft.model} disabled={pickersDisabled}
            choices={[
              { value: "", label: `CLI default (${current?.fileDefaultModel ? modelLabel(current, current.fileDefaultModel) : "Auto"})` },
              ...pickerChoices(current?.models.map((model) => model.id), draft.model)
                .map((value) => ({ value, label: modelLabel(current, value) })),
            ]}
            onChange={(value) => { if (settings.value) selection.value = selectModel(settings.value, selection.value, value); }} />
          <Picker label="Effort" value={draft.effort} disabled={pickersDisabled}
            choices={[
              { value: "", label: "Model default" },
              ...pickerChoices(info?.reasoningEfforts, draft.effort).map((value) => ({
                value, label: capitalized(value), disabled: !info?.reasoningEfforts?.includes(value),
              })),
            ]}
            onChange={(value) => { selection.value = { ...selection.value, effort: value }; }} />
          <Picker label="Context window" value={draft.contextTier} disabled={pickersDisabled}
            choices={[
              { value: "", label: "CLI default" },
              ...pickerChoices(info?.contextTiers, draft.contextTier).map((value) => ({
                value, label: contextLabel(info, value), disabled: !info?.contextTiers?.includes(value),
              })),
            ]}
            onChange={(value) => { selection.value = { ...selection.value, contextTier: value }; }} />
        </FormSection>
        {info?.contextWindow !== undefined ? (
          <FormSection>
            <FormRow label="Advertised maximum"><span class="sh-value">{tokenLabel(info.contextWindow)} tokens</span></FormRow>
            <FormRow><span class="sh-footnote">Tier values are input budgets, not total context.</span></FormRow>
          </FormSection>
        ) : null}
        <div role="alert">
          {message ? <FormSection><FormRow><span class="sh-warning selectable">{message}</span></FormRow></FormSection> : null}
        </div>
        <TabSandboxSection session={session} />
        <UsageFallbackSection />
        <FormSection>
          <FormRow><button type="button" class="btn" onClick={() => void state.load(true)}>Reload settings</button></FormRow>
          <FormRow><button type="button" class="btn" disabled={switching} onClick={() => void state.load(false, true)}>Refresh models</button></FormRow>
          {state.loading.value || switching || current?.isRefreshing ? <FormRow><Loading text="Loading model options..." /></FormRow> : null}
        </FormSection>
      </fieldset>
    </Sheet>
  );
}

// MARK: Seatbelt Sandbox (per-tab)

function sandboxModeLabel(mode?: string): string {
  if (mode === "workspace-write") return "Workspace Write";
  if (mode === "workspace-write-offline") return "Workspace Offline";
  return "Off";
}

function TabSandboxSection(props: { session: RemoteSessionSummary }): JSX.Element | null {
  const { session } = props;
  if (session.supportsSandbox !== true) return null;
  const alive = useAlive();
  const [snap, setSnap] = useState<TabSandboxSnapshot | null>(null);
  const [loading, setLoading] = useState(false);
  const [saving, setSaving] = useState(false);
  const [testing, setTesting] = useState(false);
  const [showProfile, setShowProfile] = useState(false);
  const [report, setReport] = useState<SandboxSelfTestReport | null>(null);
  const [err, setErr] = useState<string | null>(null);

  useEffect(() => {
    let cancelled = false;
    setLoading(true);
    api<TabSandboxSnapshot>(`/api/v1/sessions/${pathComponent(session.id)}/sandbox`)
      .then((data) => { if (!cancelled && alive.current) { setSnap(data); setErr(null); } })
      .catch((e) => { if (!cancelled && alive.current) setErr(errorText(e)); })
      .finally(() => { if (!cancelled && alive.current) setLoading(false); });
    return () => { cancelled = true; };
  }, [session.id]);

  const changeMode = async (value: string) => {
    setSaving(true);
    setErr(null);
    try {
      const updated = await api<TabSandboxSnapshot>(`/api/v1/sessions/${pathComponent(session.id)}/sandbox`, {
        method: "POST",
        body: { mode: value === "inherit" ? null : value },
      });
      if (alive.current) { setSnap(updated); void remote.refreshNow(); }
    } catch (e) {
      if (alive.current) setErr(errorText(e));
    } finally {
      if (alive.current) setSaving(false);
    }
  };

  const runTest = async () => {
    setTesting(true);
    setErr(null);
    try {
      const mode = snap?.effectiveMode === "workspace-write" ? "workspace-write" : "workspace-write-offline";
      const result = await api<SandboxSelfTestReport>("/api/v1/sandbox/test", { method: "POST", body: { mode } });
      if (alive.current) setReport(result);
    } catch (e) {
      if (alive.current) setErr(errorText(e));
    } finally {
      if (alive.current) setTesting(false);
    }
  };

  const projectDefault = sandboxModeLabel(snap?.projectDefault);
  return (
    <FormSection header="Seatbelt Sandbox" footer="Default-deny macOS Seatbelt confines writes to this workspace and blocks sensitive credential directories.">
      {loading && !snap ? <FormRow><Loading text="Loading sandbox settings..." /></FormRow> : null}
      {snap ? (
        <>
          <Picker
            label="Mode"
            value={snap.tabOverride ?? "inherit"}
            disabled={saving || remote.isMutating.value}
            choices={[
              { value: "inherit", label: `Use project default — ${projectDefault}` },
              { value: "off", label: "Off" },
              { value: "workspace-write", label: "Workspace Write" },
              { value: "workspace-write-offline", label: "Workspace Offline" },
            ]}
            onChange={(value) => void changeMode(value)}
          />
          <FormRow label="Status">
            <span class="sh-value">
              {sandboxModeLabel(snap.effectiveMode)}
              {snap.inheritedFromProject ? " (Inherited from project)" : snap.verified ? " (Verified)" : ""}
            </span>
          </FormRow>
          {snap.failClosedReason ? <FormRow><span class="sh-warning">{snap.failClosedReason}</span></FormRow> : null}
          {snap.effectiveMode === "workspace-write-offline" && snap.cloudBackendIncompatibleWithOffline ? (
            <FormRow><span class="sh-warning">Workspace Offline blocks all outbound network; switch Backend to Local Model or use Workspace Write.</span></FormRow>
          ) : null}
          {snap.violations.length > 0 ? (
            <FormRow label={`Blocked (${snap.violations.length})`}>
              <span class="sh-warning">{snap.violations[snap.violations.length - 1].operation} · {snap.violations[snap.violations.length - 1].pathSummary}</span>
            </FormRow>
          ) : null}
          <FormRow>
            <div style="display:flex;gap:8px;flex-wrap:wrap">
              <button type="button" class="btn" disabled={testing} onClick={() => void runTest()}>
                {testing ? "Testing..." : "Sandbox Test"}
              </button>
              {snap.profile ? (
                <button type="button" class="btn" onClick={() => setShowProfile((v) => !v)}>
                  {showProfile ? "Hide Profile" : "View Profile"}
                </button>
              ) : null}
            </div>
          </FormRow>
          {report ? (
            <FormRow label="Self-Test">
              <span class={report.passed ? "sh-value" : "sh-warning"}>
                {report.passed ? "PASS" : "FAIL"} · {report.checks.filter((c) => c.passed).length}/{report.checks.length} ({report.durationMS}ms)
              </span>
            </FormRow>
          ) : null}
          {showProfile && snap.profile ? (
            <FormRow>
              <pre style="max-height:140px;overflow:auto;font-size:11px;margin:0;white-space:pre-wrap">{snap.profile.sbpl}</pre>
            </FormRow>
          ) : null}
        </>
      ) : null}
      {err ? <FormRow><span class="sh-warning">{err}</span></FormRow> : null}
    </FormSection>
  );
}

// MARK: Usage limit fallback

/** Mac-wide (CantripUsageFallbackSection): the backup chain, in order. Each change saves right away, apart
 * from the tab's Save. Hidden on older Macs. */
function UsageFallbackSection(): JSX.Element | null {
  const fallback = useSignal<UsageFallbackSnapshot | null>(null);
  const saving = useSignal(false);
  const error = useSignal<string | null>(null);
  // The controls to focus once a save lands (the first that's there and enabled), as the rows re-render.
  const focusAfterSave = useRef<string[] | null>(null);
  const alive = useAlive();
  const ids = useId();

  const load = async () => {
    try {
      const value = await api<UsageFallbackSnapshot>("/api/v1/usage-fallback");
      if (alive.current) fallback.value = value;
    } catch {
      if (alive.current) fallback.value = null;
    }
  };
  useEffect(() => { void load(); }, []);

  useEffect(() => {
    const targets = focusAfterSave.current;
    if (saving.value || !targets) return;
    focusAfterSave.current = null;
    for (const id of targets) {
      const control = document.getElementById(id) as HTMLButtonElement | HTMLSelectElement | null;
      if (control && !control.disabled) {
        control.focus();
        break;
      }
    }
  });

  const save = async (change: UsageFallbackRequest | null, focus: FallbackFocus) => {
    if (!change || saving.value) return;
    focusAfterSave.current = focus.saved;
    saving.value = true;
    try {
      const value = await remote.mutate(() => api<UsageFallbackSnapshot>("/api/v1/usage-fallback", { method: "POST", body: change }));
      if (alive.current) { fallback.value = value; error.value = null; }
    } catch (failure) {
      if (!alive.current) return;
      focusAfterSave.current = focus.failed;
      error.value = writeFailure(failure) || "The fallback could not be saved.";
      await load();
    } finally {
      saving.value = false;
    }
  };

  const value = fallback.value;
  if (!value) return null;
  return <UsageFallbackEditor value={value} saving={saving.value} error={error.value} ids={ids}
    onSave={(change, focus) => void save(change, focus)} />;
}

/** Where focus goes after a save: `saved` once it lands, `failed` (the control used) if the Mac refuses it. */
export interface FallbackFocus { saved: string[]; failed: string[] }

/** The chain editor, without state. A backend can be listed more than once with different models, so every
 * row and control is addressed by its position in the chain, and saves send the whole chain. */
export function UsageFallbackEditor(props: {
  value: UsageFallbackSnapshot;
  saving: boolean;
  error: string | null;
  /** Prefix for the controls' element IDs. */
  ids: string;
  onSave: (change: UsageFallbackRequest | null, focus: FallbackFocus) => void;
}): JSX.Element {
  const { value, saving, ids, onSave } = props;
  const entries = usageFallbackEntries(value);
  const addable = usageFallbackAddable(value);
  const control = (index: number, part: string) => `${ids}-backup${index}-${part}`;
  const addID = `${ids}-add`;
  return (
    <FormSection header="Usage limit fallbacks (all tabs)"
      footer={`When ${usageFallbackPerModel(value) ? "a backend or one of its models" : "a backend"} hits its usage limit, the task continues on the first backup here that isn't at its limit too. ${usageFallbackStatus(value)}`}>
      {entries.map((entry, index) => {
        const backup = `${entry.backend} backup ${index + 1}`;
        const nameID = control(index, "name");
        const note = usageFallbackLimitNote(value, index);
        const models = usageFallbackModelOptions(value, index);
        const efforts = usageFallbackEfforts(value, index);
        const up = control(index, "up");
        const down = control(index, "down");
        const remove = control(index, "remove");
        const modelID = control(index, "model");
        const effortID = control(index, "effort");
        return (
          <Fragment key={index}>
            <FormRow label={(
              <span class="sh-stack" id={nameID}>
                <span>{index + 1}. {usageFallbackLabel(value, index)}</span>
                {note ? <span class="sh-footnote sh-warning">{note}</span> : null}
              </span>
            )}>
              <span class="sh-buttons">
                <button id={up} type="button" class="btn" aria-label={`Try ${backup} earlier`} aria-describedby={nameID}
                  disabled={saving || index === 0}
                  onClick={() => onSave(usageFallbackMove(value, index, -1),
                    { saved: [control(index - 1, "up"), control(index - 1, "down")], failed: [up, down] })}>↑</button>
                <button id={down} type="button" class="btn" aria-label={`Try ${backup} later`} aria-describedby={nameID}
                  disabled={saving || index === entries.length - 1}
                  onClick={() => onSave(usageFallbackMove(value, index, 1),
                    { saved: [control(index + 1, "down"), control(index + 1, "up")], failed: [down, up] })}>↓</button>
                <button id={remove} type="button" class="btn" aria-label={`Remove ${backup}`} aria-describedby={nameID} disabled={saving}
                  onClick={() => onSave(usageFallbackRemove(value, index),
                    { saved: [remove, control(index - 1, "remove"), addID], failed: [remove] })}>Remove</button>
              </span>
            </FormRow>
            {models ? (
              <FormRow label={<span class="sh-secondary">Runs</span>}>
                <span class="sh-buttons">
                  <select id={modelID} class="select" aria-label={`${backup} model`} aria-describedby={nameID} value={entry.model}
                    disabled={saving}
                    onChange={(event) => onSave(usageFallbackModelChange(value, index, event.currentTarget.value, ""),
                      { saved: [modelID], failed: [modelID] })}>
                    {models.map((option) => (
                      <option key={option.value} value={option.value} selected={option.value === entry.model}>{option.label}</option>
                    ))}
                  </select>
                  {efforts.length ? (
                    <select id={effortID} class="select" aria-label={`${backup} effort`} aria-describedby={nameID} value={entry.effort}
                      disabled={saving}
                      onChange={(event) => onSave(usageFallbackModelChange(value, index, entry.model, event.currentTarget.value),
                        { saved: [effortID], failed: [effortID] })}>
                      <option value="" selected={entry.effort === ""}>Default effort</option>
                      {efforts.map((item) => <option key={item} value={item} selected={item === entry.effort}>{item}</option>)}
                    </select>
                  ) : null}
                </span>
              </FormRow>
            ) : null}
          </Fragment>
        );
      })}
      {addable.length ? (
        <FormRow label={<label for={addID}>Add a backup</label>}>
          <select id={addID} class="select" value="" disabled={saving}
            onChange={(event) => {
              const id = event.currentTarget.value;
              if (id) onSave(usageFallbackAdd(value, id), { saved: [addID, control(entries.length, "remove")], failed: [addID] });
            }}>
            <option value="" selected>{entries.length ? "Choose a backend…" : "Off — choose a backend…"}</option>
            {addable.map((choice) => <option key={choice.id} value={choice.id}>{choice.label}</option>)}
          </select>
        </FormRow>
      ) : null}
      {usageFallbackLimits(value).length ? (
        <FormRow><button type="button" class="btn" disabled={saving}
          onClick={() => onSave({ revision: value.revision, resetLimits: true }, { saved: [], failed: [] })}>Try every backend again</button></FormRow>
      ) : null}
      {props.error ? <FormRow><span class="sh-warning selectable" role="alert">{props.error}</span></FormRow> : null}
    </FormSection>
  );
}

// MARK: Private Local

function PrivateLocalSettings(props: { session: RemoteSessionSummary; onClose: () => void }): JSX.Element {
  const { session, onClose } = props;
  const snapshot = useSignal<PrivateLocalSettingsSnapshot | null>(null);
  const configuration = useSignal<PrivateLocalConfiguration>({ ...DEFAULT_PRIVATE_CONFIGURATION });
  const contextText = useSignal(String(DEFAULT_PRIVATE_CONFIGURATION.contextWindow));
  const models = useSignal<string[]>([]);
  const toolServers = useSignal<PrivateLocalToolServer[]>([]);
  const loadingTools = useSignal(false);
  const loading = useSignal(false);
  const saving = useSignal(false);
  const needsReload = useSignal(false);
  const error = useSignal<string | null>(null);
  const alive = useAlive();
  const ids = { api: useId(), url: useId(), model: useId(), server: useId(), context: useId(), prompt: useId() };
  const base = `/api/v1/sessions/${pathComponent(session.id)}`;

  const fetchSettings = async (): Promise<PrivateLocalSettingsSnapshot> => {
    try {
      return await api<PrivateLocalSettingsSnapshot>(`${base}/private-settings`);
    } catch (failure) {
      if (!isUnsupported(failure)) throw failure;
      throw new Error("Update and reopen Cantrip on the Mac to use the saved Private Local tab. No cloud tab will be used instead.");
    }
  };

  const load = async () => {
    if (loading.value || saving.value) return;
    loading.value = true;
    try {
      const value = await fetchSettings();
      if (!alive.current) return;
      batch(() => {
        snapshot.value = value;
        configuration.value = { ...value.configuration };
        contextText.value = String(value.configuration.contextWindow);
        models.value = [];
        error.value = null;
        needsReload.value = false;
      });
      if (value.configuration.tools) void loadTools(false);
    } catch (failure) {
      if (!alive.current) return;
      error.value = errorText(failure);
      needsReload.value = true;
    } finally {
      loading.value = false;
    }
  };

  const loadModels = async () => {
    if (loading.value || saving.value) return;
    loading.value = true;
    try {
      const data = await api<PrivateLocalModelsResponse>(`${base}/private-models?${privateModelsQuery(configuration.value)}`);
      if (!alive.current) return;
      models.value = data.models;
      error.value = data.models.length ? null : "No self-hosted models found. Install or load a model on the selected server.";
    } catch (failure) {
      if (alive.current) error.value = errorText(failure);
    } finally {
      loading.value = false;
    }
  };

  const loadTools = async (refresh: boolean) => {
    if (loadingTools.value) return;
    loadingTools.value = true;
    try {
      const data = await api<PrivateLocalToolsResponse>(`${base}/private-tools${refresh ? "?refresh=1" : ""}`);
      if (alive.current) toolServers.value = data.servers;
    } catch (failure) {
      if (alive.current) error.value = errorText(failure);
    } finally {
      loadingTools.value = false;
    }
  };

  useEffect(() => { void load(); }, []);

  const current = snapshot.value;
  const config = configuration.value;
  const unavailable = current?.unavailableReason;
  const busy = loading.value || saving.value;
  const canSave = Boolean(current) && !busy && !needsReload.value && !remote.isMutating.value && !unavailable && config.model !== "";
  const message = error.value ?? unavailable ?? null;
  const urlField = privateURLField(config.api);
  const update = (change: Partial<PrivateLocalConfiguration>) => {
    configuration.value = { ...configuration.value, ...change };
  };

  const save = async () => {
    const value = snapshot.value;
    if (!value || !canSave) return;
    const change = { revision: value.revision, configuration: { ...configuration.value } };
    saving.value = true;
    try {
      await remote.mutate(async () => {
        const latest = await fetchSettings();
        if (latest.revision !== change.revision) {
          throw new Error("Private Local settings changed on another device. Reload before saving.");
        }
        if (latest.unavailableReason) throw new Error(latest.unavailableReason);
        await api<PrivateLocalSettingsSnapshot>(`${base}/private-settings`, { method: "POST", body: change });
      });
      void remote.refreshNow();
      if (alive.current) onClose();
    } catch (failure) {
      if (!alive.current) return;
      error.value = writeFailure(failure);
      needsReload.value = true;
    } finally {
      saving.value = false;
    }
  };

  return (
    <Sheet title="Private Local" onClose={onClose} locked={saving.value}
      footer={<>
        <button type="button" class="btn" disabled={saving.value} onClick={onClose}>Cancel</button>
        <button type="button" class="btn primary" disabled={!canSave} onClick={() => void save()}>Save</button>
      </>}>
      <fieldset class="sh-fieldset" disabled={busy}>
        <FormSection>
          <FormRow><StatusLabel icon="lock.shield.fill">Saved, self-hosted models</StatusLabel></FormRow>
          <FormRow>
            <span>Local means self-hosted, not limited to the Cantrip Mac. Your LLM server can run on another machine. Conversations stay saved on the Mac and available through Remote, with no cloud fallback.</span>
          </FormRow>
        </FormSection>
        <fieldset class="sh-fieldset" disabled={!current || Boolean(unavailable)}>
          <FormSection header="Self-hosted LLM server" footer={privateServerFooter(config.api)}>
            {config.api ? (
              <FormRow label={<label for={ids.api}>Server API</label>}>
                <select id={ids.api} class="select" value={config.api} aria-label="Server API"
                  onChange={(event) => {
                    const value = event.currentTarget.value as PrivateLocalConfiguration["api"];
                    if (value === configuration.value.api) return;
                    batch(() => { update({ api: value }); models.value = []; });
                  }}>
                  {PRIVATE_LOCAL_APIS.map((choice) => (
                    <option key={choice.value} value={choice.value} selected={choice.value === config.api}>{choice.label}</option>
                  ))}
                </select>
              </FormRow>
            ) : null}
            <FormRow stack>
              <label class="sh-field-label" for={ids.url}>{urlField.label}</label>
              <input id={ids.url} class="text-field" type="url" value={config.baseURL} placeholder={urlField.placeholder}
                aria-label={urlField.label} autocomplete="off" spellcheck={false} autocapitalize="off"
                onInput={(event) => update({ baseURL: event.currentTarget.value })} />
            </FormRow>
            <FormRow stack>
              <label class="sh-field-label" for={ids.model}>Installed model</label>
              <input id={ids.model} class="text-field" type="text" value={config.model} placeholder="Installed model"
                autocomplete="off" spellcheck={false} autocapitalize="off"
                onInput={(event) => update({ model: event.currentTarget.value })} />
            </FormRow>
            {models.value.length ? (
              <FormRow label={<label for={ids.server}>Server model</label>}>
                <select id={ids.server} class="select" value={config.model} onChange={(event) => update({ model: event.currentTarget.value })}>
                  {privateModelChoices(models.value, config.model).map((value) => (
                    <option key={value} value={value} selected={value === config.model}>{value === "" ? "Choose a model" : value}</option>
                  ))}
                </select>
              </FormRow>
            ) : null}
            <FormRow><button type="button" class="btn" onClick={() => void loadModels()}>Load server models</button></FormRow>
            <FormRow stack>
              <label class="sh-field-label" for={ids.context}>Context tokens</label>
              <input id={ids.context} class="text-field" type="text" inputMode="numeric" value={contextText.value} placeholder="Context tokens"
                autocomplete="off"
                onInput={(event) => {
                  contextText.value = event.currentTarget.value;
                  const tokens = parseContextTokens(event.currentTarget.value);
                  if (tokens !== null) update({ contextWindow: tokens });
                }}
                onBlur={() => { contextText.value = String(configuration.value.contextWindow); }} />
            </FormRow>
            <FormRow stack>
              <label class="sh-field-label" for={ids.prompt}>System prompt</label>
              <textarea id={ids.prompt} class="text-field" rows={4} value={config.systemPrompt} placeholder="System prompt"
                onInput={(event) => update({ systemPrompt: event.currentTarget.value })} />
            </FormRow>
          </FormSection>
        </fieldset>
        {config.tools ? (
          <fieldset class="sh-fieldset" disabled={!current || Boolean(unavailable)}>
            <FormSection header="Read-only tools" footer={PRIVATE_TOOLS_FOOTER}>
              <FormRow>
                <label class="sk-toggle">
                  <input type="checkbox" role="switch" class="switch" checked={config.tools.enabled}
                    aria-label="Let Private Local use read-only tools"
                    onChange={(event) => update({ tools: { ...config.tools!, enabled: (event.target as HTMLInputElement).checked } })} />
                  <span>Let Private Local use read-only tools</span>
                </label>
              </FormRow>
              {config.tools.enabled && config.api !== "openai"
                ? <FormRow><span class="sh-warning">Tools need an OpenAI-compatible server API.</span></FormRow> : null}
              {config.tools.enabled ? toolServers.value.map((server) => (
                <FormRow key={server.name} stack>
                  <label class="sk-toggle">
                    <input type="checkbox" role="switch" class="switch" disabled={!privateToolServerUsable(server)}
                      checked={privateToolServerUsable(server) && privateToolsUse(config.tools, server.name)}
                      aria-label={`Use ${server.name}`}
                      onChange={(event) => update({ tools: privateToolsWithServer(config.tools!, toolServers.value, server.name,
                        (event.target as HTMLInputElement).checked) })} />
                    <span class="sh-mono">{server.name}</span>
                  </label>
                  <span class={server.problem ? "sh-warning" : "sh-caption"}>{privateToolDetail(server)}</span>
                  {server.tools.length ? (
                    <details>
                      <summary class="sh-caption">Allowed tools ({server.tools.length})</summary>
                      <span class="sh-caption sh-mono selectable">{server.tools.join(", ")}</span>
                      {server.excluded.length
                        ? <span class="sh-caption sh-mono selectable"> Left out: {server.excluded.join(", ")}</span> : null}
                    </details>
                  ) : null}
                </FormRow>
              )) : null}
              {config.tools.enabled ? (
                <FormRow>
                  <button type="button" class="btn" disabled={loadingTools.value} onClick={() => void loadTools(true)}>Refresh tools</button>
                  {loadingTools.value ? <Spinner size="small" label="Listing tools" /> : null}
                </FormRow>
              ) : null}
            </FormSection>
          </fieldset>
        ) : null}
        <FormSection>
          <FormRow>
            <span>Shell commands, shared-memory logging, push summaries and automatic external content are disabled. Auto queues follow-ups locally. Changes apply to this tab only, while idle.</span>
          </FormRow>
          <FormRow><button type="button" class="btn" onClick={() => void load()}>Reload settings</button></FormRow>
          {busy ? <FormRow><Spinner size="small" label={saving.value ? "Saving" : "Loading"} /></FormRow> : null}
          <div role="alert" class="sh-alert-row">
            {message ? <FormRow><span class="sh-warning selectable">{message}</span></FormRow> : null}
          </div>
        </FormSection>
      </fieldset>
    </Sheet>
  );
}
