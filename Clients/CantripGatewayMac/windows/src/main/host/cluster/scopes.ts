// Where each Windows host setting's value belongs once there is more than one device (design 19.3).
// Every manifest key has exactly one scope; cluster-settings.test.ts fails for a new key without one.
// Nothing here changes a single device: scopes are added only in a cluster.
export type SettingScope = "cluster" | "clusterSigned" | "device" | "deviceSeeded" | "pinned" | "secret";

export const SCOPES: Record<SettingScope, readonly string[]> = {
  cluster: ["backend", "claudeModel", "claudeEffort", "copilotModel", "copilotEffort", "copilotContextTier", "codexModel", "codexEffort", "agyModel", "agyEffort", "backendAutoUpdate"],
  clusterSigned: ["allowActions"],
  device: [
    "remoteAccessEnabled", "hostName", "lanPort", "tailscaleURL", "directStatus", "configureTailscale", "showPairingLink", "rotatePairingToken",
    "keepRunningInBackground", "launchAtLogin", "globalHotkey", "defaultWorkdir", "claudePath", "copilotPath", "codexPath", "agyPath",
    "localBaseURL", "localModel", "platformInfo", "hostNameInfo",
  ],
  deviceSeeded: [],
  pinned: ["memoryDir"],
  secret: ["localAPIKey"],
};

/** Cluster values with their own screen, so they aren't manifest fields. */
export const UNLISTED = ["limitFallbackEntries"] as const;

const byKey = new Map<string, SettingScope>();
for (const [scope, keys] of Object.entries(SCOPES) as Array<[SettingScope, readonly string[]]>) for (const key of keys) byKey.set(key, scope);

export function scopeOf(key: string): SettingScope | null {
  return byKey.get(key) ?? null;
}

export function isClusterScope(scope: SettingScope | null): boolean {
  return scope === "cluster" || scope === "clusterSigned";
}
