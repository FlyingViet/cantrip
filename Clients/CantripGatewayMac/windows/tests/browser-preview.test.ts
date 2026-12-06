import { describe, expect, it } from "vitest";
import {
  isBrowserInactiveError,
  latestBrowserActivityKey,
  showsBrowserPreview,
  usesBrowser,
} from "../src/gateway/ui/transcript/browserPreviewLogic";

describe("browser preview", () => {
  it("shows the card only while streaming replies with browser tool calls", () => {
    expect(usesBrowser([{ browser: true }])).toBe(true);
    expect(usesBrowser([{}, { browser: true }])).toBe(true);
    expect(usesBrowser([{}, { browser: false }])).toBe(false);
    expect(usesBrowser([])).toBe(false);
    expect(usesBrowser(undefined)).toBe(false);

    expect(showsBrowserPreview([{ browser: true }], true)).toBe(true);
    expect(showsBrowserPreview([{ browser: true }], false)).toBe(false);
    expect(showsBrowserPreview([{ browser: false }], true)).toBe(false);
  });

  it("tracks the latest browser activity key and detects 404 idle errors", () => {
    expect(latestBrowserActivityKey([{ id: "b1", browser: true }, { id: "s1" }, { id: "b2", browser: true }])).toBe("b2");
    expect(latestBrowserActivityKey([{ id: "s1" }])).toBe("");
    expect(isBrowserInactiveError({ status: 404 })).toBe(true);
    expect(isBrowserInactiveError({ status: 403 })).toBe(false);
    expect(isBrowserInactiveError(new Error("timeout"))).toBe(false);
  });
});

describe("browser frame requests", () => {
  it("asks the Mac to wait for a change only when a picture is shown", async () => {
    const { browserFramePath } = await import("../src/gateway/ui/transcript/browserPreviewLogic");
    expect(browserFramePath(560)).toBe("/api/v1/browser/frame?width=560");
    expect(browserFramePath(1120.4, 42)).toBe("/api/v1/browser/frame?width=1120&after=42");
    expect(browserFramePath(100, 0)).toBe("/api/v1/browser/frame?width=240");
    expect(browserFramePath(5000)).toBe("/api/v1/browser/frame?width=1920");
  });

  it("asks again right away from a Mac that waits for changes, and polls an older one", async () => {
    const { nextFrameDelay } = await import("../src/gateway/ui/transcript/browserPreviewLogic");
    expect(nextFrameDelay(7, 900)).toBe(0);
    expect(nextFrameDelay(undefined, 900)).toBe(900);
  });
});
