import { cpSync, existsSync, mkdirSync } from "node:fs";
import { dirname, join } from "node:path";

/**
 * Seamlessly migrates existing DPAPI-encrypted remote Mac pairings (`settings.json`) and local
 * Windows host state (`host/`) from the legacy `Cantrip Gateway` userData folder into the unified
 * `Cantrip` userData folder. Windows DPAPI keys are scoped to the OS user account (not exe path),
 * so migrated tokens decrypt immediately with zero re-pairing. Never overwrites existing files.
 */
export function migrateLegacyGatewayUserData(currentUserDataDir: string, legacyDirOverride?: string): {
  migratedSettings: boolean;
  migratedHost: boolean;
} {
  const legacyDir = legacyDirOverride ?? join(dirname(currentUserDataDir), "Cantrip Gateway");
  if (!existsSync(legacyDir) || legacyDir.toLowerCase() === currentUserDataDir.toLowerCase()) {
    return { migratedSettings: false, migratedHost: false };
  }

  let migratedSettings = false;
  let migratedHost = false;

  const legacySettings = join(legacyDir, "settings.json");
  const targetSettings = join(currentUserDataDir, "settings.json");
  if (existsSync(legacySettings) && !existsSync(targetSettings)) {
    mkdirSync(currentUserDataDir, { recursive: true });
    cpSync(legacySettings, targetSettings, { errorOnExist: true, force: false });
    migratedSettings = true;
  }

  const legacyHost = join(legacyDir, "host");
  const targetHost = join(currentUserDataDir, "host");
  if (existsSync(legacyHost) && !existsSync(targetHost)) {
    mkdirSync(currentUserDataDir, { recursive: true });
    cpSync(legacyHost, targetHost, { recursive: true, errorOnExist: true, force: false });
    migratedHost = true;
  }

  return { migratedSettings, migratedHost };
}
