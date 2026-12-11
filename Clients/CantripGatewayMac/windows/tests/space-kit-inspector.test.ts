import { afterEach, describe, expect, it, vi } from "vitest";

vi.hoisted(() => {
  const scope = globalThis as Record<string, unknown>;
  scope.window ??= {};
});

import {
  buildSpaceDocument,
  buildSpaceViewport,
  escapeHTML,
  isSafeSpaceLink,
  matchMentionedSpace,
  safeInlineJSON,
  sanitizeAccentHex,
  SPACE_OFFLINE_CSP,
} from "../src/gateway/ui/spaces/spaceKit";
import type { SpaceDetail } from "../src/gateway/api/agentsAndSpaces";
import {
  homeSpaces,
  loadSpaceDetail,
  removeSpace,
  resetAgentsAndSpaces,
  spaceDetailErrors,
  spaceDetailLoading,
  spaceDetails,
} from "../src/gateway/state/agentsAndSpaces";

const originalFetch = globalThis.fetch;

afterEach(() => {
  globalThis.fetch = originalFetch;
  resetAgentsAndSpaces();
  vi.restoreAllMocks();
});

describe("Phase 5 SpaceKit sandbox & Space mention matching", () => {
  it("enforces offline CSP, escapes closing script/style tags, and sanitizes accent hex", () => {
    const detail: SpaceDetail = {
      space: {
        id: "SP-1",
        name: "Budget <script>alert(1)</script>",
        accent: "red; background:url(https://evil.example)",
        pinned: true,
      },
      bundle: {
        html: "<div class='card'>Hello</div>",
        css: "body { color: white; }</style><script>alert(2)</script>",
        js: "console.log('</script><img src=x onerror=alert(3)>');",
      },
      state: { note: "</script><script>alert(4)</script>" },
      stateRevision: "r1",
      data: {},
      actions: [],
      refreshAfter: 15,
    };

    const html = buildSpaceDocument(detail, "tok-abc", { width: 700, height: 500 });
    expect(html).toContain(SPACE_OFFLINE_CSP);
    expect(html).toContain("connect-src 'none'");
    expect(html).toContain("--accent: #4C9DFF;");
    expect(html).toContain("<title>Budget &lt;script&gt;alert(1)&lt;/script&gt;</title>");
    expect(html).not.toContain("</style><script>alert(2)");
    expect(html).not.toContain("'</script><img");
    expect(html).not.toContain(`"note":"</script>`);
    expect(html).toContain('data-layout="wide"');
  });

  it("validates external links strictly and rejects javascript/file/credentialed URLs", () => {
    expect(isSafeSpaceLink("https://example.com/docs")).toBe(true);
    expect(isSafeSpaceLink("http://example.com")).toBe(true);
    expect(isSafeSpaceLink("mailto:" + "hello" + "\u0040" + "example.com")).toBe(true);
    expect(isSafeSpaceLink("javascript:alert(1)")).toBe(false);
    expect(isSafeSpaceLink("file:///C:/Windows/System32/calc.exe")).toBe(false);
    expect(isSafeSpaceLink("https://user:pass" + "\u0040" + "example.com/")).toBe(false);
    expect(sanitizeAccentHex("#38bdf8")).toBe("#38BDF8");
    expect(sanitizeAccentHex("not-a-hex")).toBe("#4C9DFF");
    expect(escapeHTML(`"a" & <b>`)).toBe("&quot;a&quot; &amp; &lt;b&gt;");
    expect(safeInlineJSON({ x: "</script>" })).not.toContain("</script>");
  });

  it("matches Space-ready callouts in Home replies to known Spaces", () => {
    const spaces = [
      { id: "1", name: "Apartment Hunt", pinned: true },
      { id: "2", name: "Weekly Spend", pinned: false },
    ];
    expect(matchMentionedSpace("Space ready: **Apartment Hunt** — live view updated.", spaces)?.id).toBe("1");
    expect(matchMentionedSpace("Space updated: **weekly spend**", spaces)?.id).toBe("2");
    expect(matchMentionedSpace("Space ready: **Unknown Space**", spaces)).toBeNull();
    expect(matchMentionedSpace("Regular chat reply without spaces.", spaces)).toBeNull();
  });

  it("unwraps full HTML Space bundles while preserving head styles/inline scripts and ignoring untrusted CSP meta tags", () => {
    const detail: SpaceDetail = {
      space: { id: "SP-FULL", name: "Full Doc Space", accent: "#38BDF8", pinned: true },
      bundle: {
        html: `<!doctype html><html><head>
          <meta http-equiv="Content-Security-Policy" content="default-src * 'unsafe-eval'">
          <style>.from-head { color: #38bdf8; }</style>
          <script type="application/json" id="seed">{"ignored":true}</script>
          <script>window.__headInit = typeof window.cantrip; const fake = "<body>";</script>
          <script src="https://evil.example/ext.js"></script>
        </head><body><div class="from-head">İstanbul Loaded</div></body></html>`,
        css: ".from-css { opacity: 1; }",
        js: "window.__bodyInit = true;",
      },
      state: { ready: true },
      stateRevision: "r1",
      data: {},
      actions: [],
      refreshAfter: 15,
    };

    const html = buildSpaceDocument(detail, "tok-full", { width: 320, height: 480 });
    expect(html).toContain(".from-head { color: #38bdf8; }");
    expect(html).toContain(".from-css { opacity: 1; }");
    expect(html).toContain('<div class="from-head">İstanbul Loaded</div>');
    expect(html).not.toContain('{"ignored":true}');
    expect(html).not.toContain("default-src * 'unsafe-eval'");
    expect(html).not.toContain("https://evil.example/ext.js");
    // Bridge initializes before any head or body user script.
    expect(html.indexOf("window.cantrip = Object.freeze")).toBeLessThan(html.indexOf("window.__headInit"));
    expect(html.indexOf("window.__headInit")).toBeLessThan(html.indexOf("window.__bodyInit"));
    expect(html).toContain('data-layout="single"');
    expect(html).toContain('data-posture="compact"');
  });

  it("builds viewport snapshots matching CantripSpaceKit parity fields", () => {
    expect(buildSpaceViewport(310, 420)).toEqual({
      width: 310,
      height: 420,
      device: "windows",
      posture: "compact",
      orientation: "portrait",
      layout: "single",
      isDuo: false,
      isFolded: false,
      isUnfolded: false,
      hasVerticalBar: false,
      usesAppRail: false,
      fold: null,
      safeArea: { top: 0, bottom: 0, left: 0, right: 0 },
    });
    expect(buildSpaceViewport(820, 600)).toMatchObject({
      width: 820,
      height: 600,
      posture: "unfolded",
      orientation: "landscape",
      layout: "wide",
      isUnfolded: true,
    });
  });
});

describe("Space detail error & retry state", () => {
  const sampleDetail: SpaceDetail = {
    space: { id: "SP-ERR-1", name: "Apartment Tracker", pinned: true },
    bundle: { html: "<h1>Apartments</h1>", css: "", js: "", revision: "b1" },
    state: { count: 1 },
    stateRevision: "s1",
    data: {},
    actions: [],
    refreshAfter: 15,
  };

  it("records per-Space error state on fetch failure and clears it on retry success", async () => {
    globalThis.fetch = vi.fn().mockResolvedValueOnce(
      new Response(JSON.stringify({ error: "Host timed out reading Space" }), {
        status: 502,
        headers: { "content-type": "application/json" },
      }),
    ) as typeof fetch;

    const failed = await loadSpaceDetail("SP-ERR-1");
    expect(failed).toBeNull();
    expect(spaceDetails.value.get("SP-ERR-1")).toBeUndefined();
    expect(spaceDetailLoading.value.has("SP-ERR-1")).toBe(false);
    expect(spaceDetailErrors.value.get("SP-ERR-1")).toBe("Host timed out reading Space");

    // Retrying succeeds and clears the error.
    globalThis.fetch = vi.fn().mockResolvedValueOnce(
      new Response(JSON.stringify(sampleDetail), {
        status: 200,
        headers: { "content-type": "application/json" },
      }),
    ) as typeof fetch;

    const recovered = await loadSpaceDetail("SP-ERR-1");
    expect(recovered?.space.name).toBe("Apartment Tracker");
    expect(spaceDetails.value.get("SP-ERR-1")?.bundle.html).toBe("<h1>Apartments</h1>");
    expect(spaceDetailErrors.value.has("SP-ERR-1")).toBe(false);
    expect(spaceDetailLoading.value.has("SP-ERR-1")).toBe(false);
  });

  it("maps 404 responses and incomplete payloads to explicit per-Space errors", async () => {
    globalThis.fetch = vi.fn().mockResolvedValueOnce(
      new Response(JSON.stringify({ error: "space not found" }), {
        status: 404,
        headers: { "content-type": "application/json" },
      }),
    ) as typeof fetch;

    await loadSpaceDetail("SP-MISSING");
    expect(spaceDetailErrors.value.get("SP-MISSING")).toBe("This Space is no longer on the host.");

    globalThis.fetch = vi.fn().mockResolvedValueOnce(
      new Response(JSON.stringify({ space: { id: "SP-BROKEN", name: "Broken" } }), {
        status: 200,
        headers: { "content-type": "application/json" },
      }),
    ) as typeof fetch;

    await loadSpaceDetail("SP-BROKEN");
    expect(spaceDetailErrors.value.get("SP-BROKEN")).toBe("The host sent an incomplete Space bundle.");
  });

  it("ignores stale out-of-order failures and clears errors when removing a Space", async () => {
    let rejectFirst!: (err: Error) => void;
    const firstPromise = new Promise<Response>((_, reject) => { rejectFirst = reject; });
    globalThis.fetch = vi.fn()
      .mockReturnValueOnce(firstPromise)
      .mockResolvedValueOnce(new Response(JSON.stringify(sampleDetail), {
        status: 200,
        headers: { "content-type": "application/json" },
      })) as typeof fetch;

    const first = loadSpaceDetail("SP-ERR-1");
    const second = loadSpaceDetail("SP-ERR-1");
    await second;
    expect(spaceDetails.value.get("SP-ERR-1")?.space.id).toBe("SP-ERR-1");

    // Late rejection from the older call must NOT poison the newer loaded state.
    rejectFirst(new Error("stale timeout"));
    await first;
    expect(spaceDetailErrors.value.has("SP-ERR-1")).toBe(false);
    expect(spaceDetailLoading.value.has("SP-ERR-1")).toBe(false);

    // Removing a Space cleans up detail and error maps.
    homeSpaces.value = [sampleDetail.space];
    globalThis.fetch = vi.fn().mockResolvedValueOnce(
      new Response(JSON.stringify({ deleted: true }), {
        status: 200,
        headers: { "content-type": "application/json" },
      }),
    ) as typeof fetch;
    await removeSpace("SP-ERR-1");
    expect(spaceDetails.value.has("SP-ERR-1")).toBe(false);
    expect(spaceDetailErrors.value.has("SP-ERR-1")).toBe(false);
  });
});
