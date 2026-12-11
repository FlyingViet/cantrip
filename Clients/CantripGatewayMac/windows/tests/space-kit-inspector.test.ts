import { describe, expect, it } from "vitest";
import {
  buildSpaceDocument,
  escapeHTML,
  isSafeSpaceLink,
  matchMentionedSpace,
  safeInlineJSON,
  sanitizeAccentHex,
  SPACE_OFFLINE_CSP,
} from "../src/gateway/ui/spaces/spaceKit";
import type { SpaceDetail } from "../src/gateway/api/agentsAndSpaces";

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
});
