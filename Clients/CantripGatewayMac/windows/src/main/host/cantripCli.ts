import { existsSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { encodeQR } from "../../gateway/ui/settings/qr";
import { formatTerminalQR, sendCliCommand } from "./cliPipe";

/** Resolves the local Cantrip userData cli-endpoint.json path (supports override via CANTRIP_HOST_DATA_DIR). */
export function defaultCliEndpointFile(): string {
  if (process.env.CANTRIP_HOST_DATA_DIR) {
    return join(process.env.CANTRIP_HOST_DATA_DIR, "cli-endpoint.json");
  }
  const appData = process.env.APPDATA || join(homedir(), "AppData", "Roaming");
  const candidates =
    process.platform === "win32"
      ? [join(appData, "Cantrip", "host", "cli-endpoint.json"), join(appData, "Cantrip Gateway", "host", "cli-endpoint.json")]
      : [
        join(homedir(), "Library", "Application Support", "Cantrip", "host", "cli-endpoint.json"),
        join(homedir(), ".config", "Cantrip", "host", "cli-endpoint.json"),
      ];
  return candidates.find((p) => existsSync(p)) ?? candidates[0];
}

export async function runCantripCli(argv: string[], endpointFile = defaultCliEndpointFile()): Promise<number> {
  const args = argv.filter((a) => a !== "--cli");
  const wantJSON = args.includes("--json");
  const noQR = args.includes("--no-qr");
  const positional = args.filter((a) => !a.startsWith("--"));
  const cmd = (positional[0] ?? "help").toLowerCase();
  const rest = positional.slice(1);

  if (cmd === "help" || cmd === "-h" || cmd === "--help") {
    console.log([
      "Cantrip for Windows CLI",
      "",
      "Usage: cantrip <command> [args] [--json]",
      "  status                    Show local host status, ports, and active tab count",
      "  pair [--no-qr] [--json]   Print cantripagent://pair link and terminal QR code",
      "  hooks [list|logs]         Inspect host-owned Cantrip Hooks and fire log",
      "  goal [list|pause|resume|cancel] [id]",
      "  lease [list|release] [id]",
      "  tab [list|new]            List or create local host tabs",
      "  config [get|set] [k] [v]  Read or update host settings",
      "  cluster status|join|leave|approve|cordon|uncordon|drain|remove|recovery-key|hold|lease|secret|migrate",
    ].join("\n"));
    return 0;
  }

  if (cmd === "cluster") {
    const idx = args.findIndex((a) => a.toLowerCase() === "cluster");
    const workers = join(homedir(), ".cache", "Cantrip", "fleet", "workers.json");
    const { runClusterCli, clusterPaths, hostKeyStore } = await import("./cluster/clusterCli.js");
    const paths = clusterPaths(dirname(endpointFile), workers);
    return runClusterCli(args.slice(idx + 1), paths, {
      keyStore: hostKeyStore(paths),
      // The app may not be running; it reads the files when it starts.
      announce: async () => void (await sendCliCommand(endpointFile, "cluster-changed", [], {}).catch(() => undefined)),
      out: (l) => console.log(l),
      err: (l) => console.error(l),
      env: process.env,
      stdinIsTTY: !!process.stdin.isTTY,
      stdoutIsTTY: !!process.stdout.isTTY,
      readStdin: async () => {
        if (process.stdin.isTTY) return "";
        let text = "";
        for await (const chunk of process.stdin) text += String(chunk);
        return text;
      },
      prompt: async (q) => {
        const { createInterface } = await import("node:readline/promises");
        const rl = createInterface({ input: process.stdin, output: process.stdout });
        try {
          return await rl.question(q);
        } finally {
          rl.close();
        }
      },
      now: () => Date.now(),
    });
  }

  const reply = await sendCliCommand(endpointFile, cmd, rest, { json: wantJSON, noQR });
  if (!reply.ok) {
    if (wantJSON) console.log(JSON.stringify(reply));
    else console.error(`cantrip: ${reply.error ?? "Command failed."}`);
    return 1;
  }

  if (wantJSON) {
    console.log(JSON.stringify(reply.data, null, 2));
    return 0;
  }

  const data = (reply.data ?? {}) as Record<string, unknown>;
  if (cmd === "pair" && typeof data.link === "string") {
    console.log(`Host: ${String(data.hostName ?? "Windows PC")}`);
    if (data.directAddress) console.log(`Direct LAN (TLS-PSK): ${String(data.directAddress)}`);
    if (data.tailscaleURL) console.log(`Tailscale HTTPS: ${String(data.tailscaleURL)}`);
    console.log(`\nPairing link:\n${data.link}\n`);
    if (!noQR) {
      try {
        const qr = encodeQR(data.link);
        console.log(formatTerminalQR(qr.modules, qr.size));
      } catch { /* fallback to link only */ }
    }
    return 0;
  }

  if (cmd === "status") {
    console.log(`Cantrip Windows Host v${String(data.version ?? "?")} (${String(data.hostName ?? "Windows PC")})`);
    console.log(`Loopback: http://127.0.0.1:${String(data.loopbackPort ?? "?")}`);
    console.log(`Remote access: ${data.remoteAccessEnabled ? "ON" : "OFF"}${data.lanPort ? ` (LAN TLS-PSK :${String(data.lanPort)})` : ""}`);
    if (data.tailscaleURL) console.log(`Tailscale HTTPS: ${String(data.tailscaleURL)}`);
    console.log(`Backend: ${String(data.backend ?? "?")} · Tabs: ${String(data.tabs ?? 0)} (${String(data.running ?? 0)} running)`);
    return 0;
  }

  console.log(JSON.stringify(reply.data, null, 2));
  return 0;
}

if (require.main === module) {
  void runCantripCli(process.argv.slice(2)).then((code) => process.exit(code));
}
