import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import {
  normalizeFallbackURL,
  PairingError,
  parsePairingLink,
  scopedAccessHeaders,
  validateAccessToken,
  validateServer,
} from "../src/main/pairing";
import { describeRoute, HostRouter, routesFor, type Route } from "../src/main/router";
import { downloadOverHTTPS } from "../src/main/download";
import { SettingsStore, type SecretBox } from "../src/main/store";
import { detectCloudflareAccessError, sendOverHTTPS, TransportError } from "../src/main/transport";

const TOKEN = "t".repeat(40);
const tempDirs: string[] = [];

function makeTempDir(prefix: string): string {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  tempDirs.push(dir);
  return dir;
}

function fakeBox(): SecretBox {
  return {
    isEncryptionAvailable: () => true,
    encryptString: (text) => Buffer.from(`enc:${text}`, "utf8"),
    decryptString: (data) => {
      const s = data.toString("utf8");
      if (!s.startsWith("enc:")) throw new Error("bad cipher");
      return s.slice(4);
    },
  };
}

afterEach(() => {
  while (tempDirs.length) rmSync(tempDirs.pop()!, { recursive: true, force: true });
});

describe("Fallback Remote URL & Access Service Token", () => {
  it("enforces strict HTTPS-only fallback URLs and validates Access token pairs", () => {
    expect(normalizeFallbackURL("")).toBe("");
    expect(normalizeFallbackURL("fallback.example.com")).toBe("https://fallback.example.com/");
    expect(() => normalizeFallbackURL("http://fallback.example.com")).toThrow(PairingError);
    expect(() => normalizeFallbackURL("http://127.0.0.1:8765")).toThrow(PairingError);
    expect(() => normalizeFallbackURL("https://acct:pw@203.0.113.10")).toThrow(PairingError);
    expect(() => normalizeFallbackURL("https://fallback.example.com/?q=1")).toThrow(PairingError);

    expect(validateAccessToken("", "")).toBeNull();
    expect(() => validateAccessToken("id-only", "")).toThrow(PairingError);
    expect(() => validateAccessToken("", "secret-only")).toThrow(PairingError);
    expect(() => validateAccessToken("bad id with space", "secret")).toThrow(PairingError);
    expect(() => validateAccessToken("id\r\nX-Injected: 1", "secret")).toThrow(PairingError);
    expect(validateAccessToken("cf-client-id.access", "cf-secret-xyz")).toEqual({
      clientID: "cf-client-id.access",
      clientSecret: "cf-secret-xyz",
    });

    const parsed = parsePairingLink(
      `cantripagent://pair?v=1&name=Mac&token=${TOKEN}&url=https://mac.tailnet.ts.net&fallback=https://cf.example.com`,
    );
    expect(parsed.fallbackURL).toBe("https://cf.example.com/");
  });

  it("strictly scopes CF-Access-Client-* headers to the exact fallback HTTPS origin and port", () => {
    const access = { clientID: "id-123.access", clientSecret: "sec-456" };
    expect(scopedAccessHeaders("https://cf.example.com/", "https://cf.example.com/api/v1/sessions", access)).toEqual({
      "cf-access-client-id": "id-123.access",
      "cf-access-client-secret": "sec-456",
    });
    expect(scopedAccessHeaders("https://cf.example.com:443/", "https://CF.EXAMPLE.COM/api/v1/ready", access)).toEqual({
      "cf-access-client-id": "id-123.access",
      "cf-access-client-secret": "sec-456",
    });
    // Never send to different host, different port, or plaintext HTTP.
    expect(scopedAccessHeaders("https://cf.example.com/", "https://other.example.com/api/v1/sessions", access)).toEqual({});
    expect(scopedAccessHeaders("https://cf.example.com/", "https://cf.example.com:8443/api/v1/sessions", access)).toEqual({});
    expect(scopedAccessHeaders("https://cf.example.com/", "http://cf.example.com/api/v1/sessions", access)).toEqual({});
    expect(scopedAccessHeaders("http://cf.example.com/", "https://cf.example.com/api/v1/sessions", access)).toEqual({});
  });

  it("encrypts Access tokens at rest and auto-clears them when fallbackURL changes or clears", () => {
    const file = join(makeTempDir("cantrip-fallback-store-"), "settings.json");
    const store = new SettingsStore(file, fakeBox());
    const added = store.add(
      validateServer({
        name: "PrimaryHost",
        url: "https://host-a.tailnet.ts.net/",
        directAddress: "203.0.113.10:8766",
        fallbackURL: "https://host-a-fb.example.com/",
        tailscaleOnly: false,
      }),
      TOKEN,
      { accessToken: { clientID: "cid.access", clientSecret: "super-secret-value" } },
    );

    const disk = readFileSync(file, "utf8");
    expect(disk).not.toContain("super-secret-value");
    expect(disk).not.toContain("cid.access");
    expect(store.load()?.accessToken).toEqual({ clientID: "cid.access", clientSecret: "super-secret-value" });

    // Changing fallbackURL without supplying a new token MUST clear the prior token so it never re-binds.
    const moved = store.updateFallback(added.id, "https://other-fb.example.com/");
    expect(moved.server.fallbackURL).toBe("https://other-fb.example.com/");
    expect(moved.accessToken).toBeUndefined();

    // Setting a new token for the new fallback URL works, and clearing fallbackURL wipes it again.
    const setNew = store.updateFallback(added.id, "https://other-fb.example.com/", {
      accessToken: { clientID: "new-id.access", clientSecret: "new-secret" },
    });
    expect(setNew.accessToken).toEqual({ clientID: "new-id.access", clientSecret: "new-secret" });

    const cleared = store.updateFallback(added.id, "");
    expect(cleared.server.fallbackURL).toBeUndefined();
    expect(cleared.accessToken).toBeUndefined();
  });

  it("ranks Direct -> Primary HTTPS -> Fallback HTTPS and promotes back when higher routes recover", async () => {
    const server = validateServer({
      name: "Workstation",
      url: "https://host-b.tailnet.ts.net/",
      directAddress: "203.0.113.20:8766",
      fallbackURL: "https://host-b-fb.example.com/",
      tailscaleOnly: false,
    });
    const routes = routesFor(server);
    expect(routes.map((r) => r.kind)).toEqual(["direct", "https", "fallback"]);
    expect(describeRoute(routes[2])).toBe("Fallback HTTPS (host-b-fb.example.com)");

    let clock = 1000;
    let directUp = false;
    let primaryUp = false;
    const changed: Route["kind"][] = [];
    const router = new HostRouter(
      routes,
      async (route) => {
        if (route.kind === "direct" && !directUp) throw new TransportError("refused", false, "connect");
        if (route.kind === "https" && !primaryUp) throw new TransportError("offline", false, "connect");
        return { status: 200, headers: {}, body: Buffer.from(`via:${route.kind}`) };
      },
      (route) => changed.push(route.kind),
      () => clock,
      60_000,
    );

    // Fails over all the way to Fallback HTTPS.
    const r1 = await router.request({ method: "GET", path: "/api/v1/ready", headers: {} });
    expect(r1.body.toString()).toBe("via:fallback");
    expect(router.current.kind).toBe("fallback");

    // Primary comes back; after promoteAfterMs, a read promotes back cleanly.
    primaryUp = true;
    clock += 61_000;
    const r2 = await router.request({ method: "GET", path: "/api/v1/ready", headers: {} });
    expect(r2.body.toString()).toBe("via:https");
    expect(changed).toEqual(["fallback", "https"]);
  });

  it("detects Access 302/403/HTML login pages while preserving Cantrip JSON 403 and HTML attachment downloads", async () => {
    expect(
      detectCloudflareAccessError(
        302,
        { location: "https://demo.cloudflareaccess.com/cdn-cgi/access/login/cantrip" },
        Buffer.alloc(0),
        true,
      ),
    ).toContain("redirected");

    // Genuine Cantrip JSON 403 must NOT be misclassified as an Access gate.
    expect(
      detectCloudflareAccessError(
        403,
        { "content-type": "application/json", "cf-ray": "abc123" },
        Buffer.from(JSON.stringify({ error: "Only available on the local host." })),
        true,
      ),
    ).toBeNull();

    // Access HTML 403 IS detected.
    expect(
      detectCloudflareAccessError(
        403,
        { "content-type": "text/html", "cf-ray": "abc123" },
        Buffer.from("<html><body>Access Denied</body></html>"),
        true,
      ),
    ).toContain("HTTP 403");

    // Genuine HTML artifact download with Content-Disposition: attachment is preserved.
    expect(
      detectCloudflareAccessError(
        200,
        { "content-type": "text/html; charset=utf-8", "content-disposition": 'attachment; filename="report.html"' },
        Buffer.from("<html><body>Report</body></html>"),
        true,
        true,
      ),
    ).toBeNull();

    // sendOverHTTPS throws TransportError(kind: "access") on Access redirect without following it,
    // and passes credentials:"omit" so Electron cookies never leak across profiles.
    let seenRedirect: RequestRedirect | undefined;
    let seenCredentials: RequestCredentials | undefined;
    await expect(
      sendOverHTTPS(
        "https://cf.example.com/",
        { method: "GET", path: "/api/v1/sessions", headers: {} },
        async (_url, init) => {
          seenRedirect = init.redirect;
          seenCredentials = init.credentials;
          return new Response("", {
            status: 302,
            headers: { location: "https://demo.cloudflareaccess.com/cdn-cgi/access/login/app" },
          });
        },
        { isFallbackOrAccessScoped: true },
      ),
    ).rejects.toMatchObject({ kind: "access", requestSent: false });
    expect(seenRedirect).toBe("manual");
    expect(seenCredentials).toBe("omit");

    // Electron 41 net.fetch rejects redirect:"manual" with Error("Redirect was cancelled") -> still maps to kind:"access", requestSent:false.
    await expect(
      sendOverHTTPS(
        "https://cf.example.com/",
        { method: "POST", path: "/api/v1/sessions/1/messages", headers: {} },
        async () => { throw new Error("Redirect was cancelled"); },
        { isFallbackOrAccessScoped: true },
      ),
    ).rejects.toMatchObject({ kind: "access", requestSent: false });

    // /mcp-app/* HTML views (allowHTML: true) succeed on Fallback HTTPS, while Access login HTML still fails.
    const mcpReply = await sendOverHTTPS(
      "https://cf.example.com/",
      { method: "GET", path: "/mcp-app/token-123", headers: {} },
      async () => new Response("<html><body><div>MCP App Widget</div></body></html>", {
        status: 200,
        headers: { "content-type": "text/html; charset=utf-8" },
      }),
      { isFallbackOrAccessScoped: true, allowHTML: true },
    );
    expect(mcpReply.status).toBe(200);
    expect(mcpReply.body.toString("utf8")).toContain("MCP App Widget");

    await expect(
      sendOverHTTPS(
        "https://cf.example.com/",
        { method: "GET", path: "/mcp-app/token-123", headers: {} },
        async () => new Response("<html><form action=\"/cdn-cgi/access/login\"></form></html>", {
          status: 200,
          headers: { "content-type": "text/html; charset=utf-8" },
        }),
        { isFallbackOrAccessScoped: true, allowHTML: true },
      ),
    ).rejects.toMatchObject({ kind: "access", requestSent: false });

    // downloadOverHTTPS non-destructively peeks 2xx HTML without Content-Disposition: attachment and writes full bytes.
    const outFile = join(makeTempDir("cantrip-dl-html-"), "page.html");
    const htmlPayload = `<html><body>${"data-".repeat(1200)}</body></html>`;
    const dl = await downloadOverHTTPS(
      "https://cf.example.com/",
      { method: "GET", path: "/api/v1/home/artifacts/1/file", headers: {} },
      async () => new Response(htmlPayload, {
        status: 200,
        headers: { "content-type": "text/html; charset=utf-8", "content-length": String(Buffer.byteLength(htmlPayload)) },
      }),
      outFile,
      { isFallbackOrAccessScoped: true },
    );
    expect(dl.bytes).toBe(Buffer.byteLength(htmlPayload));
    expect(readFileSync(outFile, "utf8")).toBe(htmlPayload);
  });
});
