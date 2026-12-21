import { spawn, spawnSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { findChromiumBinary } from "./harness/chromium";

/**
 * Loads Windows PowerShell and Chrome once before the suite, on Windows.
 *
 * Their first start on a fresh machine reads them from disk. PowerShell takes 2.6 s on an idle CI
 * runner against 0.26 s from then on, and took over 10 s beside 76 other test files. The tests
 * that start them then timed the runner's disk, and their limits ended them now and then.
 */
export default async function setup(): Promise<void> {
  if (process.platform !== "win32") return;
  const shell = spawnSync("powershell.exe",
    ["-NoLogo", "-NoProfile", "-NonInteractive", "-InputFormat", "None", "-Command", "'ready' | ForEach-Object { $_ }"],
    { encoding: "utf8", timeout: 60_000, windowsHide: true });
  if (shell.status !== 0 || !shell.stdout.includes("ready")) {
    throw new Error(`Windows PowerShell didn't start: ${shell.error?.message ?? shell.stderr}`);
  }
  const chromium = findChromiumBinary();
  if (chromium) await loadChromium(chromium);
}

/** Starts a headless page with its own profile, as the browser tests do, and closes it. */
async function loadChromium(binary: string): Promise<void> {
  const profile = mkdtempSync(join(tmpdir(), "cantrip-chrome-load-"));
  const chrome = spawn(binary, [
    "--headless=new", "--no-first-run", "--no-default-browser-check", "--disable-gpu",
    "--remote-debugging-port=0", `--user-data-dir=${profile}`, "about:blank",
  ], { stdio: ["ignore", "ignore", "pipe"] });
  const exited = new Promise<void>((resolve) => { chrome.once("exit", () => resolve()); });
  try {
    await new Promise<void>((resolve, reject) => {
      let stderr = "";
      const timer = setTimeout(() => reject(new Error(`Chrome didn't start: ${stderr}`)), 60_000);
      chrome.once("error", reject);
      chrome.once("exit", (code) => reject(new Error(`Chrome exited early (${code}): ${stderr}`)));
      chrome.stderr.on("data", (chunk: Buffer) => {
        stderr += chunk.toString("utf8");
        if (!stderr.includes("DevTools listening on ")) return;
        clearTimeout(timer);
        resolve();
      });
    });
  } finally {
    spawnSync("taskkill", ["/pid", String(chrome.pid), "/T", "/F"], { windowsHide: true });
    await exited;
    rmSync(profile, { recursive: true, force: true, maxRetries: 10, retryDelay: 200 });
  }
}
