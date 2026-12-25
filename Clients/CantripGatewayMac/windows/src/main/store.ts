import { createHash, randomUUID } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";
import type { ClusterPairing } from "./clusterClient";
import { AccessServiceToken, normalizeFallbackURL, ServerConfig, validateAccessToken, validateServer, validateToken } from "./pairing";

/** Electron's safeStorage (DPAPI on Windows, Keychain on macOS); injected so tests can fake it. */
export interface SecretBox {
  isEncryptionAvailable(): boolean;
  encryptString(text: string): Buffer;
  decryptString(data: Buffer): string;
}

export const LOCAL_HOST_ID = "this-pc";

export interface Pairing {
  server: ServerConfig;
  token: string;
  /** Optional Cloudflare Access Service Token scoped strictly to `server.fallbackURL`. */
  accessToken?: AccessServiceToken | null;
  /** This PC's own key in that Mac's cluster, when it has one. */
  cluster?: ClusterPairing | null;
}

/** One saved Mac, like the Mac app's saved Cantrip Remote servers. */
export interface SavedServer extends Pairing {
  id: string;
}

export interface ServerList {
  servers: SavedServer[];
  /** The Mac this PC connects to; null when none is selected. */
  selectedID: string | null;
  /** Saved servers whose token can't be decrypted here (another Windows user, a reset profile). */
  unreadable: number;
}

interface StoredServer {
  id: string;
  server: ServerConfig;
  /** base64 of the encrypted token; never the token itself. */
  token: string;
  /** base64 of encrypted JSON `{ clientID, clientSecret }`, strictly bound to `server.fallbackURL`. */
  accessToken?: string;
  /** base64 of the encrypted `ClusterPairing`. Pairing again starts without it. */
  cluster?: string;
}

interface StoredFileV1 {
  version: 1;
  server: ServerConfig;
  token: string;
}

interface StoredFileV2 {
  version: 2;
  selectedID: string | null;
  servers: StoredServer[];
}

/** A fixed ID for a migrated version 1 pairing, from its addresses. */
function migratedID(server: Partial<ServerConfig> | undefined): string {
  const hex = createHash("sha256").update(JSON.stringify([server?.url ?? "", server?.directAddress ?? ""])).digest("hex").toUpperCase();
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20, 32)}`;
}

export class SettingsStore {
  constructor(private readonly file: string, private readonly box: SecretBox) {}

  private readFile(): StoredFileV2 {
    if (!existsSync(this.file)) return { version: 2, selectedID: null, servers: [] };
    let stored: StoredFileV1 | StoredFileV2;
    try {
      stored = JSON.parse(readFileSync(this.file, "utf8"));
    } catch {
      return { version: 2, selectedID: null, servers: [] };
    }
    // Version 1 held one pairing: it becomes the selected server, saved at once so its ID stays
    // the same for Settings' Select/Remove.
    if (stored?.version === 1 && typeof stored.token === "string") {
      const id = migratedID(stored.server);
      const migrated: StoredFileV2 = { version: 2, selectedID: id, servers: [{ id, server: stored.server, token: stored.token }] };
      try { this.writeFile(migrated); } catch { /* the ID is stable without the write */ }
      return migrated;
    }
    if (stored?.version !== 2 || !Array.isArray(stored.servers)) return { version: 2, selectedID: null, servers: [] };
    return stored;
  }

  private writeFile(stored: StoredFileV2): void {
    mkdirSync(dirname(this.file), { recursive: true });
    const temporary = `${this.file}.tmp`;
    writeFileSync(temporary, JSON.stringify(stored, null, 2), { mode: 0o600 });
    renameSync(temporary, this.file);
  }

  list(): ServerList {
    const stored = this.readFile();
    const servers: SavedServer[] = [];
    let unreadable = 0;
    for (const entry of stored.servers) {
      try {
        const server = validateServer(entry.server);
        const token = validateToken(this.box.decryptString(Buffer.from(entry.token, "base64")));
        let accessToken: AccessServiceToken | null = null;
        if (entry.accessToken && server.fallbackURL) {
          try {
            const parsed = JSON.parse(this.box.decryptString(Buffer.from(entry.accessToken, "base64"))) as Partial<AccessServiceToken>;
            accessToken = validateAccessToken(parsed.clientID, parsed.clientSecret);
          } catch {
            accessToken = null;
          }
        }
        let cluster: ClusterPairing | null = null;
        if (entry.cluster) {
          try {
            cluster = JSON.parse(this.box.decryptString(Buffer.from(entry.cluster, "base64"))) as ClusterPairing;
          } catch { /* enrolled again */ }
        }
        servers.push({
          id: String(entry.id),
          server,
          token,
          ...(accessToken ? { accessToken } : {}),
          ...(cluster ? { cluster } : {}),
        });
      } catch {
        unreadable++;
      }
    }
    const selectedID = stored.selectedID === LOCAL_HOST_ID || servers.some((server) => server.id === stored.selectedID)
      ? stored.selectedID
      : null;
    return { servers, selectedID, unreadable };
  }

  /** The selected Mac's pairing, or null. */
  load(): Pairing | null {
    const list = this.list();
    if (list.selectedID === LOCAL_HOST_ID) return null;
    const selected = list.servers.find((server) => server.id === list.selectedID);
    return selected
      ? { server: selected.server, token: selected.token, ...(selected.accessToken ? { accessToken: selected.accessToken } : {}), ...(selected.cluster ? { cluster: selected.cluster } : {}) }
      : null;
  }

  private encrypt(token: string): string {
    if (!this.box.isEncryptionAvailable()) {
      throw new Error("Windows can't encrypt the pairing token for this account, so it wasn't saved.");
    }
    return this.box.encryptString(validateToken(token)).toString("base64");
  }

  private encryptAccessToken(token: AccessServiceToken): string {
    if (!this.box.isEncryptionAvailable()) {
      throw new Error("Windows can't encrypt the Access Service Token for this account, so it wasn't saved.");
    }
    const validated = validateAccessToken(token.clientID, token.clientSecret);
    if (!validated) throw new Error("Access Service Token is empty.");
    return this.box.encryptString(JSON.stringify(validated)).toString("base64");
  }

  /**
   * Adds a Mac, or updates the saved one with the same addresses. It becomes the selected Mac when
   * asked to or when nothing is selected.
   */
  add(
    server: ServerConfig,
    token: string,
    options: { select?: boolean; accessToken?: AccessServiceToken | null } = {},
  ): SavedServer {
    const stored = this.readFile();
    const config = validateServer(server);
    const validatedAccess = config.fallbackURL && options.accessToken
      ? validateAccessToken(options.accessToken.clientID, options.accessToken.clientSecret)
      : null;
    const entry: StoredServer = {
      id: randomUUID().toUpperCase(),
      server: config,
      token: this.encrypt(token),
      ...(validatedAccess ? { accessToken: this.encryptAccessToken(validatedAccess) } : {}),
    };
    const same = stored.servers.findIndex((item) =>
      item.server.url === config.url && item.server.directAddress === config.directAddress);
    if (same >= 0) {
      const existing = stored.servers[same];
      entry.id = existing.id;
      // Preserve an existing Access token only if fallbackURL is unchanged and no replacement was supplied.
      if (!entry.accessToken && options.accessToken === undefined && config.fallbackURL && existing.server.fallbackURL === config.fallbackURL && existing.accessToken) {
        entry.accessToken = existing.accessToken;
      }
      stored.servers[same] = entry;
    } else {
      stored.servers.push(entry);
    }
    if (options.select || !stored.selectedID || !stored.servers.some((item) => item.id === stored.selectedID)) {
      stored.selectedID = entry.id;
    }
    this.writeFile(stored);
    const reloaded = this.list().servers.find((item) => item.id === entry.id);
    return reloaded ?? { id: entry.id, server: config, token: validateToken(token), ...(validatedAccess ? { accessToken: validatedAccess } : {}) };
  }

  /**
   * Updates a saved server's fallback HTTPS URL and/or Cloudflare Access Service Token in place
   * without unpairing. Changing or clearing `fallbackURL` automatically clears any prior Access token
   * unless a new token is explicitly supplied for the new URL.
   */
  updateFallback(
    id: string,
    rawFallbackURL: string,
    options: { accessToken?: AccessServiceToken | null; clearAccessToken?: boolean } = {},
  ): SavedServer {
    const stored = this.readFile();
    const entry = stored.servers.find((item) => item.id === id);
    if (!entry) throw new Error("That saved server no longer exists.");
    const nextFallback = normalizeFallbackURL(rawFallbackURL);
    const nextServer = validateServer({ ...entry.server, fallbackURL: nextFallback });
    const prevFallback = entry.server.fallbackURL ?? "";
    const urlChanged = prevFallback !== (nextServer.fallbackURL ?? "");
    entry.server = nextServer;

    if (!nextServer.fallbackURL || options.clearAccessToken) {
      delete entry.accessToken;
    } else if (options.accessToken) {
      entry.accessToken = this.encryptAccessToken(options.accessToken);
    } else if (urlChanged) {
      // Never re-bind previously saved Access credentials to a different fallback origin.
      delete entry.accessToken;
    }

    this.writeFile(stored);
    const updated = this.list().servers.find((item) => item.id === id);
    if (!updated) throw new Error("Could not read back the updated server.");
    return updated;
  }

  /** Saves or forgets this PC's own key in a saved Mac's cluster. */
  setCluster(id: string, cluster: ClusterPairing | null): void {
    const stored = this.readFile();
    const entry = stored.servers.find((item) => item.id === id);
    if (!entry) return;
    if (!cluster) delete entry.cluster;
    else {
      if (!this.box.isEncryptionAvailable()) throw new Error("Windows can't encrypt this PC's key for this account, so it wasn't saved.");
      entry.cluster = this.box.encryptString(JSON.stringify(cluster)).toString("base64");
    }
    this.writeFile(stored);
  }

  /** Replaces a saved Mac's token, keeping its addresses and ID (the Mac replaced its pairing token). */
  setToken(id: string, token: string): void {
    const stored = this.readFile();
    const entry = stored.servers.find((item) => item.id === id);
    if (!entry) throw new Error("That saved Mac no longer exists.");
    entry.token = this.encrypt(token);
    this.writeFile(stored);
  }

  select(id: string | null): void {
    const stored = this.readFile();
    if (id !== null && id !== LOCAL_HOST_ID && !stored.servers.some((item) => item.id === id)) {
      throw new Error("That saved Mac no longer exists.");
    }
    stored.selectedID = id;
    this.writeFile(stored);
  }

  remove(id: string): void {
    const stored = this.readFile();
    stored.servers = stored.servers.filter((item) => item.id !== id);
    if (stored.selectedID === id) stored.selectedID = null;
    if (stored.servers.length) this.writeFile(stored);
    else this.clear();
  }

  clear(): void {
    rmSync(this.file, { force: true });
  }
}
