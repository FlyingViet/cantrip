// Delivery of cluster secrets to one command (design section 11.2 items 4-6):
// the audit entry is written before the value is released, the value goes to the
// command's environment only, and everything the command prints is masked.
import { spawn } from "node:child_process";
import type { DeviceKeyPair } from "./crypto";
import type { ClusterKernel } from "./kernel";

/** Every form a value commonly takes when re-encoded by a command. Best effort, as on macOS. */
export function maskForms(value: string): string[] {
  const forms = new Set<string>([value]);
  const buf = Buffer.from(value, "utf8");
  forms.add(buf.toString("base64"));
  forms.add(buf.toString("base64").replace(/=+$/, ""));
  forms.add(buf.toString("hex"));
  forms.add(encodeURIComponent(value));
  forms.add(JSON.stringify(value).slice(1, -1));
  return [...forms].filter((f) => f.length >= 6).sort((a, b) => b.length - a.length);
}

export class Masker {
  private forms: string[];
  constructor(values: string[]) {
    this.forms = values.flatMap(maskForms);
  }
  mask(text: string): string {
    let out = text;
    for (const f of this.forms) out = out.split(f).join("••••");
    return out;
  }
}

export interface DeliveryResult {
  code: number;
  output: string; // masked stdout + stderr, the only form anyone sees
}

/**
 * Runs `command` with `vars` (ENV_NAME -> secret name) opened on `device`. The device's
 * own secret key is masked as well, so a command that reads the key file cannot print it.
 */
export async function runWithClusterSecrets(
  kernel: ClusterKernel,
  device: { id: string; key: DeviceKeyPair },
  vars: Record<string, string>,
  command: string,
  args: string[],
  opts: { job: string; now: number; cwd?: string; baseEnv?: Record<string, string | undefined> },
): Promise<DeliveryResult> {
  const env: Record<string, string> = {};
  for (const [k, v] of Object.entries(opts.baseEnv ?? process.env)) if (v !== undefined) env[k] = v;
  const values: string[] = [device.key.secretKey];
  for (const [variable, name] of Object.entries(vars)) {
    const envelope = kernel.envelope(name);
    const plain = kernel.openSecret(name, device);
    // Audit before release: the chain entry exists even if the job never finishes.
    kernel.appendAudit({ secret: name, version: envelope!.version, job: opts.job, at: opts.now }, device);
    const text = Buffer.from(plain).toString("utf8");
    plain.fill(0);
    env[variable] = text;
    values.push(text);
  }
  env.CANTRIP_SECRET_RUN = "1";
  const masker = new Masker(values);
  return new Promise((resolve, reject) => {
    const child = spawn(command, args, { cwd: opts.cwd, env, stdio: ["ignore", "pipe", "pipe"] });
    let raw = "";
    child.stdout.on("data", (c) => (raw += String(c)));
    child.stderr.on("data", (c) => (raw += String(c)));
    child.on("error", reject);
    child.on("close", (code) => resolve({ code: code ?? 1, output: masker.mask(raw) }));
  });
}
