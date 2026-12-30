// `cantrip-member`: the standalone Linux member (design section 5). Bundled into
// one file by scripts/build-member.mjs and shipped as a container image (member/Dockerfile).
//
//   cantrip-member run                 heartbeat + health; joins first if CANTRIP_JOIN_ADDRESS is set
//   cantrip-member join <address>      send a join request and wait for the owner's tap
//   cantrip-member probe               print the probe (OS, arch, cores, memory, disk, Docker)
//   cantrip-member status              print this member's health
//   cantrip-member verify-secret <n>   open a secret scoped to this member; prints only its length and hash
//
// Environment: CANTRIP_MEMBER_DIR (state, default /data), CANTRIP_MEMBER_PORT (health,
// default 7787), CANTRIP_JOIN_ADDRESS, CANTRIP_MEMBER_ID, CANTRIP_MEMBER_NAME,
// CANTRIP_MEMBER_STORAGE=1 to ask for the storage role.
import { existsSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { cryptoReady, hashHex } from "./crypto";
import { HomeCopyKeeper } from "./homeCopy";
import { MemberAgent } from "./member";
import { probeLocal } from "./probe";
import { JOIN_REQUEST_TTL_MS, type Role } from "./protocol";

const HEARTBEAT_MS = 2000;
const PROBE_EVERY = 30; // heartbeats

function log(line: string): void {
  process.stdout.write(`${new Date().toISOString()} ${line}\n`);
}

function sleep(ms: number): Promise<void> {
  return new Promise((r) => setTimeout(r, ms));
}

async function joinAndWait(agent: MemberAgent, address: string): Promise<string> {
  const roles: Role[] = process.env.CANTRIP_MEMBER_STORAGE === "1" ? ["executor", "storage"] : ["executor"];
  const { requestId, code } = await agent.requestJoin(address, { deviceId: process.env.CANTRIP_MEMBER_ID, name: process.env.CANTRIP_MEMBER_NAME, roles });
  log(`join requested (${requestId.slice(0, 8)}) for ${roles.join(" ")}. Approve it with \`cantrip cluster approve ${requestId.slice(0, 8)}\` on the coordinator.${code ? ` Confirmation code: ${code}` : ""}`);
  const state = await waitForAnswer(() => agent.pollJoin());
  log(state === "admitted" ? state : `join ${state}`);
  return state;
}

/**
 * Waits for the owner's answer. A coordinator can keep saying "pending" after the request's lifetime, when
 * nobody can see or approve it any more, so that answer counts as expired once the lifetime has passed.
 * No answer at all proves nothing: the owner may have approved while the coordinator was out of reach.
 */
export async function waitForAnswer(poll: () => Promise<string>, wait: (ms: number) => Promise<void> = sleep, clock: () => number = () => performance.now()): Promise<string> {
  const asked = clock();
  for (;;) {
    try {
      const state = await poll();
      if (state !== "pending") return state;
      if (clock() - asked > JOIN_REQUEST_TTL_MS) return "expired";
    } catch {
      // Out of reach: ask again.
    }
    await wait(3000);
  }
}

/** Keeps asking while requests expire unanswered or the coordinator is out of reach; a refusal ends it. */
export async function joinUntilAnswered(ask: () => Promise<string>, wait: (ms: number) => Promise<void> = sleep, say: (line: string) => void = log): Promise<boolean> {
  for (let failures = 0; ; ) {
    let state: string;
    try {
      state = await ask();
      failures = 0;
    } catch (e) {
      say(`couldn't ask to join: ${e instanceof Error ? e.message : String(e)}`);
      state = "unreachable";
      failures++;
    }
    if (state === "admitted") return true;
    if (state === "refused") return false;
    await wait(Math.min(300_000, 15_000 * 2 ** Math.max(0, failures - 1)));
  }
}

async function run(agent: MemberAgent): Promise<void> {
  const port = Number(process.env.CANTRIP_MEMBER_PORT ?? 7787);
  await agent.listen(port);
  log(`health on :${port}`);
  const removedMarker = join(agent.stateDir, "removed");
  if (!agent.membership()) {
    const address = process.env.CANTRIP_JOIN_ADDRESS;
    if (!address || existsSync(removedMarker)) {
      log(existsSync(removedMarker) ? "removed from the cluster; not rejoining until the volume is cleared" : "not a member; set CANTRIP_JOIN_ADDRESS or run `cantrip-member join <address>`");
    } else if (!(await joinUntilAnswered(() => joinAndWait(agent, address)))) {
      log("not joined: the owner refused this device. Restart the container to ask again");
    }
  }
  const home = new HomeCopyKeeper(agent, log);
  let beat = 0;
  let lastState = "";
  for (;;) {
    if (agent.membership()) {
      const result = await agent.heartbeat(beat % PROBE_EVERY === 0);
      const state = result === "ok" ? agent.membership()!.state : result;
      if (state !== lastState) log(`state ${state}`);
      lastState = state;
      if (result === "removed") {
        writeFileSync(removedMarker, `${Date.now()}\n`);
        agent.homeCopy = false;
        home.drop();
      } else if (result === "ok") home.follow(agent.homeCopy);
      beat++;
    }
    await sleep(HEARTBEAT_MS);
  }
}

export async function memberMain(argv: string[]): Promise<number> {
  await cryptoReady();
  const dir = process.env.CANTRIP_MEMBER_DIR ?? "/data";
  const agent = new MemberAgent(dir, "linux-member");
  agent.log = log;
  const cmd = argv[0] ?? "run";
  if (cmd === "probe") {
    process.stdout.write(`${JSON.stringify(await probeLocal({ tier: "linux-member", diskPath: dir }), null, 2)}\n`);
    return 0;
  }
  if (cmd === "status") {
    process.stdout.write(`${JSON.stringify(agent.healthBody(), null, 2)}\n`);
    return 0;
  }
  if (cmd === "verify-secret") {
    try {
      const value = await agent.openSecret(argv[1] ?? "");
      process.stdout.write(`${JSON.stringify({ name: argv[1], opened: true, bytes: value.length, blake2b: hashHex(Buffer.from(value).toString("base64")) })}\n`);
      value.fill(0);
      return 0;
    } catch (e) {
      process.stdout.write(`${JSON.stringify({ name: argv[1], opened: false, error: e instanceof Error ? e.message : String(e) })}\n`);
      return 3;
    }
  }
  if (cmd === "join") {
    const address = argv[1] ?? process.env.CANTRIP_JOIN_ADDRESS;
    if (!address) {
      process.stderr.write("usage: cantrip-member join <coordinator address>\n");
      return 1;
    }
    return (await joinAndWait(agent, address)) === "admitted" ? 0 : 1;
  }
  if (cmd === "run") {
    await run(agent);
    return 0;
  }
  process.stderr.write(`unknown command ${cmd}\n`);
  return 1;
}

if (require.main === module) {
  process.on("SIGTERM", () => process.exit(0));
  process.on("SIGINT", () => process.exit(0));
  void memberMain(process.argv.slice(2)).then((code) => {
    if (code !== 0) process.exit(code);
  });
}
