import { randomBytes } from "node:crypto";

/**
 * Main Gateway window CSP: strictly forbids `'unsafe-inline'` for scripts and styles while allowing
 * same-origin subframes (`/space-frame/<id>` and `/mcp-app/<token>`) that supply their own CSP.
 */
export const GATEWAY_CSP = [
  // wasm-unsafe-eval and the Hugging Face hosts: the on-device speech model (downloaded once, like
  // the Mac's Parakeet) runs as WebAssembly/WebGPU in a worker.
  "default-src 'self'", "script-src 'self' 'wasm-unsafe-eval'", "style-src 'self'", "img-src 'self' data: blob: https:",
  "media-src 'self' data: blob:", "connect-src 'self' https://huggingface.co https://*.huggingface.co https://*.hf.co",
  "frame-src 'self'", "worker-src 'self' blob:",
  "object-src 'none'", "base-uri 'none'", "form-action 'none'",
].join("; ");

/** Route prefix on `cantrip-host://mac` for isolated Interactive Space iframe documents. */
export const SPACE_FRAME_PREFIX = "/space-frame/";

/**
 * Strict offline CSP served as the HTTP response header for `/space-frame/<id>`.
 * Because the Space loads from a URL rather than `srcdoc`, Chromium enforces this policy instead of
 * inheriting `GATEWAY_CSP` — allowing the Space's inline CSS/JS and `window.cantrip` bridge while
 * blocking all network access, subresources, frames, plugins, and external framing.
 */
export const SPACE_FRAME_CSP = [
  "default-src 'none'",
  "script-src 'unsafe-inline'",
  "style-src 'unsafe-inline'",
  "img-src data:",
  "font-src data:",
  "connect-src 'none'",
  "frame-src 'none'",
  "worker-src 'none'",
  "object-src 'none'",
  "base-uri 'none'",
  "form-action 'none'",
  "frame-ancestors 'self'",
  "sandbox allow-scripts",
].join("; ");

export const SPACE_FRAME_MAX_BYTES = 4 * 1024 * 1024;
export const SPACE_FRAME_MAX_COUNT = 64;

const FRAME_ID_RE = /^[0-9a-f]{48}$/;
const MCP_APP_PATH_RE = /^\/mcp-app\/[A-Za-z0-9_-]{16,128}$/;

/**
 * Subframes inside the main Gateway window may only load initial `about:blank`, local Space frames
 * (`/space-frame/<48-hex>`), or single-use MCP App views (`/mcp-app/<token>`). Any attempt by
 * untrusted Space/MCP JS to navigate itself elsewhere (including percent-encoded traversals, query
 * strings, or re-navigation after a Space/MCP document is already loaded) is blocked.
 */
export function isAllowedSubframeNavigation(rawURL: string, hostOrigin: string): boolean {
  if (rawURL === "about:blank") return true;
  try {
    const base = new URL(hostOrigin);
    const parsed = new URL(rawURL);
    if (
      parsed.protocol !== base.protocol
      || parsed.host !== base.host
      || parsed.username
      || parsed.password
      || parsed.search
    ) {
      return false;
    }
    if (parsed.pathname.startsWith(SPACE_FRAME_PREFIX)) {
      return FRAME_ID_RE.test(parsed.pathname.slice(SPACE_FRAME_PREFIX.length));
    }
    return MCP_APP_PATH_RE.test(parsed.pathname);
  } catch {
    return false;
  }
}

/**
 * Guards `will-frame-navigate` for subframes: blocks disallowed targets AND blocks any subsequent
 * cross-document navigation (including `about:blank` or `location.reload()`) once a subframe has
 * already loaded a Space or MCP App document.
 */
export function shouldAllowSubframeNavigation(
  targetURL: string,
  currentFrameURL: string | null | undefined,
  hostOrigin: string,
): boolean {
  if (!isAllowedSubframeNavigation(targetURL, hostOrigin)) return false;
  if (currentFrameURL && currentFrameURL !== "about:blank") {
    try {
      const base = new URL(hostOrigin);
      const current = new URL(currentFrameURL);
      if (
        current.protocol === base.protocol
        && current.host === base.host
        && (current.pathname.startsWith(SPACE_FRAME_PREFIX) || current.pathname.startsWith("/mcp-app/"))
      ) {
        return false;
      }
    } catch { /* ignore unparseable current URL */ }
  }
  return true;
}

export interface RegisteredSpaceFrame {
  id: string;
  url: string;
}

/**
 * In-memory registry of rendered Space HTML documents served on `cantrip-host://mac/space-frame/<id>`.
 * Documents are bounded in size and count and disposed when their SpaceFrame unmounts or reloads.
 */
export class SpaceFrameRegistry {
  private readonly frames = new Map<string, string>();
  private readonly maxBytes: number;
  private readonly maxCount: number;

  constructor(options: { maxBytes?: number; maxCount?: number } = {}) {
    this.maxBytes = options.maxBytes ?? SPACE_FRAME_MAX_BYTES;
    this.maxCount = options.maxCount ?? SPACE_FRAME_MAX_COUNT;
  }

  get size(): number {
    return this.frames.size;
  }

  register(html: unknown): RegisteredSpaceFrame {
    if (typeof html !== "string" || html.length === 0) {
      throw new Error("Space HTML document must be a non-empty string.");
    }
    const bytes = Buffer.byteLength(html, "utf8");
    if (bytes > this.maxBytes) {
      throw new Error(`Space HTML document exceeds ${this.maxBytes} byte limit.`);
    }
    while (this.frames.size >= this.maxCount) {
      const oldest = this.frames.keys().next().value;
      if (oldest === undefined) break;
      this.frames.delete(oldest);
    }
    const id = randomBytes(24).toString("hex");
    this.frames.set(id, html);
    return { id, url: `${SPACE_FRAME_PREFIX}${id}` };
  }

  dispose(id: unknown): boolean {
    if (typeof id !== "string" || !FRAME_ID_RE.test(id)) return false;
    return this.frames.delete(id);
  }

  clear(): void {
    this.frames.clear();
  }

  responseFor(pathname: string, method: string): Response | null {
    if (!pathname.startsWith(SPACE_FRAME_PREFIX)) return null;
    const upper = method.toUpperCase();
    if (upper !== "GET" && upper !== "HEAD") {
      return new Response("Method not allowed", {
        status: 405,
        headers: {
          "content-type": "text/plain; charset=utf-8",
          "cache-control": "no-store",
          "content-security-policy": "default-src 'none'",
          allow: "GET, HEAD",
        },
      });
    }
    const id = pathname.slice(SPACE_FRAME_PREFIX.length);
    const html = FRAME_ID_RE.test(id) ? this.frames.get(id) : undefined;
    if (html === undefined) {
      return new Response("Space frame not found", {
        status: 404,
        headers: {
          "content-type": "text/plain; charset=utf-8",
          "cache-control": "no-store",
          "content-security-policy": "default-src 'none'",
          "x-content-type-options": "nosniff",
        },
      });
    }
    const body = upper === "HEAD" ? null : new Uint8Array(Buffer.from(html, "utf8"));
    return new Response(body, {
      status: 200,
      headers: {
        "content-type": "text/html; charset=utf-8",
        "content-security-policy": SPACE_FRAME_CSP,
        "cache-control": "no-store",
        "referrer-policy": "no-referrer",
        "x-content-type-options": "nosniff",
        "x-dns-prefetch-control": "off",
      },
    });
  }
}
