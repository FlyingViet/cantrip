import { cpSync, existsSync, mkdirSync, renameSync } from "node:fs";
import { dirname, join } from "node:path";

/**
 * Seamlessly migrates existing DPAPI-encrypted remote Mac pairings (`settings.json`), Electron's
 * `Local State` (`os_crypt.encrypted_key` needed to decrypt `safeStorage` blobs), window bounds,
 * and local Windows host state (`host/`) from the legacy `Cantrip Gateway` userData folder into
 * the unified `Cantrip` userData folder. Must run synchronously BEFORE `app.whenReady()` so
 * Chromium loads the migrated `Local State` key. Never overwrites existing `settings.json`.
 */
export function migrateLegacyGatewayUserData(currentUserDataDir: string, legacyDirOverride?: string): {
  migratedSettings: boolean;
  migratedHost: boolean;
  migratedLocalState: boolean;
} {
  const legacyDir = legacyDirOverride ?? join(dirname(currentUserDataDir), "Cantrip Gateway");
  if (!existsSync(legacyDir) || legacyDir.toLowerCase() === currentUserDataDir.toLowerCase()) {
    return { migratedSettings: false, migratedHost: false, migratedLocalState: false };
  }

  let migratedSettings = false;
  let migratedHost = false;
  let migratedLocalState = false;

  const legacySettings = join(legacyDir, "settings.json");
  const targetSettings = join(currentUserDataDir, "settings.json");
  if (existsSync(legacySettings) && !existsSync(targetSettings)) {
    mkdirSync(currentUserDataDir, { recursive: true });
    // Copy Chromium's Local State (os_crypt.encrypted_key) alongside settings.json so DPAPI-wrapped
    // safeStorage blobs decrypt cleanly even if an older Cantrip install left an unrelated Local State.
    const legacyLocalState = join(legacyDir, "Local State");
    const targetLocalState = join(currentUserDataDir, "Local State");
    if (existsSync(legacyLocalState)) {
      if (existsSync(targetLocalState)) {
        const backup = join(currentUserDataDir, "Local State.pre-migration.bak");
        if (!existsSync(backup)) {
          try { renameSync(targetLocalState, backup); } catch { /* ignore */ }
        }
      }
      cpSync(legacyLocalState, targetLocalState, { force: true });
      migratedLocalState = true;
    }
    cpSync(legacySettings, targetSettings, { errorOnExist: true, force: false });
    migratedSettings = true;

    const legacyWindow = join(legacyDir, "window.json");
    const targetWindow = join(currentUserDataDir, "window.json");
    if (existsSync(legacyWindow) && !existsSync(targetWindow)) {
      try { cpSync(legacyWindow, targetWindow, { errorOnExist: true, force: false }); } catch { /* ignore */ }
    }
  }

  const legacyHost = join(legacyDir, "host");
  const targetHost = join(currentUserDataDir, "host");
  if (existsSync(legacyHost) && !existsSync(targetHost)) {
    mkdirSync(currentUserDataDir, { recursive: true });
    cpSync(legacyHost, targetHost, { recursive: true, errorOnExist: true, force: false });
    migratedHost = true;
  }

  return { migratedSettings, migratedHost, migratedLocalState };
}
