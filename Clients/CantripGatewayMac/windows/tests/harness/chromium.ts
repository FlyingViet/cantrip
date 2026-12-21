import { existsSync, readdirSync } from "node:fs";
import { join } from "node:path";

/** The installed Chrome, Edge or Chromium the browser tests drive, or null. */
export function findChromiumBinary(): string | null {
  if (process.env.CHROME_PATH && existsSync(process.env.CHROME_PATH)) return process.env.CHROME_PATH;
  if (process.platform === "darwin") {
    try {
      const apps = readdirSync("/Applications").filter((name) => /\.app$/i.test(name));
      for (const pattern of [/chrome\.app$/i, /^chromium\.app$/i, /edge\.app$/i]) {
        const match = apps.find((name) => pattern.test(name));
        if (!match) continue;
        const bin = join("/Applications", match, "Contents", "MacOS", match.replace(/\.app$/i, ""));
        if (existsSync(bin)) return bin;
      }
    } catch { /* ignore */ }
    return null;
  }
  if (process.platform === "win32") {
    for (const root of [process.env.ProgramFiles, process.env["ProgramFiles(x86)"]].filter(Boolean) as string[]) {
      try {
        for (const vendor of readdirSync(root)) {
          for (const rel of ["Chrome\\Application\\chrome.exe", "Edge\\Application\\msedge.exe"]) {
            const candidate = join(root, vendor, rel);
            if (existsSync(candidate)) return candidate;
          }
        }
      } catch { /* ignore */ }
    }
    return null;
  }
  for (const bin of ["/usr/bin/chromium", "/usr/bin/chromium-browser"]) {
    if (existsSync(bin)) return bin;
  }
  try {
    const match = readdirSync("/usr/bin").find((name) => /-chrome$/i.test(name));
    if (match) return join("/usr/bin", match);
  } catch { /* ignore */ }
  return null;
}
