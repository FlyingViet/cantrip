// Live view of the Mac's agent-only Chrome under an active reply while it is using browser tools
// (`activity.browser`), matching the iOS/Mac card: live while browsing is active and automatically
// hidden once the agent finishes browsing or the reply ends. Click for a larger view. View only.
import { signal } from "@preact/signals";
import type { JSX } from "preact";
import { useEffect, useRef, useState } from "preact/hooks";
import { browserFrame } from "../../api/client";
import type { BrowserFrame } from "../../api/types";
import { Spinner } from "../kit";
import { isBrowserInactiveError, nextFrameDelay } from "./browserPreviewLogic";
export { latestBrowserActivityKey, showsBrowserPreview, usesBrowser } from "./browserPreviewLogic";

const viewerOpen = signal(false);

function frameURL(frame: BrowserFrame): string {
  return `data:image/jpeg;base64,${frame.data}`;
}

/** The picture's URL once it's decoded, so swapping it in shows it straight away. */
async function decoded(frame: BrowserFrame): Promise<string> {
  const url = frameURL(frame);
  const image = new Image();
  image.src = url;
  try {
    await image.decode();
  } catch {
    // Shown anyway; the browser decodes it on paint.
  }
  return url;
}

export function BrowserCard(props: { live: boolean; activityKey?: string }): JSX.Element | null {
  const ref = useRef<HTMLButtonElement>(null);
  const [frame, setFrame] = useState<BrowserFrame | null>(null);
  const [src, setSrc] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [inactive, setInactive] = useState(false);

  useEffect(() => {
    if (!props.live) {
      setInactive(true);
      return;
    }
    setInactive(false);
    let visible = true;
    let stopped = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const observer = new IntersectionObserver((entries) => { visible = entries.some((entry) => entry.isIntersecting); });
    let observed: HTMLButtonElement | null = null;
    const syncObserver = () => {
      if (ref.current && ref.current !== observed) {
        if (observed) observer.unobserve(observed);
        observer.observe(ref.current);
        observed = ref.current;
      }
    };
    let loaded = false;
    let seq: number | undefined;
    const tick = async () => {
      if (stopped) return;
      syncObserver();
      let delay = 900;
      if ((visible || !loaded) && !document.hidden && !viewerOpen.value) {
        try {
          const next = await browserFrame(560 * (window.devicePixelRatio || 1), loaded ? seq : undefined);
          if (stopped) return;
          if (!next.active) {
            setInactive(true);
            setFrame(null);
            setSrc(null);
            setError(null);
            return;
          }
          if (!loaded || next.seq === undefined || next.seq !== seq) {
            const url = await decoded(next);
            if (stopped) return;
            setSrc(url);
          }
          setFrame(next);
          setError(null);
          loaded = true;
          seq = next.seq;
          delay = nextFrameDelay(next.seq, 900);
        } catch (failure) {
          seq = undefined;
          if (stopped) return;
          if (isBrowserInactiveError(failure)) {
            setInactive(true);
            setFrame(null);
            setSrc(null);
            setError(null);
            return;
          }
          if (!loaded) setError(failure instanceof Error ? failure.message : "The agent browser isn't available.");
        }
      }
      timer = setTimeout(tick, delay);
    };
    timer = setTimeout(tick, 50);
    return () => { stopped = true; clearTimeout(timer); observer.disconnect(); };
  }, [props.live, props.activityKey ?? ""]);

  if (!props.live || inactive || (!src && !error)) return null;
  const caption = frame ? (frame.title || frame.url) : "";
  return (
    <figure class="browser-card">
      <button ref={ref} type="button" onClick={() => { viewerOpen.value = true; }}
        aria-label={props.live ? "Agent browser, live. Open a larger view" : "Agent browser. Open a larger view"}>
        {src ? <img src={src} alt="" /> : <span class="browser-empty">{error}</span>}
        <span class={`browser-badge${props.live ? " live" : ""}`}>{props.live ? "Live" : "Agent Chrome"}</span>
      </button>
      {caption ? <figcaption>{caption}</figcaption> : null}
    </figure>
  );
}

/** Larger live view that follows the page as it changes. Escape or Done closes it. Mounted once in App. */
export function BrowserViewer(): JSX.Element | null {
  const open = viewerOpen.value;
  const [frame, setFrame] = useState<BrowserFrame | null>(null);
  const [src, setSrc] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [ended, setEnded] = useState(false);

  useEffect(() => {
    if (!open) return;
    setEnded(false);
    let stopped = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let seq: number | undefined;
    const tick = async () => {
      if (stopped) return;
      let delay = 1000;
      if (!document.hidden) {
        try {
          const next = await browserFrame(window.innerWidth * (window.devicePixelRatio || 1), seq);
          if (stopped) return;
          if (next.seq === undefined || next.seq !== seq) {
            const url = await decoded(next);
            if (stopped) return;
            setSrc(url);
          }
          setFrame(next);
          setError(null);
          if (!next.active) {
            setEnded(true);
            return;
          }
          seq = next.seq;
          delay = nextFrameDelay(next.seq, 350);
        } catch (failure) {
          seq = undefined;
          if (stopped) return;
          if (isBrowserInactiveError(failure)) {
            setEnded(true);
            setError((prev) => prev ?? "The agent browser session has ended.");
            return;
          }
          setError(failure instanceof Error ? failure.message : "The agent browser isn't available.");
        }
      }
      timer = setTimeout(tick, delay);
    };
    const onKey = (event: KeyboardEvent) => { if (event.key === "Escape") { event.stopPropagation(); viewerOpen.value = false; } };
    window.addEventListener("keydown", onKey, true);
    void tick();
    return () => { stopped = true; clearTimeout(timer); window.removeEventListener("keydown", onKey, true); setFrame(null); setSrc(null); setError(null); setEnded(false); };
  }, [open]);

  if (!open) return null;
  return (
    <div class="browser-viewer" role="dialog" aria-modal="true" aria-label="Agent browser">
      <div class="browser-viewer-top">
        <span class="browser-viewer-title">{frame?.title || "Agent Chrome"}</span>
        <button type="button" class="primary" onClick={() => { viewerOpen.value = false; }}>Done</button>
      </div>
      <div class="browser-viewer-stage">
        {src ? <img src={src} alt="Live view of the agent browser" /> : error ? <span class="browser-empty">{error}</span> : <Spinner />}
      </div>
      {frame ? (
        <div class="browser-viewer-bottom">
          <span class={`browser-badge${!ended && frame.active ? " live" : ""}`}>{!ended && frame.active ? "Live" : "Agent Chrome"}</span>
          <span class="browser-viewer-url">{ended ? "Browser session ended" : frame.url}</span>
        </div>
      ) : null}
    </div>
  );
}
