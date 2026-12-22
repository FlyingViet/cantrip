// What the Windows app's *Ready to adopt* window shows (design section 10.2), as a page without scripts.
import type { ScreenState } from "./adoptionHost";

const escape = (text: string): string => text.replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);

export function adoptionHTML(state: ScreenState): string {
  let body = "";
  switch (state.kind) {
    case "ready": {
      const spaced = `${state.code.slice(0, 3)} ${state.code.slice(3)}`;
      const at = new Date(state.expiresAt).toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });
      body = `<h1>Ready to adopt</h1><p>On the device this PC should join, open Settings \u203a Devices, choose this PC and type this code.</p>
<p class="code" role="img" aria-label="Code ${state.code.split("").join(" ")}">${spaced}</p><p class="muted">New code at ${escape(at)}</p>
<p class="muted">Both have to be on the same network. It stops when you close this window, or after 15 minutes.</p>`;
      break;
    }
    case "joining":
      body = "<h1>Joining\u2026</h1>";
      break;
    case "joined":
      body = `<h1>Joined</h1><p>This PC now works with ${escape(state.name)}. Shared settings come from there. You can close this window.</p>`;
      break;
    case "failed":
      body = `<h1>Not added</h1><p>${escape(state.reason)}</p><p class="muted">Close this window and choose Get This Device Adopted again in Settings \u203a Devices.</p>`;
      break;
    case "off":
      break;
  }
  return `<!doctype html><html lang="en"><head><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'"><title>Ready to adopt</title>
<style>body{margin:0;min-height:100vh;display:grid;place-content:center;padding:28px;box-sizing:border-box;text-align:center;background:#1c1c1e;color:#f2f2f4;font:15px/1.45 "Segoe UI",system-ui,sans-serif}
h1{font-size:22px;margin:0 0 10px}p{margin:0 0 12px}.muted{color:#b4b4ba;font-size:13px}.code{font-size:52px;font-weight:600;line-height:1.2;font-variant-numeric:tabular-nums;margin:14px 0}</style></head><body><main>${body}</main></body></html>`;
}

export const adoptionPage = (state: ScreenState): string => `data:text/html;charset=utf-8;base64,${Buffer.from(adoptionHTML(state), "utf8").toString("base64")}`;
