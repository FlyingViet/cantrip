/**
 * Pairing data, validated the way Cantrip Agent and the Mac's Home window validate it.
 * Link: cantripagent://pair?v=1&name=<label>&token=<token>[&url=<https>][&direct=<host:port>][&tailscaleOnly=1]
 */

export interface ServerConfig {
  /** Display only. */
  name: string;
  /** Normalized HTTPS origin with a trailing slash (Tailscale Serve), or "". */
  url: string;
  /** host:port of the Mac's encrypted TLS-PSK listener, or "". */
  directAddress: string;
  /** Skip the direct (TLS-PSK) route and use only the HTTPS URL(s). */
  tailscaleOnly: boolean;
  /** Optional HTTPS fallback URL (e.g. Cloudflare Tunnel) used if direct & primary fail, or "". */
  fallbackURL?: string;
}

/** Cloudflare Access Service Token headers, kept encrypted at rest and never logged. */
export interface AccessServiceToken {
  clientID: string;
  clientSecret: string;
}

import { sendOverPSK, TICKET_PSK_IDENTITY } from "./transport";

export interface PairingLink extends ServerConfig {
  token: string;
  /** Single-use ephemeral ticket (`ctpt_...`) redeemed via `POST /api/v1/pair/exchange`. */
  ticket?: string;
  /** Ephemeral Direct-LAN TLS-PSK bootstrap `host:port` keyed by `ticket`. */
  pairDirectAddress?: string;
}

export class PairingError extends Error {}

const LINK_FIELDS = new Set(["v", "name", "token", "ticket", "exp", "url", "direct", "pairDirect", "tailscaleOnly", "fallback"]);
const RETRY = "Run cantrip pair on the Mac again.";
export const DIRECT_EXAMPLE = "192.168.0.20:8766";
const MAX_ACCESS_FIELD_LENGTH = 512;

export function validateToken(raw: string): string {
  const token = raw.trim();
  if (token.length < 32 || token.length > 128 || !/^[A-Za-z0-9_-]+$/.test(token)) {
    throw new PairingError("The pairing token must be 32 to 128 letters, numbers, dashes or underscores. Copy it from Cantrip's Remote control settings on the Mac.");
  }
  return token;
}

export function validatePairingTicket(raw: string): string {
  const ticket = raw.trim();
  if (!ticket.startsWith("ctpt_") || ticket.length < 32 || ticket.length > 128 || !/^[A-Za-z0-9_-]+$/.test(ticket)) {
    throw new PairingError(`This pairing link's ticket is invalid. ${RETRY}`);
  }
  return ticket;
}

/** Validates an optional Cloudflare Access Service Token pair (both blank -> null, only one -> error). */
export function validateAccessToken(rawID: string | undefined, rawSecret: string | undefined): AccessServiceToken | null {
  const clientID = (rawID ?? "").trim();
  const clientSecret = (rawSecret ?? "").trim();
  if (!clientID && !clientSecret) return null;
  if (!clientID || !clientSecret) {
    throw new PairingError("Enter both the Access Client ID and Access Client Secret, or leave both blank.");
  }
  if (clientID.length > MAX_ACCESS_FIELD_LENGTH || clientSecret.length > MAX_ACCESS_FIELD_LENGTH) {
    throw new PairingError("Access Service Token values must be 512 characters or fewer.");
  }
  if (!/^[\x21-\x7e]+$/.test(clientID) || !/^[\x21-\x7e]+$/.test(clientSecret)) {
    throw new PairingError("Access Service Token values must contain only visible ASCII characters (no spaces, line breaks, or control characters).");
  }
  return { clientID, clientSecret };
}

/** Returns Cloudflare Access headers ONLY when `requestURL` exactly matches `targetOrigin`'s HTTPS scheme, host, and port. */
export function scopedAccessHeaders(
  targetOrigin: string | undefined,
  requestURL: string,
  token: AccessServiceToken | null | undefined,
): Record<string, string> {
  if (!targetOrigin || !token) return {};
  let target: URL;
  let req: URL;
  try {
    target = new URL(targetOrigin);
    req = new URL(requestURL);
  } catch {
    return {};
  }
  if (target.protocol !== "https:" || req.protocol !== "https:") return {};
  if (!target.hostname || target.hostname.toLowerCase() !== req.hostname.toLowerCase()) return {};
  const targetPort = target.port || "443";
  const reqPort = req.port || "443";
  if (targetPort !== reqPort) return {};
  return {
    "cf-access-client-id": token.clientID,
    "cf-access-client-secret": token.clientSecret,
  };
}

/** "" stays "". Strict HTTPS only for Fallback Remote URLs (never plaintext HTTP). */
export function normalizeFallbackURL(raw: string | undefined): string {
  const trimmed = (raw ?? "").trim();
  if (!trimmed) return "";
  let url: URL;
  try {
    url = new URL(trimmed.includes("://") ? trimmed : `https://${trimmed}`);
  } catch {
    throw new PairingError("The Fallback Remote URL isn't valid. Use an https:// address.");
  }
  if (url.protocol !== "https:") {
    throw new PairingError("The Fallback Remote URL must start with https://.");
  }
  if (url.username || url.password || url.search || url.hash) {
    throw new PairingError("The Fallback Remote URL can't include a user name, query or fragment.");
  }
  if (!url.pathname.endsWith("/")) url.pathname += "/";
  return url.toString();
}

/** "" stays "". HTTPS anywhere; plain HTTP only for this computer (testing). */
export function normalizeURL(raw: string): string {
  const trimmed = raw.trim();
  if (!trimmed) return "";
  let url: URL;
  try {
    url = new URL(trimmed.includes("://") ? trimmed : `https://${trimmed}`);
  } catch {
    throw new PairingError("The URL isn't valid. Use the Mac's https:// address, for example its Tailscale name.");
  }
  const loopback = ["localhost", "127.0.0.1", "[::1]"].includes(url.hostname);
  if (url.protocol !== "https:" && !(url.protocol === "http:" && loopback)) {
    throw new PairingError("The URL must start with https://.");
  }
  if (url.username || url.password || url.search || url.hash) {
    throw new PairingError("The URL can't include a user name, query or fragment.");
  }
  if (!url.pathname.endsWith("/")) url.pathname += "/";
  return url.toString();
}

/** "" stays "". Returns host:port; IPv6 hosts keep their brackets. */
export function normalizeDirectAddress(raw: string | undefined): string {
  const trimmed = (raw ?? "").trim();
  if (!trimmed) return "";
  const match = /^(\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9.-]+):(\d{1,5})$/.exec(trimmed);
  const port = match ? Number(match[2]) : 0;
  if (!match || port < 1 || port > 65535 || match[1].startsWith("-") || match[1].endsWith("-")) {
    throw new PairingError(`The direct address must be host:port, for example ${DIRECT_EXAMPLE}.`);
  }
  return `${match[1].toLowerCase()}:${port}`;
}

export function splitDirectAddress(address: string): { host: string; port: number } {
  const index = address.lastIndexOf(":");
  const host = address.slice(0, index).replace(/^\[(.*)\]$/, "$1");
  return { host, port: Number(address.slice(index + 1)) };
}

/** One line, at most 80 characters, without control or bidi-format characters. */
export function cleanName(raw: string | undefined): string {
  const words = (raw ?? "").replace(/[\u0000-\u001f\u007f-\u009f\u200e\u200f\u202a-\u202e\u2066-\u2069]/g, " ").split(/\s+/).filter(Boolean);
  return words.join(" ").slice(0, 80).trim();
}

export function validateServer(input: ServerConfig): ServerConfig {
  const url = normalizeURL(input.url);
  const directAddress = normalizeDirectAddress(input.directAddress);
  const fallbackURL = normalizeFallbackURL(input.fallbackURL);
  if (input.tailscaleOnly && !url && !fallbackURL) throw new PairingError("Tailscale only needs an https:// URL.");
  if (!url && !directAddress && !fallbackURL) {
    throw new PairingError(`Add the host's direct address (for example ${DIRECT_EXAMPLE}) or an https:// URL.`);
  }
  return {
    name: cleanName(input.name),
    url,
    directAddress,
    tailscaleOnly: Boolean(input.tailscaleOnly),
    ...(fallbackURL ? { fallbackURL } : {}),
  };
}

export function parsePairingLink(raw: string): PairingLink {
  let link: URL;
  try {
    link = new URL(raw.trim());
  } catch {
    throw new PairingError(`This isn't a pairing link. ${RETRY}`);
  }
  if (link.protocol !== "cantripagent:" || link.hostname.toLowerCase() !== "pair") {
    throw new PairingError(`This isn't a Cantrip pairing link. ${RETRY}`);
  }
  if ((link.pathname && link.pathname !== "/") || link.hash) {
    throw new PairingError(`This pairing link is incomplete or damaged. ${RETRY}`);
  }
  const query = new Map<string, string>();
  for (const [key, value] of link.searchParams) {
    if (!LINK_FIELDS.has(key)) continue;
    if (query.has(key)) throw new PairingError(`This pairing link is incomplete or damaged. ${RETRY}`);
    query.set(key, value);
  }
  const version = Number(query.get("v"));
  if (!Number.isInteger(version) || version < 1) throw new PairingError(`This pairing link is incomplete or damaged. ${RETRY}`);
  if (version !== 1) throw new PairingError("Update Cantrip Gateway to pair with this Mac.");
  const tailscale = query.get("tailscaleOnly");
  if (tailscale !== undefined && tailscale !== "0" && tailscale !== "1") {
    throw new PairingError(`This pairing link is incomplete or damaged. ${RETRY}`);
  }
  const rawToken = query.get("token");
  const rawTicket = query.get("ticket");
  if (rawToken !== undefined && rawTicket !== undefined) {
    throw new PairingError(`This pairing link is incomplete or damaged. ${RETRY}`);
  }
  let token = "";
  let ticket: string | undefined;
  if (rawTicket !== undefined) {
    ticket = validatePairingTicket(rawTicket);
  } else {
    try {
      token = validateToken(rawToken ?? "");
    } catch {
      throw new PairingError(`This pairing link's token is invalid. ${RETRY}`);
    }
  }
  const rawPairDirect = query.get("pairDirect");
  const pairDirectAddress = rawPairDirect ? normalizeDirectAddress(rawPairDirect) : undefined;
  const server = validateServer({
    name: query.get("name") ?? "",
    url: query.get("url") ?? "",
    directAddress: query.get("direct") ?? "",
    fallbackURL: query.get("fallback") ?? "",
    tailscaleOnly: tailscale === "1",
  });
  return {
    ...server,
    token,
    ...(ticket ? { ticket } : {}),
    ...(pairDirectAddress ? { pairDirectAddress } : {}),
  };
}

/**
 * Exchanges a single-use pairing ticket (`ctpt_...`) for the host's bearer token via
 * `POST /api/v1/pair/exchange` over HTTPS (`url`) or forward-secret Direct-LAN TLS-PSK
 * (`pairDirectAddress`, `identity = "cantrip-ticket-v1"`, `key = SHA256(ticket)`).
 */
export async function redeemPairingTicket(link: PairingLink): Promise<string> {
  if (!link.ticket) return link.token;
  let lastError: Error | undefined;
  if (link.url) {
    try {
      const endpoint = new URL("api/v1/pair/exchange", link.url).toString();
      const response = await fetch(endpoint, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ ticket: link.ticket }),
      });
      const data = (await response.json().catch(() => ({}))) as { token?: string; error?: string };
      if (response.status === 200 && typeof data.token === "string" && data.token.length >= 32) {
        return data.token;
      }
      lastError = new PairingError(`Pairing ticket exchange failed: ${data.error ?? `HTTP ${response.status}`}`);
    } catch (error) {
      lastError = error instanceof Error ? error : new PairingError(String(error));
    }
  }
  if (!link.tailscaleOnly && link.pairDirectAddress) {
    const parsed = splitDirectAddress(link.pairDirectAddress);
    if (!parsed) throw new PairingError("Invalid direct pairing bootstrap address.");
    const body = Buffer.from(JSON.stringify({ ticket: link.ticket }), "utf8");
    const response = await sendOverPSK(
      parsed,
      link.ticket,
      { method: "POST", path: "/api/v1/pair/exchange", headers: { "content-type": "application/json" }, body },
      { connectTimeoutMs: 5000, idleTimeoutMs: 5000, pskIdentity: TICKET_PSK_IDENTITY },
    );
    const data = JSON.parse(response.body.toString("utf8")) as { token?: string; error?: string };
    if (response.status === 200 && typeof data.token === "string" && data.token.length >= 32) {
      return data.token;
    }
    throw new PairingError(`Pairing ticket exchange failed: ${data.error ?? `HTTP ${response.status}`}`);
  }
  throw lastError ?? new PairingError("This single-use pairing ticket requires an HTTPS URL or local-network bootstrap address.");
}

export function displayName(server: ServerConfig): string {
  if (server.name) return server.name;
  if (server.url) return new URL(server.url).hostname;
  if (server.fallbackURL) return new URL(server.fallbackURL).hostname;
  return server.directAddress || "Cantrip on LAN";
}
