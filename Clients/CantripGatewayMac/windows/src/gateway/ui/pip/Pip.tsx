// Pip on a <canvas>: CantripMascotView for the Windows app. Animates at ~30 fps like the Mac's
// TimelineView, pauses while hidden or scrolled away, and holds a still pose for reduced motion.
import type { JSX } from "preact";
import { useLayoutEffect, useRef } from "preact/hooks";
import { CELEBRATION_DURATION, drawMascot, isBusy, spriteFrameForMood, type MascotMood, type OutfitID } from "./mascot";
import { personalMascot } from "../../state/privateMascot";
import { personalMascotEnabled } from "./prefs";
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
  /** Private Local sessions never render custom host mascot packs; they use `privateMascot` or a built-in look. */
  isLocalPrivate?: boolean;
  /** When false, renders only the mascot character with a transparent background (no circle, border, or shadow). */
  background?: boolean;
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

/** Decorative: the caller labels the control that hosts Pip. */
export function Pip(props: PipProps): JSX.Element {
  // Subscribe to host mascot & personal preference signals when rendering live avatar.
  void hostMascotProfile.value;
  void hostMascotCatalog.value;
  const personalEnabled = personalMascotEnabled.value;
  const spriteEntry = hostMascotSpriteBitmap.value;
  const previewMap = hostMascotSpriteMap.value;
  const rawHostPack = props.dynamicPack ?? (props.personal === false ? null : activeHostMascotSummary());
  const activeHostIsCustom = Boolean(rawHostPack && !rawHostPack.builtIn && rawHostPack.id !== "personal");
  const isLocal = Boolean(props.isLocalPrivate);
  const hostPack = isLocal
    ? (rawHostPack?.id === "luma" ? rawHostPack : null)
    : rawHostPack;
  const rawPersonalPack = props.personal === false ? null : personalMascot.value.pack;
  const pack = rawPersonalPack && (personalEnabled || (isLocal && activeHostIsCustom))
    ? rawPersonalPack
    : null;
  const hostSprite = isLocal
    ? null
    : props.dynamicPack
      ? (previewMap[props.dynamicPack.id]?.bitmap ?? null)
      : (props.personal === false ? null : (spriteEntry && hostPack && spriteEntry.id === hostPack.id ? spriteEntry.bitmap : null));
  const hostSpriteBitmaps = isLocal || props.dynamicPack || props.personal === false
    ? null
    : (spriteEntry && hostPack && spriteEntry.id === hostPack.id ? (spriteEntry.bitmaps ?? null) : null);
  const canvasRef = useRef<HTMLCanvasElement>(null);
  const live = useRef<Live>({ ...props, pack, hostPack, hostSprite, hostSpriteBitmaps, celebrationStart: null });
  const refresh = useRef<() => void>(() => {});
  const previousMood = useRef(props.mood);
  const previousPack = useRef(pack);
  Object.assign(live.current, {
    mood: props.mood, outfit: props.outfit, size: props.size, frameTime: props.frameTime,
    background: props.background, isLocalPrivate: props.isLocalPrivate,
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
      const showBg = state.background !== false;
      const options = {
        mood: state.mood,
        outfit: state.outfit,
        size,
        time: state.frameTime ?? (motion ? Date.now() / 1000 : 1),
        reduceMotion: !motion && state.frameTime === undefined,
        celebration,
        background: showBg,
      };
      const activeSprite = spriteFrameForMood(state.mood, options.time, state.hostSpriteBitmaps, state.hostSprite);
      if (activeSprite && state.hostPack?.kind === "sprite") {
        const pal = state.hostPack.palette;
        ctx.save();
        if (showBg) {
          ctx.beginPath();
          ctx.arc(size / 2, size / 2, size / 2, 0, Math.PI * 2);
          const bg = ctx.createRadialGradient(size * 0.5, size * 0.5, 0, size * 0.5, size * 0.5, size * 0.55);
          bg.addColorStop(0, pal?.bgTop ?? (dark.matches ? "#1f1836" : "#efeaff"));
          bg.addColorStop(1, pal?.bgBottom ?? (dark.matches ? "#000000" : "#dcd4f8"));
          ctx.fillStyle = bg;
          ctx.fill();
          ctx.clip();
        }
        const ar = activeSprite.width && activeSprite.height
          ? activeSprite.width / activeSprite.height
          : 1;
        const fit = showBg ? 1 : 0.94;
        const dw = (ar >= 1 ? size : size * ar) * fit;
        const dh = (ar >= 1 ? size / ar : size) * fit;
        if (!showBg && !options.reduceMotion && state.mood === "thinking") {
          ctx.translate(size / 2, size / 2);
          ctx.rotate(0.055 * Math.sin(options.time * 2.2));
          ctx.drawImage(activeSprite, -dw / 2, -dh / 2, dw, dh);
        } else {
          ctx.drawImage(activeSprite, (size - dw) / 2, (size - dh) / 2, dw, dh);
        }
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
  }, [props.mood, props.outfit, props.size, props.frameTime, props.background, props.isLocalPrivate, pack, hostPack, hostSprite, hostSpriteBitmaps]);

  return (
    <canvas
      ref={canvasRef}
      class={props.class}
      aria-hidden="true"
      style={{
        display: "block",
        width: `${props.size}px`,
        height: `${props.size}px`,
        ...(props.background === false ? {} : {
          // `.shadow(color: .black.opacity(0.2), radius: 8, y: 3)`, following the drawn circle's edge.
          filter: "drop-shadow(0 3px 8px rgba(0, 0, 0, 0.2))",
        }),
      }}
    />
  );
}
