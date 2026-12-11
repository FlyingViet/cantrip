// Sandboxed Interactive Space frame & full-pane Space view (matching CantripHomeSpaces.swift).
import type { JSX } from "preact";
import { useEffect, useMemo, useRef, useState } from "preact/hooks";
import type { SpaceAction, SpaceDetail } from "../../api/agentsAndSpaces";
import { bridge } from "../../bridge";
import {
  executeSpaceAction,
  loadSpaceDetail,
  removeSpace,
  saveSpaceState,
  spaceDetails,
  togglePinSpace,
  triggerRefreshSpace,
} from "../../state/agentsAndSpaces";
import * as nav from "../../state/nav";
import * as remote from "../../state/remote";
import { Icon, symbolIcon } from "../icons";
import { confirmDialog, toast } from "../kit";
import { buildSpaceDocument, isSafeSpaceLink, sanitizeAccentHex } from "./spaceKit";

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
  const loadCountRef = useRef(0);
  const stateRevRef = useRef(detail.stateRevision);
  stateRevRef.current = detail.stateRevision;

  const bundleKey = `${detail.space.id}:${detail.bundle?.revision ?? ""}:${(detail.bundle?.html ?? "").length}:${(detail.bundle?.js ?? "").length}:${remountNonce}`;
  const { token, srcDoc } = useMemo(() => {
    loadCountRef.current = 0;
    const t = randomChannelToken();
    const rect = hostRef.current?.getBoundingClientRect();
    const w = rect?.width || (props.compact ? 300 : 800);
    const h = rect?.height || (props.compact ? 420 : 600);
    return { token: t, srcDoc: buildSpaceDocument(detail, t, { width: w, height: h }) };
  }, [bundleKey]);

  useEffect(() => {
    const win = iframeRef.current?.contentWindow;
    if (!win) return;
    win.postMessage({ __cantripSpaceHost: true, token, type: "state", state: detail.state ?? {} }, "*");
  }, [detail.stateRevision, token]);

  useEffect(() => {
    const win = iframeRef.current?.contentWindow;
    if (!win) return;
    win.postMessage({ __cantripSpaceHost: true, token, type: "data", data: detail.data ?? {} }, "*");
  }, [detail.space.refreshedAt, detail.space.updatedAt, token]);

  useEffect(() => {
    const el = hostRef.current;
    if (!el || typeof ResizeObserver === "undefined") return;
    const ro = new ResizeObserver((entries) => {
      const box = entries[0]?.contentRect;
      const win = iframeRef.current?.contentWindow;
      if (!box || !win) return;
      const width = Math.max(240, Math.round(box.width));
      const height = Math.max(200, Math.round(box.height));
      win.postMessage({
        __cantripSpaceHost: true,
        token,
        type: "viewport",
        viewport: {
          width,
          height,
          device: "windows",
          posture: width >= 600 ? "unfolded" : "compact",
          orientation: width > height ? "landscape" : "portrait",
          layout: width >= 600 ? "wide" : "single",
          safeArea: { top: 0, bottom: 0, left: 0, right: 0 },
        },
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
        const prompt = String(msg.prompt ?? "").trim();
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

  return (
    <div ref={hostRef} class={`space-frame-host${props.compact ? " compact" : ""}`}>
      <iframe
        key={bundleKey}
        ref={iframeRef}
        class="space-iframe"
        title={`Interactive Space: ${detail.space.name}`}
        sandbox="allow-scripts"
        referrerPolicy="no-referrer"
        srcDoc={srcDoc}
        onLoad={() => {
          loadCountRef.current += 1;
          // If untrusted Space JS ever attempts to navigate the iframe away from its initial srcDoc, reset it.
          if (loadCountRef.current > 1) setRemountNonce((n) => n + 1);
        }}
      />
    </div>
  );
}

/** Full-pane Interactive Space viewer shown in the center Detail column when expanded. */
export function SpaceFullView(props: { spaceID: string }): JSX.Element {
  const detail = spaceDetails.value.get(props.spaceID);
  const [busy, setBusy] = useState(false);

  useEffect(() => {
    void loadSpaceDetail(props.spaceID);
  }, [props.spaceID]);

  if (!detail) {
    return (
      <div class="space-full-loading">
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
            <button key={action.id} type="button" class={`btn small${action.style === "primary" ? " primary" : action.style === "destructive" ? " danger" : ""}`}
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
