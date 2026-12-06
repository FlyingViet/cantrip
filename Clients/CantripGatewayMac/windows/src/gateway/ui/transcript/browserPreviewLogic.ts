// Pure helpers for BrowserPreview.tsx (no window bridge), so tests can import them.

/** True when any tool call in the reply came from the Mac's browser MCP server (`activity.browser`). */
export function usesBrowser(activities: { browser?: boolean }[] | undefined): boolean {
  return (activities ?? []).some((activity) => activity.browser === true);
}

/** Show the live browser preview only while the reply is streaming and has used browser tools. */
export function showsBrowserPreview(activities: { browser?: boolean }[] | undefined, streaming: boolean): boolean {
  return streaming && usesBrowser(activities);
}

/** Stable key for the latest browser tool call in a reply, used to re-arm the preview if browsing resumes mid-turn. */
export function latestBrowserActivityKey(activities: { id?: string; browser?: boolean }[] | undefined): string {
  const list = (activities ?? []).filter((activity) => activity.browser === true);
  if (!list.length) return "";
  return list[list.length - 1].id || String(list.length);
}

/** True when a browser frame failure indicates the agent browser is idle / has no active tab (HTTP 404). */
export function isBrowserInactiveError(error: unknown): boolean {
  return typeof error === "object" && error !== null && "status" in error && (error as { status?: unknown }).status === 404;
}

/**
 * `GET /api/v1/browser/frame` for a picture `width` pixels wide (240–1920). With `after` (the `seq` of the picture
 * already shown) the Mac answers as soon as the page changes, or with the same picture after about 8 s.
 */
export function browserFramePath(width: number, after?: number): string {
  const clamped = Math.min(1920, Math.max(240, Math.round(width)));
  return `/api/v1/browser/frame?width=${clamped}${after ? `&after=${after}` : ""}`;
}

/** When to ask for the next picture: right away when the Mac waits for changes (it sends `seq`), else poll. */
export function nextFrameDelay(seq: number | undefined, pollMs: number): number {
  return Number.isInteger(seq) ? 0 : pollMs;
}
