// Pip on a <canvas>: CantripMascotView for the Windows app. Animates at ~30 fps like the Mac's
// TimelineView, pauses while hidden or scrolled away, and holds a still pose for reduced motion.
import type { JSX } from "preact";
import { useLayoutEffect, useRef } from "preact/hooks";
import { CELEBRATION_DURATION, drawMascot, isBusy, type MascotMood, type OutfitID } from "./mascot";
import { personalMascot } from "../../state/privateMascot";
import {
  activeHostMascotSummary,
  drawDynamicHostMascot,
  hostMascotCatalog,
  hostMascotProfile,
  hostMascotSpriteBitmap,
  hostMascotSpriteMap,
} from "../../state/hostMascot";
import type { HostMascotSummary } from "../../api/types";
import { drawPrivateMascot, type PrivateMascotPack } from "./privateMascot";

const FRAME_INTERVAL = 1000 / 30;

export interface PipProps {
  mood: MascotMood;
  outfit: OutfitID;
  /** Width and height in CSS px (the Mac sidebar uses 88 inside a 96 frame). */
  size: number;
  class?: string;
  /** Renders one deterministic frame at this time (seconds), like Swift's `frameTime`, for previews. */
  frameTime?: number;
  /** Outfit thumbnails always opt out. */
  personal?: boolean;
  /** Explicit host dynamic mascot preview card. */
  dynamicPack?: HostMascotSummary;
}

interface Live extends PipProps {
  pack: PrivateMascotPack | null;
  hostPack: HostMascotSummary | null;
  hostSprite: ImageBitmap | null;
  hostSpriteBitmaps: Record<string, ImageBitmap> | null;
  /** `performance.now()` when the current celebration hop started. */
  celebrationStart: number | null;
}

function spriteFrameForMood(
  mood: MascotMood,
  time: number,
  bitmaps: Record<string, ImageBitmap> | null,
  fallback: ImageBitmap | null,
): ImageBitmap | null {
  if (!bitmaps) return fallback;
  if (mood === "sleeping") return bitmaps.sleeping ?? bitmaps.idle ?? fallback;
  if (mood === "listening") return bitmaps.listening ?? bitmaps.idle ?? fallback;
  if (mood === "speaking") return bitmaps.speaking ?? bitmaps.idle ?? fallback;
  if (mood === "thinking" || mood === "searching" || mood === "running" || mood === "editing") {
    return bitmaps.thinking ?? bitmaps.idle ?? fallback;
  }
  const blinkPhase = ((time % 4.6) + 4.6) % 4.6;
  if (blinkPhase > 4.35 && bitmaps.blink) return bitmaps.blink;
  return bitmaps.idle ?? fallback;
}

/** Decorative: the caller labels the control that hosts Pip. */
export function Pip(props: PipProps): JSX.Element {
  const pack = props.personal === false ? null : personalMascot.value.pack;
  // Subscribe to host mascot signals when rendering live avatar
  void hostMascotProfile.value;
  void hostMascotCatalog.value;
  const spriteEntry = hostMascotSpriteBitmap.value;
  const previewMap = hostMascotSpriteMap.value;
  const hostPack = props.dynamicPack ?? (props.personal === false ? null : activeHostMascotSummary());
  const hostSprite = props.dynamicPack
    ? (previewMap[props.dynamicPack.id]?.bitmap ?? null)
    : (props.personal === false ? null : (spriteEntry && hostPack && spriteEntry.id === hostPack.id ? spriteEntry.bitmap : null));
  const hostSpriteBitmaps = props.dynamicPack || props.personal === false
    ? null
    : (spriteEntry && hostPack && spriteEntry.id === hostPack.id ? (spriteEntry.bitmaps ?? null) : null);
  const canvasRef = useRef<HTMLCanvasElement>(null);
  const live = useRef<Live>({ ...props, pack, hostPack, hostSprite, hostSpriteBitmaps, celebrationStart: null });
  const refresh = useRef<() => void>(() => {});
  const previousMood = useRef(props.mood);
  const previousPack = useRef(pack);
  Object.assign(live.current, {
    mood: props.mood, outfit: props.outfit, size: props.size, frameTime: props.frameTime,
    pack, hostPack, hostSprite, hostSpriteBitmaps,
  });

  useLayoutEffect(() => {
    const canvas = canvasRef.current;
    const ctx = canvas?.getContext("2d");
    if (!canvas || !ctx) return;
    const reducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)");
    const dark = window.matchMedia("(prefers-color-scheme: dark)");
    let onScreen = true;
    let frame = 0;
    let lastDraw = -Infinity;
    let celebrationTimer: ReturnType<typeof setTimeout> | undefined;

    /** Swift's `animates`: a live clock, not a pinned frame or Reduce Motion. */
    const animates = () => live.current.frameTime === undefined && !reducedMotion.matches;
    const running = () => animates() && onScreen && !document.hidden;

    const paint = () => {
      const state = live.current;
      const size = Math.max(1, state.size);
      const pixels = Math.max(1, Math.round(size * (window.devicePixelRatio || 1)));
      if (canvas.width !== pixels || canvas.height !== pixels) {
        canvas.width = pixels;
        canvas.height = pixels;
      }
      let celebration: number | null = null;
      if (state.celebrationStart !== null) {
        const elapsed = Math.max(0, (performance.now() - state.celebrationStart) / 1000);
        if (elapsed < CELEBRATION_DURATION) celebration = elapsed;
        else state.celebrationStart = null;
      }
      const motion = animates();
      ctx.setTransform(1, 0, 0, 1, 0, 0);
      ctx.clearRect(0, 0, pixels, pixels);
      ctx.setTransform(pixels / size, 0, 0, pixels / size, 0, 0);
      const options = {
        mood: state.mood,
        outfit: state.outfit,
        size,
        time: state.frameTime ?? (motion ? Date.now() / 1000 : 1),
        reduceMotion: !motion && state.frameTime === undefined,
        celebration,
      };
      const activeSprite = spriteFrameForMood(state.mood, time, state.hostSpriteBitmaps, state.hostSprite);
      if (activeSprite && state.hostPack?.kind === "sprite") {
        const pal = state.hostPack.palette;
        ctx.save();
        ctx.beginPath();
        ctx.arc(size / 2, size / 2, size / 2, 0, Math.PI * 2);
        const bg = ctx.createRadialGradient(size * 0.5, size * 0.5, 0, size * 0.5, size * 0.5, size * 0.55);
        bg.addColorStop(0, pal?.bgTop ?? (dark.matches ? "#1f1836" : "#efeaff"));
        bg.addColorStop(1, pal?.bgBottom ?? (dark.matches ? "#000000" : "#dcd4f8"));
        ctx.fillStyle = bg;
        ctx.fill();
        ctx.clip();
        const ar = activeSprite.width && activeSprite.height
          ? activeSprite.width / activeSprite.height
          : 1;
        const dw = ar >= 1 ? size : size * ar;
        const dh = ar >= 1 ? size / ar : size;
        ctx.drawImage(activeSprite, (size - dw) / 2, (size - dh) / 2, dw, dh);
        ctx.restore();
      } else if (state.hostPack && (state.hostPack.kind === "vector" || state.hostPack.id === "luma")) {
        drawDynamicHostMascot(ctx, state.hostPack, options);
      } else if (state.pack) drawPrivateMascot(ctx, state.pack, { ...options, dark: dark.matches });
      else drawMascot(ctx, options);
    };

    const tick = (now: number) => {
      frame = 0;
      if (!running()) return;
      if (now - lastDraw >= FRAME_INTERVAL - 2) {
        lastDraw = now;
        paint();
      }
      frame = requestAnimationFrame(tick);
    };

    const update = () => {
      if (running()) {
        if (!frame) frame = requestAnimationFrame(tick);
        return;
      }
      if (frame) cancelAnimationFrame(frame);
      frame = 0;
    };

    refresh.current = () => {
      if (!animates() || !document.hidden) {
        paint();
        lastDraw = performance.now();
      }
      // A still pose shows the celebration's happy face until it ends, as the paused TimelineView does.
      clearTimeout(celebrationTimer);
      if (!animates() && live.current.celebrationStart !== null) {
        celebrationTimer = setTimeout(paint, CELEBRATION_DURATION * 1000 + 20);
      }
      update();
    };

    const observer = typeof IntersectionObserver === "function"
      ? new IntersectionObserver((entries) => {
        const entry = entries[entries.length - 1];
        if (!entry) return;
        const wasOnScreen = onScreen;
        onScreen = entry.isIntersecting;
        if (onScreen && !wasOnScreen) refresh.current();
        else update();
      })
      : null;
    observer?.observe(canvas);
    const onVisibility = () => (document.hidden ? update() : refresh.current());
    const onMotionChange = () => refresh.current();
    // Moving between displays changes devicePixelRatio, which fires a resize.
    const onResize = () => {
      const pixels = Math.max(1, Math.round(Math.max(1, live.current.size) * (window.devicePixelRatio || 1)));
      if (canvas.width !== pixels) refresh.current();
    };
    document.addEventListener("visibilitychange", onVisibility);
    reducedMotion.addEventListener("change", onMotionChange);
    dark.addEventListener("change", onMotionChange);
    window.addEventListener("resize", onResize);
    refresh.current();

    return () => {
      if (frame) cancelAnimationFrame(frame);
      clearTimeout(celebrationTimer);
      observer?.disconnect();
      document.removeEventListener("visibilitychange", onVisibility);
      reducedMotion.removeEventListener("change", onMotionChange);
      dark.removeEventListener("change", onMotionChange);
      window.removeEventListener("resize", onResize);
      refresh.current = () => {};
    };
  }, []);

  useLayoutEffect(() => {
    if (pack !== previousPack.current) {
      previousPack.current = pack;
      live.current.celebrationStart = null;
      const canvas = canvasRef.current;
      if (canvas) canvas.getContext("2d")?.clearRect(0, 0, canvas.width, canvas.height);
    }
    const previous = previousMood.current;
    previousMood.current = props.mood;
    // Finishing a turn earns a hop: a busy mood settling back to idle.
    if (previous !== props.mood && isBusy(previous) && props.mood === "idle") {
      live.current.celebrationStart = performance.now();
    }
    refresh.current();
  }, [props.mood, props.outfit, props.size, props.frameTime, pack]);

  return (
    <canvas
      ref={canvasRef}
      class={props.class}
      aria-hidden="true"
      style={{
        display: "block",
        width: `${props.size}px`,
        height: `${props.size}px`,
        // `.shadow(color: .black.opacity(0.2), radius: 8, y: 3)`, following the drawn circle's edge.
        filter: "drop-shadow(0 3px 8px rgba(0, 0, 0, 0.2))",
      }}
    />
  );
}
