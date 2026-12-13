// Host-synced mascot profile, dynamic multi-pack catalog, and Canvas 2D renderer for Concept C
// ("Luma" Spirit Fox Familiar) + dynamic host vector/sprite packs in Cantrip Gateway for Windows.
import { signal } from "@preact/signals";
import { api } from "../api/client";
import type {
  HostMascotCatalog,
  HostMascotProfile,
  HostMascotSummary,
} from "../api/types";
import { DEFAULT_MASCOT_NAME, displayName, isOutfitID } from "../ui/pip/mascot";
import { mascotName, mascotOutfit, setMascotName, setMascotOutfit, setPersonalMascotEnabled } from "../ui/pip/prefs";

export { drawDynamicHostMascot, LUMA_PALETTE } from "../ui/pip/dynamicMascot";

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
