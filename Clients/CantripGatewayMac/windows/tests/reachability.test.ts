import { describe, expect, it } from "vitest";
import { isHealthyHealthReply, probeAllServers, probeServerRoutes } from "../src/main/reachability";
import type { Route } from "../src/main/router";
import type { HostRequest, HostResponse } from "../src/main/transport";

const okReply = (): HostResponse => ({
  status: 200,
  headers: { "content-type": "application/json" },
  body: Buffer.from(JSON.stringify({ status: "ok" })),
});

describe("server reachability", () => {
  it("recognizes only HTTP 200 {'status':'ok'} as healthy", () => {
    expect(isHealthyHealthReply(okReply())).toBe(true);
    expect(isHealthyHealthReply({ status: 502, body: Buffer.from(JSON.stringify({ status: "ok" })) })).toBe(false);
    expect(isHealthyHealthReply({ status: 200, body: Buffer.from("<html>oops</html>") })).toBe(false);
    expect(isHealthyHealthReply({ status: 200, body: Buffer.from(JSON.stringify({ status: "degraded" })) })).toBe(false);
  });

  it("races configured routes and resolves online as soon as any route succeeds", async () => {
    const routes: Route[] = [
      { kind: "direct", address: "203.0.113.10:8766", host: "203.0.113.10", port: 8766 },
      { kind: "https", origin: "https://mbp.tailnet.ts.net" },
    ];
    let seenPath = "";
    const result = await probeServerRoutes(routes, "tok-mbp", async (route, request: HostRequest) => {
      seenPath = request.path;
      if (route.kind === "https") {
        await new Promise((resolve) => setTimeout(resolve, 250));
        throw new Error("unreachable");
      }
      return okReply();
    });
    expect(seenPath).toBe("/health");
    expect(result.online).toBe(true);
    expect(result.route).toContain("203.0.113.10:8766");
  });

  it("reports offline when every route fails", async () => {
    const routes: Route[] = [{ kind: "https", origin: "https://offline.tailnet.ts.net" }];
    const result = await probeServerRoutes(routes, "tok-off", async () => {
      throw new Error("ECONNREFUSED");
    });
    expect(result).toEqual({ online: false });
  });

  it("probes multiple saved Macs in parallel and streams incremental updates", async () => {
    const updates: Array<[string, boolean]> = [];
    const results = await probeAllServers(
      [
        { id: "mbp", token: "tok-1", routes: [{ kind: "direct", address: "203.0.113.10:8766", host: "203.0.113.10", port: 8766 }] },
        { id: "offline", token: "tok-2", routes: [{ kind: "https", origin: "https://offline.tailnet.ts.net" }] },
        { id: "studio", token: "tok-3", routes: [{ kind: "https", origin: "https://studio.tailnet.ts.net" }] },
      ],
      async (route) => {
        if (route.kind === "https" && route.origin.includes("offline")) {
          return { status: 502, headers: {}, body: Buffer.from("bad gateway") };
        }
        return okReply();
      },
      (id, result) => { updates.push([id, result.online]); },
    );
    expect(results.mbp.online).toBe(true);
    expect(results.studio.online).toBe(true);
    expect(results.offline.online).toBe(false);
    expect(updates).toHaveLength(3);
  });
});
