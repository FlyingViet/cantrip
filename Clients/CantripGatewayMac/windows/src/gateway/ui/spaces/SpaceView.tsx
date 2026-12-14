// Sandboxed Interactive Space frame & full-pane Space view (matching CantripHomeSpaces.swift).
import type { JSX } from "preact";
import { useEffect, useMemo, useRef, useState } from "preact/hooks";
import type { SpaceAction, SpaceDetail } from "../../api/agentsAndSpaces";
import { bridge } from "../../bridge";
import {
  executeSpaceAction,
  homeSpaces,
  loadSpaceDetail,
  refreshSpaces,
  removeSpace,
  saveSpaceState,
  spaceDetailErrors,
  spaceDetailLoading,
  spaceDetails,
  spacesError,
  spacesSupported,
  togglePinSpace,
  triggerRefreshSpace,
} from "../../state/agentsAndSpaces";
import * as nav from "../../state/nav";
import * as remote from "../../state/remote";
import { Icon, symbolIcon } from "../icons";
import { confirmDialog, toast } from "../kit";
import { buildSpaceDocument, buildSpaceViewport, isSafeSpaceLink, sanitizeAccentHex } from "./spaceKit";

function randomChannelToken(): string {
  const bytes = new Uint8Array(16);
  if (typeof crypto !== "undefined" && crypto.getRandomValues) crypto.getRandomValues(bytes);
  else for (let i = 0; i < bytes.length; i++) bytes[i] = Math.floor(Math.random() * 256);
  return Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");
}

export function SpaceFrame(props: { detail: SpaceDetail; compact?: boolean }): JSX.Element {
  const { detail } = props;
  const iframeRef = useRef<HTMLIFrameElement>(null);
  const hostRef = useRef<HTMLDivElement>(null);
  const [remountNonce, setRemountNonce] = useState(0);
  const [frameSrc, setFrameSrc] = useState<string | null>(null);
  const [frameError, setFrameError] = useState<string | null>(null);
  const loadCountRef = useRef(0);
  const loadedRef = useRef(false);
  const bakedStateRevRef = useRef<string | undefined>(undefined);
  const bakedDataRef = useRef<Record<string, unknown> | undefined>(undefined);
  const stateRevRef = useRef(detail.stateRevision);
  stateRevRef.current = detail.stateRevision;
  const latestDetailRef = useRef(detail);
  latestDetailRef.current = detail;

  const supportsIsolatedFrame = typeof bridge.registerSpaceFrame === "function";

  const bundleKey = `${detail.space.id}:${detail.bundle?.revision ?? ""}:${(detail.bundle?.html ?? "").length}:${(detail.bundle?.css ?? "").length}:${(detail.bundle?.js ?? "").length}:${detail.space.accent ?? ""}:${remountNonce}`;
  const { token, html } = useMemo(() => {
    loadCountRef.current = 0;
    loadedRef.current = false;
    bakedStateRevRef.current = detail.stateRevision;
    bakedDataRef.current = detail.data;
    const t = randomChannelToken();
    const rect = hostRef.current?.getBoundingClientRect();
    const w = rect?.width || (props.compact ? 300 : 800);
    const h = rect?.height || (props.compact ? 420 : 600);
    return { token: t, html: buildSpaceDocument(detail, t, { width: w, height: h }) };
  }, [bundleKey]);

  useEffect(() => {
    if (!supportsIsolatedFrame) {
      setFrameSrc(null);
      setFrameError(null);
      return;
    }
    let cancelled = false;
    let registeredID: string | null = null;
    setFrameSrc(null);
    setFrameError(null);
    void bridge.registerSpaceFrame!(html).then(
      (res) => {
        if (cancelled) {
          bridge.disposeSpaceFrame?.(res.id);
          return;
        }
        registeredID = res.id;
        setFrameSrc(res.url);
      },
      (err) => {
        if (cancelled) return;
        const message = err instanceof Error && err.message.trim() ? err.message : "Couldn't initialize Space frame.";
        setFrameError(message);
      },
    );
    return () => {
      cancelled = true;
      if (registeredID) bridge.disposeSpaceFrame?.(registeredID);
    };
  }, [html, supportsIsolatedFrame]);

  useEffect(() => {
    if (!loadedRef.current) return;
    const win = iframeRef.current?.contentWindow;
    if (!win) return;
    bakedStateRevRef.current = detail.stateRevision;
    win.postMessage({ __cantripSpaceHost: true, token, type: "state", state: detail.state ?? {} }, "*");
  }, [detail.stateRevision, token]);

  useEffect(() => {
    if (!loadedRef.current) return;
    const win = iframeRef.current?.contentWindow;
    if (!win) return;
    bakedDataRef.current = detail.data;
    win.postMessage({ __cantripSpaceHost: true, token, type: "data", data: detail.data ?? {} }, "*");
  }, [detail.data, detail.space.refreshedAt, detail.space.updatedAt, token]);

  useEffect(() => {
    const el = hostRef.current;
    if (!el || typeof ResizeObserver === "undefined") return;
    const ro = new ResizeObserver((entries) => {
      const box = entries[0]?.contentRect;
      const win = iframeRef.current?.contentWindow;
      if (!box || !win || !loadedRef.current) return;
      win.postMessage({
        __cantripSpaceHost: true,
        token,
        type: "viewport",
        viewport: buildSpaceViewport(box.width, box.height),
      }, "*");
    });
    ro.observe(el);
    return () => ro.disconnect();
  }, [token]);

  useEffect(() => {
    const onMessage = (event: MessageEvent) => {
      // Sandboxed iframe without allow-same-origin always has opaque origin `"null"`.
      if (event.origin !== "null") return;
      if (!iframeRef.current || event.source !== iframeRef.current.contentWindow) return;
      const msg = event.data as Record<string, unknown> | null;
      if (!msg || msg.__cantripSpace !== true || msg.token !== token) return;
      const type = String(msg.type ?? "");
      const requestId = typeof msg.requestId === "string" ? msg.requestId : "";
      const reply = (ok: boolean, value: unknown) => {
        if (!requestId) return;
        iframeRef.current?.contentWindow?.postMessage({ __cantripSpaceHost: true, token, type: "resolve", requestId, ok, value }, "*");
      };

      if (type === "toast") {
        const text = String(msg.message ?? "").trim().slice(0, 200);
        if (text) toast(text);
        return;
      }
      if (type === "link.open") {
        const url = String(msg.url ?? "").trim();
        if (!isSafeSpaceLink(url)) {
          toast("Blocked unsafe Space link.");
          return;
        }
        void confirmDialog({
          title: "Open external link?",
          message: `Open ${url} from Space "${detail.space.name}" in your browser?`,
          confirm: "Open Link",
        }).then((ok) => { if (ok) bridge.openExternal?.(url); });
        return;
      }
      if (type === "state.set" || type === "state.replace") {
        const payload = type === "state.set"
          ? { patch: (msg.patch && typeof msg.patch === "object" ? msg.patch : {}) as Record<string, unknown>, stateRevision: stateRevRef.current }
          : { state: (msg.state && typeof msg.state === "object" ? msg.state : {}) as Record<string, unknown>, stateRevision: stateRevRef.current };
        void saveSpaceState(detail.space.id, payload)
          .then((res) => { stateRevRef.current = res.stateRevision; reply(true, res.state); })
          .catch((err) => reply(false, (err as Error).message));
        return;
      }
      if (type === "data.refresh") {
        void triggerRefreshSpace(detail.space.id)
          .then((updated) => reply(true, updated.data))
          .catch((err) => reply(false, (err as Error).message));
        return;
      }
      if (type === "chat.ask") {
        const prompt = String(msg.prompt ?? "").trim().slice(0, 2000);
        if (!prompt) { reply(false, "Empty prompt"); return; }
        nav.openChat(prompt);
        reply(true, { opened: true });
        return;
      }
      if (type === "action.run") {
        const actionId = String(msg.actionId ?? "");
        const action = detail.actions.find((a) => a.id === actionId);
        if (!action) { reply(false, "Unknown Space action."); return; }
        const rawInput = String(msg.input ?? "").trim().slice(0, 1000);
        const baseMsg = action.confirmMessage || `Confirm running "${action.label}" from Space "${detail.space.name}".`;
        const fullMsg = rawInput ? `${baseMsg}\n\nAdditional input from Space:\n"${rawInput}"` : baseMsg;
        void confirmDialog({
          title: action.confirmTitle || `Run ${action.label}?`,
          message: fullMsg,
          confirm: action.label,
          destructive: action.style === "destructive",
        }).then(async (ok) => {
          if (!ok) { reply(false, "Cancelled"); return; }
          try {
            const res = await executeSpaceAction(detail.space.id, action.id, rawInput || undefined);
            if (res.result === "open" && res.url && isSafeSpaceLink(res.url)) bridge.openExternal?.(res.url);
            if (res.result === "refreshed") void loadSpaceDetail(detail.space.id);
            if (res.message) toast(res.message);
            reply(true, res);
          } catch (err) {
            toast(`Action failed: ${(err as Error).message}`);
            reply(false, (err as Error).message);
          }
        });
      }
    };
    window.addEventListener("message", onMessage);
    return () => window.removeEventListener("message", onMessage);
  }, [detail.space.id, detail.space.name, detail.actions, token]);

  const onIframeLoad = () => {
    loadCountRef.current += 1;
    // If untrusted Space JS ever attempts to navigate or reload the iframe away from its initial document,
    // halt it with a manual Retry state (matching MCPApp.tsx) instead of looping automatic remounts.
    if (loadCountRef.current > 1) {
      loadedRef.current = false;
      setFrameError("This Space tried to leave its page and was stopped.");
      return;
    }
    loadedRef.current = true;
    const win = iframeRef.current?.contentWindow;
    if (!win) return;
    const rect = hostRef.current?.getBoundingClientRect();
    if (rect && rect.width > 0 && rect.height > 0) {
      win.postMessage({
        __cantripSpaceHost: true,
        token,
        type: "viewport",
        viewport: buildSpaceViewport(rect.width, rect.height),
      }, "*");
    }
    const latest = latestDetailRef.current;
    if (latest.stateRevision !== bakedStateRevRef.current) {
      bakedStateRevRef.current = latest.stateRevision;
      win.postMessage({ __cantripSpaceHost: true, token, type: "state", state: latest.state ?? {} }, "*");
    }
    if (latest.data !== bakedDataRef.current) {
      bakedDataRef.current = latest.data;
      win.postMessage({ __cantripSpaceHost: true, token, type: "data", data: latest.data ?? {} }, "*");
    }
  };

  return (
    <div ref={hostRef} class={`space-frame-host${props.compact ? " compact" : ""}`}>
      {frameError ? (
        <div class="space-frame-error" role="alert" data-id="space.frame.error">
          <Icon name="exclamationmark.triangle" size={20} class="orange" />
          <p class="muted">{frameError}</p>
          <button type="button" class="btn small primary" onClick={() => setRemountNonce((n) => n + 1)}>Retry</button>
        </div>
      ) : supportsIsolatedFrame && !frameSrc ? (
        <div class="space-full-loading" data-id="space.frame.loading">
          <span class="spinner" />
        </div>
      ) : (
        <iframe
          key={`${bundleKey}:${frameSrc ?? "srcdoc"}`}
          ref={iframeRef}
          class="space-iframe"
          title={`Interactive Space: ${detail.space.name}`}
          sandbox="allow-scripts"
          referrerPolicy="no-referrer"
          {...(supportsIsolatedFrame && frameSrc ? { src: frameSrc } : { srcDoc: html })}
          onLoad={onIframeLoad}
        />
      )}
    </div>
  );
}

/** Full-pane Interactive Space viewer shown in the center Detail column when expanded. */
export function SpaceFullView(props: { spaceID: string }): JSX.Element {
  const detail = spaceDetails.value.get(props.spaceID);
  const loadError = spaceDetailErrors.value.get(props.spaceID) ?? null;
  const loading = spaceDetailLoading.value.has(props.spaceID);
  const summary = homeSpaces.value.find((s) => s.id === props.spaceID);
  const [busy, setBusy] = useState(false);

  useEffect(() => {
    if (!spaceDetailLoading.peek().has(props.spaceID)) void loadSpaceDetail(props.spaceID);
  }, [props.spaceID]);

  if (!detail) {
    if (loadError && !loading) {
      return (
        <div class="space-full-error" role="alert" data-id="space.full.error">
          <Icon name="exclamationmark.triangle" size={24} class="orange" />
          <strong>Couldn't load {summary?.name ?? "Space"}</strong>
          <p class="muted">{loadError}</p>
          <div class="space-full-error-actions">
            <button type="button" class="btn primary" data-id="space.full.retry" onClick={() => void loadSpaceDetail(props.spaceID)}>
              <Icon name="arrow.clockwise" size={14} />
              <span>Retry</span>
            </button>
            <button type="button" class="btn" onClick={() => nav.closeSpace()}>Close</button>
          </div>
        </div>
      );
    }
    return (
      <div class="space-full-loading" data-id="space.full.loading">
        <span class="spinner" />
        <p class="muted">Loading Space…</p>
      </div>
    );
  }

  const accent = sanitizeAccentHex(detail.space.accent);

  async function onRefresh(): Promise<void> {
    setBusy(true);
    try { await triggerRefreshSpace(detail!.space.id); } catch (e) { toast(`Refresh failed: ${(e as Error).message}`); }
    finally { setBusy(false); }
  }

  async function onPin(): Promise<void> {
    try { await togglePinSpace(detail!.space.id, !detail!.space.pinned); } catch (e) { toast(`Pin failed: ${(e as Error).message}`); }
  }

  async function onDelete(): Promise<void> {
    const ok = await confirmDialog({
      title: `Delete "${detail!.space.name}"?`,
      message: "This removes the Space bundle and its saved state from the host.",
      confirm: "Delete Space",
      destructive: true,
    });
    if (!ok) return;
    try {
      await removeSpace(detail!.space.id);
      nav.closeSpace();
      toast(`Deleted Space "${detail!.space.name}".`);
    } catch (e) {
      toast(`Delete failed: ${(e as Error).message}`);
    }
  }

  async function onRunAction(action: SpaceAction): Promise<void> {
    const ok = await confirmDialog({
      title: action.confirmTitle || `Run ${action.label}?`,
      message: action.confirmMessage || `Confirm running "${action.label}"?`,
      confirm: action.label,
      destructive: action.style === "destructive",
    });
    if (!ok) return;
    try {
      const res = await executeSpaceAction(detail!.space.id, action.id);
      if (res.result === "open" && res.url && isSafeSpaceLink(res.url)) bridge.openExternal?.(res.url);
      if (res.result === "refreshed") void loadSpaceDetail(detail!.space.id);
      if (res.message) toast(res.message);
      void remote.refreshNow();
    } catch (e) {
      toast(`Action failed: ${(e as Error).message}`);
    }
  }

  return (
    <div class="space-full-view" data-id="space.full">
      <div class="space-full-bar">
        <div class="space-full-meta">
          <span class="space-badge" style={{ background: `${accent}24`, color: accent }}>
            <Icon name={symbolIcon(detail.space.icon) ?? "sparkles"} size={16} />
          </span>
          <div class="space-full-titles">
            <strong>{detail.space.name}</strong>
            {detail.space.subtitle ? <span class="muted">{detail.space.subtitle}</span> : null}
          </div>
        </div>
        <div class="space-full-controls">
          <button type="button" class="btn small" onClick={() => void onPin()} title={detail.space.pinned ? "Unpin from Inspector" : "Pin in Inspector"}>
            <Icon name={detail.space.pinned ? "pin.slash" : "pin"} size={14} />
            <span>{detail.space.pinned ? "Pinned" : "Pin"}</span>
          </button>
          <button type="button" class="btn small" disabled={busy} onClick={() => void onRefresh()} title="Refresh Space data">
            <Icon name="arrow.clockwise" size={14} class={busy ? "spin" : undefined} />
            <span>Refresh</span>
          </button>
          <button type="button" class="btn small danger" onClick={() => void onDelete()} title="Delete Space" aria-label="Delete Space">
            <Icon name="trash" size={14} />
          </button>
        </div>
      </div>

      {detail.actions.length > 0 ? (
        <div class="space-action-strip">
          {detail.actions.map((action) => (
            <button key={action.id} type="button" class={`btn small${action.style === "primary" || action.style === "prominent" ? " primary" : action.style === "destructive" ? " danger" : ""}`}
              onClick={() => void onRunAction(action)}>
              {action.symbol ? <Icon name={symbolIcon(action.symbol) ?? "bolt"} size={14} /> : null}
              <span>{action.label}</span>
            </button>
          ))}
        </div>
      ) : null}

      <SpaceFrame detail={detail} />
    </div>
  );
}

/** Main Home › Spaces section (keeps Spaces in its own primary tab instead of duplicating it in the Inspector). */
export function SpacesHomeView(): JSX.Element {
  const [query, setQuery] = useState("");
  const spaces = homeSpaces.value;
  const filtered = query.trim()
    ? spaces.filter((s) => `${s.name} ${s.subtitle ?? ""}`.toLowerCase().includes(query.trim().toLowerCase()))
    : spaces;
  const activeSpace = filtered.find((s) => s.id === nav.inspectorSpaceID.value) ?? filtered[0] ?? null;
  const activeID = activeSpace?.id ?? null;
  const detail = activeID ? spaceDetails.value.get(activeID) : null;
  const loadError = activeID ? spaceDetailErrors.value.get(activeID) ?? null : null;
  const loading = activeID ? spaceDetailLoading.value.has(activeID) : false;

  useEffect(() => {
    if (activeID && !spaceDetails.peek().has(activeID) && !spaceDetailLoading.peek().has(activeID)) {
      void loadSpaceDetail(activeID);
    }
  }, [activeID]);

  return (
    <div class="insp-spaces-wrap" data-id="home.spaces">
      <div class="insp-spaces-top">
        <div class="insp-search">
          <Icon name="magnifyingglass" size={14} />
          <input type="search" value={query} placeholder="Filter Spaces…" aria-label="Filter Spaces"
            onInput={(e) => setQuery((e.target as HTMLInputElement).value)} />
        </div>
        <button type="button" class="btn small primary" title="Ask Home to build a new Space" aria-label="New Space"
          onClick={() => nav.openChat("Build an interactive Cantrip Space for ")}>
          <Icon name="plus" size={14} />
        </button>
      </div>

      {filtered.length === 0 ? (
        spaces.length === 0 && spacesError.value ? (
          <div class="insp-space-error" role="alert" data-id="home.spaces.error">
            <Icon name="exclamationmark.triangle" size={18} class="orange" />
            <p class="insp-space-error-msg">{spacesError.value}</p>
            <button type="button" class="btn small primary" data-id="home.spaces.retry" onClick={() => void refreshSpaces()}>
              <Icon name="arrow.clockwise" size={12} />
              <span>Retry</span>
            </button>
          </div>
        ) : (
          <div class="insp-empty padded">
            {query.trim()
              ? "No Spaces match your filter."
              : spacesSupported.value
                ? "No interactive Spaces yet. Click + to ask Home to build a dashboard, tracker, or tool."
                : "This host doesn't expose Interactive Spaces yet."}
          </div>
        )
      ) : (
        <>
          <div class="insp-space-pills">
            {filtered.map((sp) => {
              const accent = sanitizeAccentHex(sp.accent);
              const selected = sp.id === activeID;
              return (
                <button key={sp.id} type="button" class={`insp-space-pill${selected ? " selected" : ""}`}
                  style={selected ? { borderColor: accent } : undefined}
                  onClick={() => {
                    nav.inspectorSpaceID.value = sp.id;
                    if (sp.id === activeID && !spaceDetailLoading.peek().has(sp.id)) void loadSpaceDetail(sp.id);
                  }}>
                  <Icon name={symbolIcon(sp.icon) ?? "sparkles"} size={12} />
                  <span>{sp.name}</span>
                </button>
              );
            })}
          </div>
          {activeID ? (
            <div class="insp-space-preview">
              <div class="insp-space-preview-bar">
                <span class="insp-space-preview-title">{detail?.space.name ?? activeSpace?.name ?? "Loading…"}</span>
                <button type="button" class="insp-link-btn" onClick={() => nav.openSpace(activeID)}>
                  <Icon name="arrow.up.left.and.arrow.down.right" size={12} />
                  <span>Expand</span>
                </button>
              </div>
              {detail ? (
                <SpaceFrame detail={detail} compact />
              ) : loadError && !loading ? (
                <div class="insp-space-error" role="alert" data-id="home.space.error">
                  <Icon name="exclamationmark.triangle" size={18} class="orange" />
                  <p class="insp-space-error-msg">{loadError}</p>
                  <button type="button" class="btn small primary" data-id="home.space.retry" onClick={() => void loadSpaceDetail(activeID)}>
                    <Icon name="arrow.clockwise" size={12} />
                    <span>Retry</span>
                  </button>
                </div>
              ) : (
                <div class="insp-empty padded" data-id="home.space.loading">Loading Space…</div>
              )}
            </div>
          ) : null}
        </>
      )}
    </div>
  );
}
