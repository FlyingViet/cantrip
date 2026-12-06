// Host-synced mascot profile, dynamic multi-pack catalog, and Canvas 2D renderer for Concept C
// ("Luma" Spirit Fox Familiar) + dynamic host vector/sprite packs in Cantrip Gateway for Windows.
import { signal } from "@preact/signals";
import { api } from "../api/client";
import type {
  HostMascotCatalog,
  HostMascotPalette,
  HostMascotProfile,
  HostMascotSummary,
} from "../api/types";
import { DEFAULT_MASCOT_NAME, displayName, isOutfitID, type MascotMood } from "../ui/pip/mascot";
import { mascotName, mascotOutfit, setMascotName, setMascotOutfit, setPersonalMascotEnabled } from "../ui/pip/prefs";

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

export const hostMascotProfile = signal<HostMascotProfile | null>(null);
export const hostMascotCatalog = signal<HostMascotSummary[]>([]);
export const hostMascotGenerating = signal<boolean>(false);
export const hostMascotImporting = signal<boolean>(false);
export const hostMascotError = signal<string | null>(null);
export const hostMascotSpriteBitmap = signal<{
  id: string;
  revision: string;
  bitmap: ImageBitmap;
  bitmaps?: Record<string, ImageBitmap>;
} | null>(null);
export const hostMascotSpriteMap = signal<Record<string, { revision: string; bitmap: ImageBitmap }>>({});

let lastProfileRev: string | null = null;
let lastCatalogRev: string | null = null;
let loadingCatalog = false;

export function resetHostMascot(): void {
  lastProfileRev = null;
  lastCatalogRev = null;
  loadingCatalog = false;
  hostMascotProfile.value = null;
  hostMascotCatalog.value = [];
  hostMascotError.value = null;
  const cur = hostMascotSpriteBitmap.value;
  if (cur?.bitmaps) Object.values(cur.bitmaps).forEach((b) => b.close());
  else cur?.bitmap.close();
  hostMascotSpriteBitmap.value = null;
  Object.values(hostMascotSpriteMap.value).forEach((e) => e.bitmap.close());
  hostMascotSpriteMap.value = {};
}

export function activeHostMascotSummary(): HostMascotSummary | null {
  const activeID = hostMascotProfile.value?.activeMascotID;
  if (!activeID) return null;
  return hostMascotCatalog.value.find((p) => p.id === activeID) ?? null;
}

function applyProfileFromHost(profile: HostMascotProfile): void {
  hostMascotProfile.value = profile;
  lastProfileRev = profile.revision;
  const sanitized = displayName(profile.name);
  const stored = sanitized === DEFAULT_MASCOT_NAME ? "" : sanitized;
  if (mascotName.peek() !== stored) {
    setMascotName(sanitized);
  }
  if (profile.activeMascotID === "personal") {
    setPersonalMascotEnabled(true);
  } else {
    setPersonalMascotEnabled(false);
    if (isOutfitID(profile.activeMascotID) && mascotOutfit.peek() !== profile.activeMascotID) {
      setMascotOutfit(profile.activeMascotID);
    }
  }
}

async function decodePNGToBitmap(b64: string): Promise<ImageBitmap | null> {
  if (!b64 || typeof createImageBitmap !== "function") return null;
  const bin = atob(b64);
  const bytes = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
  return createImageBitmap(new Blob([bytes], { type: "image/png" }));
}

function closeSpriteEntry(entry: { id: string; revision: string; bitmap: ImageBitmap; bitmaps?: Record<string, ImageBitmap> } | null): void {
  if (!entry) return;
  const mapEntry = hostMascotSpriteMap.peek()[entry.id];
  const keep = mapEntry?.bitmap;
  if (entry.bitmaps) {
    for (const bmp of Object.values(entry.bitmaps)) {
      if (bmp !== keep) bmp.close();
    }
  } else if (entry.bitmap !== keep) {
    entry.bitmap.close();
  }
}

async function preloadSpritePreviews(packs: HostMascotSummary[]): Promise<void> {
  if (typeof createImageBitmap !== "function") return;
  const spritePacks = packs.filter((p) => p.kind === "sprite" && p.id !== "personal").slice(0, 12);
  for (const pack of spritePacks) {
    const existing = hostMascotSpriteMap.peek()[pack.id];
    if (existing && existing.revision === pack.revision) continue;
    try {
      const payload = await api<{ frames?: Record<string, string> }>(
        `/api/v1/mascots/${encodeURIComponent(pack.id)}?revision=${encodeURIComponent(pack.revision)}&maxDim=192`,
        { cache: "no-store" },
      );
      const b64 = payload?.frames?.idle;
      if (!b64) continue;
      const bmp = await decodePNGToBitmap(b64);
      if (!bmp) continue;
      const prevMap = hostMascotSpriteMap.peek();
      prevMap[pack.id]?.bitmap.close();
      hostMascotSpriteMap.value = { ...prevMap, [pack.id]: { revision: pack.revision, bitmap: bmp } };
    } catch {
      // Non-fatal preview error
    }
  }
}

async function hydrateSpriteIfNeeded(summary: HostMascotSummary | null): Promise<void> {
  if (!summary || summary.kind !== "sprite" || summary.id === "personal") {
    closeSpriteEntry(hostMascotSpriteBitmap.peek());
    hostMascotSpriteBitmap.value = null;
    return;
  }
  const cur = hostMascotSpriteBitmap.peek();
  if (cur && cur.id === summary.id && cur.revision === summary.revision) return;
  try {
    const payload = await api<{ frames?: Record<string, string> }>(
      `/api/v1/mascots/${encodeURIComponent(summary.id)}?revision=${encodeURIComponent(summary.revision)}`,
      { cache: "no-store" },
    );
    const rawFrames = payload?.frames ?? {};
    const bitmaps: Record<string, ImageBitmap> = {};
    for (const [state, b64] of Object.entries(rawFrames)) {
      if (typeof b64 !== "string") continue;
      const bmp = await decodePNGToBitmap(b64);
      if (bmp) bitmaps[state] = bmp;
    }
    const idle = bitmaps.idle;
    if (!idle) return;
    closeSpriteEntry(hostMascotSpriteBitmap.peek());
    hostMascotSpriteBitmap.value = { id: summary.id, revision: summary.revision, bitmap: idle, bitmaps };
    if (!hostMascotSpriteMap.peek()[summary.id] || hostMascotSpriteMap.peek()[summary.id].revision !== summary.revision) {
      hostMascotSpriteMap.value = { ...hostMascotSpriteMap.peek(), [summary.id]: { revision: summary.revision, bitmap: idle } };
    }
  } catch {
    // Keep vector/built-in fallback
  }
}

export function observeHostMascot(
  profile?: HostMascotProfile | null,
  catalogRevision?: string | null,
): void {
  if (profile && profile.revision && profile.revision !== lastProfileRev) {
    applyProfileFromHost(profile);
  }
  if (!catalogRevision || catalogRevision === lastCatalogRev || loadingCatalog) return;
  loadingCatalog = true;
  void api<HostMascotCatalog>("/api/v1/mascots", { cache: "no-store" })
    .then((snapshot) => {
      lastCatalogRev = snapshot.catalogRevision;
      hostMascotCatalog.value = snapshot.packs ?? [];
      if (snapshot.profile) applyProfileFromHost(snapshot.profile);
      void hydrateSpriteIfNeeded(activeHostMascotSummary());
      void preloadSpritePreviews(snapshot.packs ?? []);
    })
    .catch(() => {})
    .finally(() => {
      loadingCatalog = false;
    });
}

export async function syncHostMascotName(name: string): Promise<void> {
  const sanitized = displayName(name);
  try {
    const snapshot = await api<HostMascotCatalog>("/api/v1/mascots/profile", {
      method: "PUT",
      body: { name: sanitized },
    });
    lastCatalogRev = snapshot.catalogRevision;
    hostMascotCatalog.value = snapshot.packs ?? [];
    if (snapshot.profile) applyProfileFromHost(snapshot.profile);
    hostMascotError.value = null;
  } catch (err) {
    hostMascotError.value = err instanceof Error ? err.message : "Could not sync name to Mac.";
  }
}

export async function selectHostMascot(id: string): Promise<void> {
  try {
    const snapshot = await api<HostMascotCatalog>("/api/v1/mascots/profile", {
      method: "PUT",
      body: { activeMascotID: id },
    });
    lastCatalogRev = snapshot.catalogRevision;
    hostMascotCatalog.value = snapshot.packs ?? [];
    if (snapshot.profile) applyProfileFromHost(snapshot.profile);
    void hydrateSpriteIfNeeded(activeHostMascotSummary());
    hostMascotError.value = null;
  } catch (err) {
    hostMascotError.value = err instanceof Error ? err.message : "Could not sync mascot to Mac.";
  }
}

export async function generateHostMascot(
  prompt: string,
  title?: string,
  style = "auto",
): Promise<HostMascotSummary | null> {
  const trimmed = prompt.trim();
  if (!trimmed) return null;
  hostMascotGenerating.value = true;
  hostMascotError.value = null;
  try {
    const res = await api<{ pack: HostMascotSummary; catalog: HostMascotCatalog }>("/api/v1/mascots/generate", {
      method: "POST",
      body: {
        prompt: trimmed,
        style,
        mode: "ai",
        ...(title?.trim() ? { title: title.trim() } : {}),
        activate: true,
      },
    });
    if (res?.catalog) {
      lastCatalogRev = res.catalog.catalogRevision;
      hostMascotCatalog.value = res.catalog.packs ?? [];
      if (res.catalog.profile) applyProfileFromHost(res.catalog.profile);
      void hydrateSpriteIfNeeded(activeHostMascotSummary());
    }
    return res?.pack ?? null;
  } catch (err) {
    hostMascotError.value = err instanceof Error ? err.message : "Could not generate mascot.";
    return null;
  } finally {
    hostMascotGenerating.value = false;
  }
}

export async function importHostMascot(
  bytes: Uint8Array,
  title: string,
  removeBackground = true,
): Promise<HostMascotSummary | null> {
  if (!bytes.length) return null;
  hostMascotImporting.value = true;
  hostMascotError.value = null;
  try {
    let bin = "";
    for (let i = 0; i < bytes.length; i++) bin += String.fromCharCode(bytes[i]);
    const res = await api<{ pack: HostMascotSummary; catalog: HostMascotCatalog }>("/api/v1/mascots/import", {
      method: "POST",
      body: {
        image: btoa(bin),
        title: title.trim() || "Custom Mascot",
        removeBackground,
        activate: true,
      },
    });
    if (res?.catalog) {
      lastCatalogRev = res.catalog.catalogRevision;
      hostMascotCatalog.value = res.catalog.packs ?? [];
      if (res.catalog.profile) applyProfileFromHost(res.catalog.profile);
      void hydrateSpriteIfNeeded(activeHostMascotSummary());
    }
    return res?.pack ?? null;
  } catch (err) {
    hostMascotError.value = err instanceof Error ? err.message : "Could not import mascot image.";
    return null;
  } finally {
    hostMascotImporting.value = false;
  }
}

export async function deleteHostMascot(id: string): Promise<void> {
  try {
    const snapshot = await api<HostMascotCatalog>(`/api/v1/mascots/${encodeURIComponent(id)}`, {
      method: "DELETE",
    });
    lastCatalogRev = snapshot.catalogRevision;
    hostMascotCatalog.value = snapshot.packs ?? [];
    if (snapshot.profile) applyProfileFromHost(snapshot.profile);
    hostMascotError.value = null;
  } catch (err) {
    hostMascotError.value = err instanceof Error ? err.message : "Could not delete mascot.";
  }
}

/** Renders Concept C ("Luma") or any dynamic host vector mascot onto a square Canvas 2D. */
export function drawDynamicHostMascot(
  ctx: CanvasRenderingContext2D,
  pack: HostMascotSummary,
  options: { mood: MascotMood; size: number; time: number; reduceMotion: boolean; celebration: number | null },
): void {
  const { mood, size, time, reduceMotion, celebration } = options;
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
  ctx.beginPath();
  ctx.arc(size / 2, size / 2, size / 2, 0, Math.PI * 2);
  const bg = ctx.createRadialGradient(size * 0.5, size * 0.5, 0, size * 0.5, size * 0.5, size * 0.55);
  bg.addColorStop(0, pal.bgTop);
  bg.addColorStop(1, pal.bgBottom);
  ctx.fillStyle = bg;
  ctx.fill();
  ctx.clip();

  const scale = size / 220;
  ctx.translate(size / 2, size * (0.52 - hop));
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

  ctx.restore();
}
