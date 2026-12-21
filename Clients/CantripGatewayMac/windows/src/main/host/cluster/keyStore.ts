// Where the Windows host keeps its device key: Windows Credential Manager (DPAPI, this user only),
// through CredRead/CredWrite/CredDelete. The key travels over the helper's stdin and stdout pipes,
// never in arguments, the environment or a file. The Linux member and tests use a private file.
import { execFileSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { generateDeviceKey, type DeviceKeyPair } from "./crypto";
import { ClusterError } from "./errors";

export interface DeviceKeyStore {
  load(): DeviceKeyPair | null;
  save(key: DeviceKeyPair): void;
  delete(): void;
}

function parseKey(text: string): DeviceKeyPair | null {
  try {
    const key = JSON.parse(text) as DeviceKeyPair;
    return typeof key.publicKey === "string" && typeof key.secretKey === "string" ? { publicKey: key.publicKey, secretKey: key.secretKey } : null;
  } catch {
    return null;
  }
}

export function fileKeyStore(path: string): DeviceKeyStore {
  return {
    load: () => (existsSync(path) ? parseKey(readFileSync(path, "utf8")) : null),
    save: (key) => {
      mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
      const tmp = `${path}.${process.pid}.tmp`;
      writeFileSync(tmp, JSON.stringify(key), { mode: 0o600 });
      try {
        chmodSync(tmp, 0o600);
      } catch {
        /* Windows */
      }
      renameSync(tmp, path);
    },
    delete: () => rmSync(path, { force: true }),
  };
}

export const CREDENTIAL_TARGET = "Cantrip Cluster/device-key";

/** Reads one JSON line {op, target, value?} from stdin. Exit 0 = done, 3 = not found, 1 = failed. */
const CREDENTIAL_SCRIPT = String.raw`
$ErrorActionPreference = 'Stop'
$r = [Console]::In.ReadToEnd() | ConvertFrom-Json
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class CantripCred {
  [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
  public struct CREDENTIAL {
    public int Flags; public int Type; public string TargetName; public string Comment;
    public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
    public int CredentialBlobSize; public IntPtr CredentialBlob; public int Persist;
    public int AttributeCount; public IntPtr Attributes; public string TargetAlias; public string UserName;
  }
  [DllImport("advapi32.dll", EntryPoint = "CredReadW", CharSet = CharSet.Unicode, SetLastError = true)]
  static extern bool CredRead(string target, int type, int flags, out IntPtr cred);
  [DllImport("advapi32.dll", EntryPoint = "CredWriteW", CharSet = CharSet.Unicode, SetLastError = true)]
  static extern bool CredWrite(ref CREDENTIAL cred, int flags);
  [DllImport("advapi32.dll", EntryPoint = "CredDeleteW", CharSet = CharSet.Unicode, SetLastError = true)]
  static extern bool CredDelete(string target, int type, int flags);
  [DllImport("advapi32.dll")] static extern void CredFree(IntPtr p);
  public static int Error;
  public static string Read(string target) {
    IntPtr p;
    if (!CredRead(target, 1, 0, out p)) { Error = Marshal.GetLastWin32Error(); return null; }
    try {
      var c = (CREDENTIAL)Marshal.PtrToStructure(p, typeof(CREDENTIAL));
      var b = new byte[c.CredentialBlobSize];
      Marshal.Copy(c.CredentialBlob, b, 0, b.Length);
      return System.Text.Encoding.UTF8.GetString(b);
    } finally { CredFree(p); }
  }
  public static bool Write(string target, string value) {
    var b = System.Text.Encoding.UTF8.GetBytes(value);
    var c = new CREDENTIAL();
    c.Type = 1; c.TargetName = target; c.UserName = "Cantrip"; c.Persist = 2; c.CredentialBlobSize = b.Length;
    c.CredentialBlob = Marshal.AllocHGlobal(b.Length);
    try {
      Marshal.Copy(b, 0, c.CredentialBlob, b.Length);
      if (CredWrite(ref c, 0)) return true;
      Error = Marshal.GetLastWin32Error(); return false;
    } finally { Marshal.FreeHGlobal(c.CredentialBlob); }
  }
  public static bool Delete(string target) {
    if (CredDelete(target, 1, 0)) return true;
    Error = Marshal.GetLastWin32Error(); return Error == 1168;
  }
}
'@
if ($r.op -eq 'read') {
  $v = [CantripCred]::Read($r.target)
  if ($null -eq $v) { if ([CantripCred]::Error -eq 1168) { exit 3 }; [Console]::Error.Write([CantripCred]::Error); exit 1 }
  [Console]::Out.Write($v)
} elseif ($r.op -eq 'write') {
  if (-not [CantripCred]::Write($r.target, $r.value)) { [Console]::Error.Write([CantripCred]::Error); exit 1 }
} elseif ($r.op -eq 'delete') {
  if (-not [CantripCred]::Delete($r.target)) { [Console]::Error.Write([CantripCred]::Error); exit 1 }
}
`;

export function powershellPath(): string {
  return join(process.env.SystemRoot ?? "C:\\Windows", "System32", "WindowsPowerShell", "v1.0", "powershell.exe");
}

export function encodedCommand(script: string): string {
  return Buffer.from(script, "utf16le").toString("base64");
}

/** Runs the helper; tests replace it. Returns stdout, or null when there is no such credential. */
export type CredentialHelper = (request: { op: "read" | "write" | "delete"; target: string; value?: string }) => string | null;

export const credentialHelper: CredentialHelper = (request) => {
  try {
    return execFileSync(powershellPath(), ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-EncodedCommand", encodedCommand(CREDENTIAL_SCRIPT)], {
      input: JSON.stringify(request),
      encoding: "utf8",
      windowsHide: true,
      timeout: 30_000,
      stdio: ["pipe", "pipe", "pipe"],
    });
  } catch (e) {
    const failure = e as { status?: number | null; stderr?: string };
    if (failure.status === 3) return null;
    // The error number only: the helper never prints the value.
    const code = /^\d+$/.exec(String(failure.stderr ?? "").trim())?.[0] ?? String(failure.status ?? "no answer");
    throw new ClusterError("key-store", `Windows Credential Manager refused this PC's cluster key (${code}).`, 500);
  }
};

/** `legacyFile` is the key file earlier builds wrote; it moves in once and is deleted after a read-back. */
export function credentialKeyStore(legacyFile: string, helper: CredentialHelper = credentialHelper, target = CREDENTIAL_TARGET): DeviceKeyStore {
  const legacy = fileKeyStore(legacyFile);
  const write = (key: DeviceKeyPair) => {
    helper({ op: "write", target, value: JSON.stringify(key) });
    const back = parseKey(helper({ op: "read", target }) ?? "");
    if (back?.secretKey !== key.secretKey) throw new ClusterError("key-store", "Windows Credential Manager didn't keep this PC's cluster key.", 500);
  };
  return {
    load: () => {
      const old = legacy.load();
      if (old) {
        write(old);
        legacy.delete();
        return old;
      }
      const text = helper({ op: "read", target });
      return text === null ? null : parseKey(text);
    },
    save: write,
    delete: () => {
      helper({ op: "delete", target });
      legacy.delete();
    },
  };
}

export function loadOrCreate(store: DeviceKeyStore): DeviceKeyPair {
  const existing = store.load();
  if (existing) return existing;
  const key = generateDeviceKey();
  store.save(key);
  return key;
}
