import { Route, describeRoute } from "./router";
import type { HostRequest, HostResponse } from "./transport";

export interface ServerReachability {
  online: boolean;
  route?: string;
}

/** True when a Cantrip host answered `GET /health` with HTTP 200 and `{"status":"ok"}`. */
export function isHealthyHealthReply(response: Pick<HostResponse, "status" | "body">): boolean {
  if (response.status !== 200) return false;
  try {
    const parsed = JSON.parse(response.body.toString("utf8")) as { status?: unknown };
    return parsed?.status === "ok";
  } catch {
    return false;
  }
}

/**
 * Races all configured routes for one saved Mac on `GET /health` and resolves `{ online: true, route }`
 * as soon as the first healthy route responds without waiting for offline routes to time out.
 */
export async function probeServerRoutes(
  routes: Route[],
  token: string,
  send: (route: Route, request: HostRequest) => Promise<HostResponse>,
): Promise<ServerReachability> {
  if (!routes.length) return { online: false };
  const request: HostRequest = {
    method: "GET",
    path: "/health",
    headers: { authorization: `Bearer ${token}`, accept: "application/json" },
  };
  return new Promise<ServerReachability>((resolve) => {
    let remaining = routes.length;
    let settled = false;
    for (const route of routes) {
      void send(route, request)
        .then((response) => {
          if (settled) return;
          if (isHealthyHealthReply(response)) {
            settled = true;
            resolve({ online: true, route: describeRoute(route) });
            return;
          }
          remaining -= 1;
          if (remaining === 0) {
            settled = true;
            resolve({ online: false });
          }
        })
        .catch(() => {
          if (settled) return;
          remaining -= 1;
          if (remaining === 0) {
            settled = true;
            resolve({ online: false });
          }
        });
    }
  });
}

export interface ProbeTarget {
  id: string;
  routes: Route[];
  token: string;
}

/** Probes every target server in parallel and reports each server as soon as its probe settles. */
export async function probeAllServers(
  targets: ProbeTarget[],
  send: (route: Route, request: HostRequest, token: string, targetID: string) => Promise<HostResponse>,
  onResult?: (id: string, result: ServerReachability) => void,
): Promise<Record<string, ServerReachability>> {
  const results: Record<string, ServerReachability> = {};
  await Promise.all(targets.map(async (target) => {
    const result = await probeServerRoutes(
      target.routes,
      target.token,
      (route, request) => send(route, request, target.token, target.id),
    );
    results[target.id] = result;
    onResult?.(target.id, result);
  }));
  return results;
}
