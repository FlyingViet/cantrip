import type { HostMascotPalette, HostMascotSummary } from "../../api/types";
import type { MascotMood } from "./mascot";

export const LUMA_PALETTE: HostMascotPalette = {
  bgTop: "#192842",
  bgBottom: "#000000",
  primary: "#F5F1FF",
  secondary: "#7C63E6",
  accent: "#5CE8DC",
  eye: "#5CE8DC",
  cheek: "#FF7EB3",
  ink: "#181233",
};

/** Renders Concept C ("Luma") or any dynamic host vector mascot onto a square Canvas 2D. */
export function drawDynamicHostMascot(
  ctx: CanvasRenderingContext2D,
  pack: HostMascotSummary,
  options: { mood: MascotMood; size: number; time: number; reduceMotion: boolean; celebration: number | null; background?: boolean },
): void {
  const { mood, size, time, reduceMotion, celebration } = options;
  const showBg = options.background !== false;
  const pal = pack.palette ?? LUMA_PALETTE;
  const spec = pack.vectorSpec ?? {
    archetype: "spiritFox", earStyle: "tallFox", eyeStyle: "luminous",
    tailStyle: "waveFox", markStyle: "diamondRune", accessory: "none",
  };
  const t = reduceMotion ? 1 : time;
  const breathe = reduceMotion ? 0 : Math.sin((t * 2 * Math.PI) / 3.2);
  const hop = !reduceMotion && celebration !== null ? Math.abs(Math.sin((celebration / 1.2) * 2 * Math.PI)) * 0.055 : 0;
  const tilt = reduceMotion ? 0 : (mood === "thinking" ? 0.06 : 0.025) * Math.sin(t * 2);

  ctx.save();
  if (showBg) {
    ctx.beginPath();
    ctx.arc(size / 2, size / 2, size / 2, 0, Math.PI * 2);
    const bg = ctx.createRadialGradient(size * 0.5, size * 0.5, 0, size * 0.5, size * 0.5, size * 0.55);
    bg.addColorStop(0, pal.bgTop);
    bg.addColorStop(1, pal.bgBottom);
    ctx.fillStyle = bg;
    ctx.fill();
    ctx.clip();
  }

  const scale = size / (showBg ? 220 : 248);
  ctx.translate(size / 2, size * ((showBg ? 0.52 : 0.54) - hop));
  ctx.rotate(tilt);
  ctx.scale(1 - breathe * 0.01, 1 + breathe * 0.012);
  ctx.translate(-105 * scale, -134 * scale);

  const px = (x: number) => x * scale;
  const py = (y: number) => y * scale;

  // Ears
  if (spec.earStyle === "tallFox" || spec.earStyle === "cat" || spec.earStyle === "tuftedOwl") {
    for (const side of [-1, 1]) {
      const cx = (x: number) => px(105 + side * (x - 105));
      ctx.beginPath();
      ctx.moveTo(cx(180), py(108));
      ctx.quadraticCurveTo(cx(196), py(40), cx(175), py(22));
      ctx.quadraticCurveTo(cx(144), py(36), cx(124), py(84));
      ctx.closePath();
      ctx.fillStyle = pal.primary;
      ctx.fill();
      ctx.beginPath();
      ctx.moveTo(cx(171), py(94));
      ctx.quadraticCurveTo(cx(182), py(48), cx(169), py(36));
      ctx.quadraticCurveTo(cx(150), py(46), cx(136), py(82));
      ctx.closePath();
      ctx.fillStyle = pal.accent;
      ctx.fill();
    }
  } else if (spec.earStyle === "antenna") {
    ctx.strokeStyle = pal.secondary;
    ctx.lineWidth = px(5);
    ctx.lineCap = "round";
    ctx.beginPath();
    ctx.moveTo(px(105), py(66));
    ctx.lineTo(px(105), py(34));
    ctx.stroke();
    ctx.beginPath();
    ctx.arc(px(105), py(28), px(9), 0, Math.PI * 2);
    ctx.fillStyle = pal.accent;
    ctx.fill();
  }

  // Head
  const headGrad = ctx.createLinearGradient(0, py(64), 0, py(200));
  headGrad.addColorStop(0, pal.primary);
  headGrad.addColorStop(1, pal.secondary);
  ctx.beginPath();
  ctx.ellipse(px(105), py(134), px(74), py(64), 0, 0, Math.PI * 2);
  ctx.fillStyle = headGrad;
  ctx.fill();

  // Forehead diamond rune
  ctx.beginPath();
  ctx.moveTo(px(105), py(82));
  ctx.lineTo(px(111), py(93));
  ctx.lineTo(px(105), py(102));
  ctx.lineTo(px(99), py(93));
  ctx.closePath();
  ctx.fillStyle = pal.accent;
  ctx.fill();

  // Eyes
  const closed = mood === "sleeping" || (!reduceMotion && ((t % 4.5) + 4.5) % 4.5 > 4.35);
  for (const ex of [72, 138]) {
    if (mood === "speaking" || celebration !== null) {
      ctx.beginPath();
      ctx.moveTo(px(ex - 16), py(136));
      ctx.quadraticCurveTo(px(ex), py(116), px(ex + 16), py(136));
      ctx.strokeStyle = pal.ink;
      ctx.lineWidth = px(6.5);
      ctx.lineCap = "round";
      ctx.stroke();
    } else if (closed) {
      ctx.beginPath();
      ctx.moveTo(px(ex - 14), py(134));
      ctx.quadraticCurveTo(px(ex), py(142), px(ex + 14), py(134));
      ctx.strokeStyle = pal.ink;
      ctx.lineWidth = px(5);
      ctx.lineCap = "round";
      ctx.stroke();
    } else {
      ctx.beginPath();
      ctx.ellipse(px(ex), py(134), px(15.5), py(18.5), 0, 0, Math.PI * 2);
      ctx.fillStyle = pal.ink;
      ctx.fill();
      ctx.beginPath();
      ctx.ellipse(px(ex), py(136), px(11), py(13), 0, 0, Math.PI * 2);
      ctx.fillStyle = pal.eye;
      ctx.fill();
      ctx.beginPath();
      ctx.arc(px(ex), py(134), px(6), 0, Math.PI * 2);
      ctx.fillStyle = pal.ink;
      ctx.fill();
      ctx.beginPath();
      ctx.arc(px(ex + 5), py(126), px(4.5), 0, Math.PI * 2);
      ctx.fillStyle = "#ffffff";
      ctx.fill();
    }
  }

  // Nose & mouth
  ctx.beginPath();
  ctx.moveTo(px(99), py(155));
  ctx.lineTo(px(111), py(155));
  ctx.lineTo(px(105), py(162));
  ctx.closePath();
  ctx.fillStyle = pal.ink;
  ctx.fill();

  if (mood === "speaking") {
    ctx.beginPath();
    ctx.ellipse(px(105), py(172), px(12), py(9.5), 0, 0, Math.PI * 2);
    ctx.fillStyle = pal.ink;
    ctx.fill();
    ctx.beginPath();
    ctx.ellipse(px(105), py(176), px(7), py(4), 0, 0, Math.PI * 2);
    ctx.fillStyle = pal.cheek;
    ctx.fill();
  } else {
    ctx.beginPath();
    ctx.moveTo(px(93), py(168));
    ctx.quadraticCurveTo(px(99), py(175), px(105), py(168));
    ctx.quadraticCurveTo(px(111), py(175), px(117), py(168));
    ctx.strokeStyle = pal.ink;
    ctx.lineWidth = px(3);
    ctx.lineCap = "round";
    ctx.stroke();
  }

  // Tail wave
  ctx.beginPath();
  ctx.moveTo(px(36), py(216));
  ctx.quadraticCurveTo(px(105), py(198), px(174), py(216));
  ctx.strokeStyle = pal.accent;
  ctx.lineWidth = px(9);
  ctx.lineCap = "round";
  ctx.stroke();

  if (mood === "thinking" || celebration !== null) {
    for (const [sx, sy, phase] of [[32, 86, 0], [178, 88, 1.8]] as const) {
      const pulse = reduceMotion ? 0.85 : Math.max(0, Math.sin(t * 3.5 + phase));
      if (pulse <= 0.1) continue;
      const r = px(8.5 * pulse);
      ctx.beginPath();
      for (let i = 0; i < 8; i++) {
        const rad = i % 2 === 0 ? r : r * 0.3;
        const a = (i * Math.PI) / 4;
        const x = px(sx) + Math.cos(a) * rad;
        const y = py(sy) + Math.sin(a) * rad;
        if (i === 0) ctx.moveTo(x, y); else ctx.lineTo(x, y);
      }
      ctx.closePath();
      ctx.fillStyle = pal.accent;
      ctx.fill();
    }
  }

  ctx.restore();
}
