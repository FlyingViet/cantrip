// The Windows app's router and the browser page in a real browser, against the kill lab's real devices
// (Scripts/cluster-kill-lab, CANTRIP_KILL_LAB_CLIENTS). Each writes "<ms> <device>" for every answer it got while it
// follows the cluster; the lab reads how long a client was without one after a kill. Skipped without the lab.
import { spawn } from "node:child_process";
import { appendFileSync, existsSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { ClusterClient, type ClusterPairing } from "../src/main/clusterClient";
import { sendOverHTTPS, type HostRequest } from "../src/main/transport";

const dir = process.env.CANTRIP_KILL_LAB_CLIENTS ?? "", chrome = process.env.CANTRIP_LAB_BROWSER ?? "";
const pause = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
const over = () => existsSync(join(dir, "finish"));
interface Lab { url: string; token: string; home: string; devices: Record<string, string> }
async function lab(): Promise<Lab> {
  while (!existsSync(join(dir, "cluster.json"))) { if (over()) throw new Error("the lab ended first"); await pause(200); }
  return JSON.parse(readFileSync(join(dir, "cluster.json"), "utf8")) as Lab;
}
const seen = (kind: string, at: number, device: string) => appendFileSync(join(dir, `${kind}.seen`), `${Math.round(at)} ${device}\n`);
const HOURS = 3 * 60 * 60_000;

describe.skipIf(!dir)("clients in the kill lab", () => {
  it.concurrent("the Windows app", async () => {
    const l = await lab();
    let saved: ClusterPairing | null = null, count = 0;
    const c = new ClusterClient(null, {
      server: { name: "Desk", url: `${l.url}/`, directAddress: "", tailscaleOnly: false }, token: l.token, name: "Laptop",
      send: ({ route }, request, headersTimeoutMs) => {
        if (route.kind === "direct") throw new Error("the lab has no LAN port");
        return sendOverHTTPS(route.origin, request, fetch as never, headersTimeoutMs ? { headersTimeoutMs } : {});
      },
      save: (p) => { saved = p; }, onRoute: () => undefined,
    });
    const list: HostRequest = { method: "GET", path: "/api/v1/sessions", headers: { authorization: "Bearer x" } };
    while (!over()) {
      try {
        const answer = await c.request(list);
        if (answer.status === 200 && (saved as ClusterPairing | null)?.main) { seen("windows", Date.now(), c.device ?? l.home); count += 1; }
      } catch { /* nobody coordinates yet */ }
      await pause(1_000); // As often as the app asks while something runs.
    }
    expect(count).toBeGreaterThan(0);
  }, HOURS);

  it.concurrent.skipIf(!existsSync(chrome))("the browser page, never loaded again", async () => {
    const l = await lab(), profile = mkdtempSync(join(tmpdir(), "kill-lab-browser-"));
    const browser = spawn(chrome, ["--headless=new", "--remote-debugging-port=0", `--user-data-dir=${profile}`, "--no-first-run", "--no-default-browser-check", "--disable-background-networking", "--use-mock-keychain", "about:blank"], { stdio: "ignore" });
    try {
      const portFile = join(profile, "DevToolsActivePort");
      for (let i = 0; i < 150 && !existsSync(portFile); i += 1) await pause(200);
      const port = readFileSync(portFile, "utf8").split("\n")[0];
      const page = (await (await fetch(`http://127.0.0.1:${port}/json/new?about:blank`, { method: "PUT" })).json()) as { webSocketDebuggerUrl: string };
      const socket = new WebSocket(page.webSocketDebuggerUrl), waiting = new Map<number, (r: any) => void>();
      await new Promise((resolve, reject) => { socket.onopen = resolve; socket.onerror = () => reject(new Error("the browser doesn't answer")); });
      let id = 0, loads = 0, last: { at: number; device: string } | null = null, count = 0;
      const byOrigin = new Map(Object.entries(l.devices).map(([device, url]) => [new URL(url).origin, device]));
      socket.onmessage = ({ data }) => {
        const m = JSON.parse(String(data));
        if (m.id) { waiting.get(m.id)?.(m.result); waiting.delete(m.id); }
        if (m.method === "Page.loadEventFired") loads += 1;
        if (m.method !== "Network.responseReceived") return;
        const { url, status } = m.params.response as { url: string; status: number }, at = new URL(url);
        if (status === 200 && at.pathname === "/api/v1/sessions" && byOrigin.has(at.origin)) last = { at: Date.now(), device: byOrigin.get(at.origin)! };
      };
      const send = (method: string, params = {}) => new Promise<any>((resolve) => { id += 1; waiting.set(id, resolve); socket.send(JSON.stringify({ id, method, params })); });
      const run = async (expression: string) => (await send("Runtime.evaluate", { expression, returnByValue: true, awaitPromise: true }))?.result?.value;
      await send("Page.enable"); await send("Network.enable"); await send("Runtime.enable");
      await send("Page.navigate", { url: l.url });
      while (!(await run("document.readyState==='complete'&&typeof cluster==='object'"))) await pause(200);
      await run(`localStorage.cantripToken=${JSON.stringify(l.token)}`);
      await send("Page.reload");
      await pause(1_000);
      while (!over() && !(await run("typeof cluster==='object'&&cluster.saved?.main===true&&cluster.saved.members.length>1"))) await pause(200);
      loads = 0;
      let written = 0;
      while (!over()) {
        const now = last as { at: number; device: string } | null;
        // What the person sees, too: the page says it is connected.
        if (now && now.at > written && await run("document.documentElement.dataset.cantripConnected==='true'")) { written = now.at; seen("web", now.at, now.device); count += 1; }
        await pause(200);
      }
      expect(loads).toBe(0);
      expect(count).toBeGreaterThan(0);
      socket.close();
    } finally {
      browser.kill();
      await new Promise((resolve) => (browser.exitCode === null && browser.signalCode === null ? browser.once("exit", resolve) : resolve(null)));
      rmSync(profile, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
    }
  }, HOURS);
});
