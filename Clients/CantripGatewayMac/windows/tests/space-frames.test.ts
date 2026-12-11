import { describe, expect, it } from "vitest";
import {
  GATEWAY_CSP,
  SPACE_FRAME_CSP,
  SPACE_FRAME_PREFIX,
  SpaceFrameRegistry,
  isAllowedSubframeNavigation,
  shouldAllowSubframeNavigation,
} from "../src/main/spaceFrames";

describe("SpaceFrameRegistry & CSP isolation", () => {
  it("keeps GATEWAY_CSP strict (no unsafe-inline in script-src/style-src) while allowing same-origin frames", () => {
    const directives = Object.fromEntries(
      GATEWAY_CSP.split(";").map((part) => {
        const [name, ...rest] = part.trim().split(/\s+/);
        return [name, rest.join(" ")];
      }),
    );
    expect(directives["script-src"]).not.toContain("'unsafe-inline'");
    expect(directives["style-src"]).not.toContain("'unsafe-inline'");
    expect(directives["frame-src"]).toBe("'self'");
    expect(directives["object-src"]).toBe("'none'");
  });

  it("enforces strict offline SPACE_FRAME_CSP on served Space HTML", () => {
    const directives = Object.fromEntries(
      SPACE_FRAME_CSP.split(";").map((part) => {
        const [name, ...rest] = part.trim().split(/\s+/);
        return [name, rest.join(" ")];
      }),
    );
    expect(directives["default-src"]).toBe("'none'");
    expect(directives["script-src"]).toBe("'unsafe-inline'");
    expect(directives["style-src"]).toBe("'unsafe-inline'");
    expect(directives["connect-src"]).toBe("'none'");
    expect(directives["frame-src"]).toBe("'none'");
    expect(directives["worker-src"]).toBe("'none'");
    expect(directives["object-src"]).toBe("'none'");
    expect(directives["base-uri"]).toBe("'none'");
    expect(directives["form-action"]).toBe("'none'");
    expect(directives["frame-ancestors"]).toBe("'self'");
    expect(directives["sandbox"]).toBe("allow-scripts");
  });

  it("registers, serves with SPACE_FRAME_CSP, and disposes Space documents cleanly", async () => {
    const registry = new SpaceFrameRegistry();
    const html = "<!doctype html><html><body><h1>Space</h1></body></html>";
    const { id, url } = registry.register(html);

    expect(id).toMatch(/^[0-9a-f]{48}$/);
    expect(url).toBe(`${SPACE_FRAME_PREFIX}${id}`);
    expect(registry.size).toBe(1);

    // Non-space paths are ignored by the registry.
    expect(registry.responseFor("/api/v1/home/spaces", "GET")).toBeNull();
    expect(registry.responseFor("/", "GET")).toBeNull();

    // GET serves the registered HTML with strict offline CSP headers.
    const getRes = registry.responseFor(url, "GET");
    expect(getRes).not.toBeNull();
    expect(getRes!.status).toBe(200);
    expect(getRes!.headers.get("content-type")).toBe("text/html; charset=utf-8");
    expect(getRes!.headers.get("content-security-policy")).toBe(SPACE_FRAME_CSP);
    expect(getRes!.headers.get("cache-control")).toBe("no-store");
    expect(getRes!.headers.get("referrer-policy")).toBe("no-referrer");
    expect(getRes!.headers.get("x-content-type-options")).toBe("nosniff");
    expect(getRes!.headers.get("x-dns-prefetch-control")).toBe("off");
    expect(await getRes!.text()).toBe(html);

    // HEAD returns headers with empty body.
    const headRes = registry.responseFor(url, "HEAD");
    expect(headRes!.status).toBe(200);
    expect(headRes!.headers.get("content-security-policy")).toBe(SPACE_FRAME_CSP);
    expect(await headRes!.text()).toBe("");

    // Mutating HTTP verbs are rejected.
    const postRes = registry.responseFor(url, "POST");
    expect(postRes!.status).toBe(405);

    // Disposal frees the document and subsequent GET returns 404.
    expect(registry.dispose(id)).toBe(true);
    expect(registry.size).toBe(0);
    const afterDispose = registry.responseFor(url, "GET");
    expect(afterDispose!.status).toBe(404);
    expect(afterDispose!.headers.get("content-security-policy")).toBe("default-src 'none'");

    // Malformed IDs return 404 / false safely.
    expect(registry.dispose("../etc/passwd")).toBe(false);
    expect(registry.responseFor(`${SPACE_FRAME_PREFIX}../index.html`, "GET")!.status).toBe(404);
  });

  it("enforces max byte size, non-empty HTML, max count eviction, and clear()", () => {
    const registry = new SpaceFrameRegistry({ maxBytes: 64, maxCount: 2 });
    expect(() => registry.register("")).toThrow();
    expect(() => registry.register(null)).toThrow();
    expect(() => registry.register("a".repeat(65))).toThrow();

    const a = registry.register("<a>1</a>");
    const b = registry.register("<b>2</b>");
    const c = registry.register("<c>3</c>");
    expect(registry.size).toBe(2);
    expect(registry.responseFor(a.url, "GET")!.status).toBe(404);
    expect(registry.responseFor(b.url, "GET")!.status).toBe(200);
    expect(registry.responseFor(c.url, "GET")!.status).toBe(200);

    registry.clear();
    expect(registry.size).toBe(0);
    expect(registry.responseFor(b.url, "GET")!.status).toBe(404);
  });

  it("restricts subframe navigation to single-segment /space-frame/<48-hex>, /mcp-app/<token>, and blocks re-navigation", () => {
    const origin = "cantrip-host://mac/";
    const validSpace = `${origin}space-frame/${"a".repeat(48)}`;
    const validMcp = `${origin}mcp-app/${"b".repeat(48)}`;
    expect(isAllowedSubframeNavigation("about:blank", origin)).toBe(true);
    expect(isAllowedSubframeNavigation(validSpace, origin)).toBe(true);
    expect(isAllowedSubframeNavigation(validMcp, origin)).toBe(true);

    // Reject traversal, query strings, non-hex Space IDs, lookalike hosts, and external schemes.
    expect(isAllowedSubframeNavigation(origin, origin)).toBe(false);
    expect(isAllowedSubframeNavigation(`${origin}index.html`, origin)).toBe(false);
    expect(isAllowedSubframeNavigation(`${origin}api/v1/sessions`, origin)).toBe(false);
    expect(isAllowedSubframeNavigation(`${origin}space-frame/not-hex`, origin)).toBe(false);
    expect(isAllowedSubframeNavigation(`${validSpace}?foo=1`, origin)).toBe(false);
    expect(isAllowedSubframeNavigation(`${origin}mcp-app/%2e%2e/health`, origin)).toBe(false);
    expect(isAllowedSubframeNavigation("cantrip-host://mac.evil/space-frame/" + "a".repeat(48), "cantrip-host://mac")).toBe(false);
    expect(isAllowedSubframeNavigation("cantrip-host://other/space-frame/" + "a".repeat(48), origin)).toBe(false);
    expect(isAllowedSubframeNavigation("https://example.com/", origin)).toBe(false);
    expect(isAllowedSubframeNavigation("javascript:alert(1)", origin)).toBe(false);
    expect(isAllowedSubframeNavigation("file:///C:/Windows/win.ini", origin)).toBe(false);

    // Initial load from about:blank is allowed; once loaded at /space-frame/* or /mcp-app/*, all cross-doc navigation is blocked.
    expect(shouldAllowSubframeNavigation(validSpace, "about:blank", origin)).toBe(true);
    expect(shouldAllowSubframeNavigation(validSpace, "", origin)).toBe(true);
    expect(shouldAllowSubframeNavigation("about:blank", validSpace, origin)).toBe(false);
    expect(shouldAllowSubframeNavigation(validSpace, validSpace, origin)).toBe(false);
    expect(shouldAllowSubframeNavigation("about:blank", validMcp, origin)).toBe(false);
  });
});
