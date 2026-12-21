// "Is the owner here?" before this PC's key signs anything: Windows Hello (face, fingerprint or PIN)
// through UserConsentVerifier. Fails closed: no Hello, a cancel or an error means nothing is signed.
import { execFile } from "node:child_process";
import { encodedCommand, powershellPath } from "./keyStore";

export type Presence = "verified" | "canceled" | "unavailable";
export type ConfirmOwner = (reason: string) => Promise<Presence>;

export const HELLO_SCRIPT = String.raw`
$ErrorActionPreference = 'Stop'
$reason = [Console]::In.ReadToEnd()
Add-Type -AssemblyName System.Runtime.WindowsRuntime
$null = [Windows.Security.Credentials.UI.UserConsentVerifier, Windows.Security.Credentials.UI, ContentType = WindowsRuntime]
$asTask = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object { $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation${"`"}1' })[0]
function Await($op, $type) { $t = $asTask.MakeGenericMethod($type).Invoke($null, @($op)); $t.Wait(); $t.Result }
$ready = Await ([Windows.Security.Credentials.UI.UserConsentVerifier]::CheckAvailabilityAsync()) ([Windows.Security.Credentials.UI.UserConsentVerifierAvailability])
if ("$ready" -ne 'Available') { [Console]::Out.Write("unavailable"); exit 0 }
$result = Await ([Windows.Security.Credentials.UI.UserConsentVerifier]::RequestVerificationAsync($reason)) ([Windows.Security.Credentials.UI.UserConsentVerificationResult])
if ("$result" -eq 'Verified') { [Console]::Out.Write("verified") } else { [Console]::Out.Write("canceled") }
`;

/** Only the exact word counts as a yes. */
export function presenceFrom(output: string, failed: boolean): Presence {
  if (failed) return "unavailable";
  const word = output.trim();
  return word === "verified" ? "verified" : word === "canceled" ? "canceled" : "unavailable";
}

export const windowsHello: ConfirmOwner = (reason) =>
  new Promise((resolve) => {
    if (process.platform !== "win32") return resolve("unavailable");
    const child = execFile(
      powershellPath(),
      ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-EncodedCommand", encodedCommand(HELLO_SCRIPT)],
      { windowsHide: true, timeout: 120_000, encoding: "utf8" },
      (error, stdout) => resolve(presenceFrom(stdout, !!error)),
    );
    child.stdin?.on("error", () => undefined);
    child.stdin?.end(reason);
  });
