import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { parsePairingLink } from "../src/main/pairing";
import { LOCAL_HOST_ID, SettingsStore, type SecretBox } from "../src/main/store";
import { HostConfigStore, buildPairingLink } from "../src/main/host/hostConfig";
import { HostRunJournal, redactSecrets } from "../src/main/host/runJournal";

const tempDirs: string[] = [];
function makeTempDir(prefix: string): string {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  tempDirs.push(dir);
  return dir;
}

function fakeSecretBox(): SecretBox {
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

describe("HostConfigStore & pairing links", () => {
  it("encrypts pairing token and local API key via SecretBox and persists across reload", () => {
    const dir = makeTempDir("cantrip-host-cfg-");
    const file = join(dir, "host-config.json");
    const store1 = new HostConfigStore(file, fakeSecretBox());
    const token = store1.token;
    expect(token.length).toBeGreaterThanOrEqual(32);

    store1.update({ remoteAccessEnabled: true, hostName: "Workstation", lanPort: 8766 }, { localAPIKey: "sk-local-demo-1234567890" });
    const rawOnDisk = readFileSync(file, "utf8");
    expect(rawOnDisk).not.toContain(token);
    expect(rawOnDisk).not.toContain("sk-local-demo-1234567890");

    const store2 = new HostConfigStore(file, fakeSecretBox());
    expect(store2.token).toBe(token);
    expect(store2.apiKey).toBe("sk-local-demo-1234567890");
    expect(store2.current.remoteAccessEnabled).toBe(true);
    expect(store2.current.lanPort).toBe(8766);
  });

  it("never writes plaintext tokens or API keys when DPAPI encryption is unavailable", () => {
    const dir = makeTempDir("cantrip-host-nodpapi-");
    const file = join(dir, "host-config.json");
    const noBox: SecretBox = {
      isEncryptionAvailable: () => false,
      encryptString: () => { throw new Error("unavailable"); },
      decryptString: () => { throw new Error("unavailable"); },
    };
    const store = new HostConfigStore(file, noBox);
    const raw = readFileSync(file, "utf8");
    expect(raw).not.toContain(store.token);
    expect(raw).not.toContain("pairingTokenPlain");
    const check = store.validateChanges({ localAPIKey: "sk-test-secret-1234" }, true);
    expect(check.errors.localAPIKey).toBeTruthy();
  });

  it("builds a cantripagent://pair link that round-trips through parsePairingLink", () => {
    const token = "A".repeat(40);
    const link = buildPairingLink({
      token,
      name: "Gaming PC",
      tailscaleURL: "https://my-pc.tailnet.ts.net",
      directAddress: "203.0.113.50:8766",
    });
    const parsed = parsePairingLink(link);
    expect(parsed.token).toBe(token);
    expect(parsed.name).toBe("Gaming PC");
    expect(parsed.url).toBe("https://my-pc.tailnet.ts.net/");
    expect(parsed.directAddress).toBe("203.0.113.50:8766");
    expect(parsed.tailscaleOnly).toBe(false);
  });

  it("enforces local-only restrictions and guarded changes in SettingsManifest", () => {
    const dir = makeTempDir("cantrip-host-manifest-");
    const store = new HostConfigStore(join(dir, "host-config.json"), fakeSecretBox());

    const remoteCheck = store.validateChanges({ launchAtLogin: true, lanPort: 9999 }, false);
    expect(remoteCheck.errors.launchAtLogin).toBeTruthy();
    expect(remoteCheck.guardedKeys).toEqual(["lanPort"]);

    const localCheck = store.validateChanges({ launchAtLogin: true, lanPort: 9999 }, true);
    expect(Object.keys(localCheck.errors)).toHaveLength(0);
    expect(localCheck.guardedKeys).toEqual([]);

    const prevPort = store.current.lanPort;
    const pending = store.beginGuardedChange(["lanPort"], "LAN port 9999", { lanPort: prevPort }, () => {
      store.update({ lanPort: 9999 });
    }, () => {}, 60_000);
    expect(store.current.lanPort).toBe(9999);
    expect(store.revertPending(pending.id)).toBe(true);
    expect(store.current.lanPort).toBe(prevPort);
  });

  it("allows SettingsStore to persist selection of LOCAL_HOST_ID without losing remote servers", () => {
    const dir = makeTempDir("cantrip-store-local-");
    const store = new SettingsStore(join(dir, "settings.json"), fakeSecretBox());
    const added = store.add(
      { name: "Office Mac", url: "https://mac.tailnet.ts.net/", directAddress: "", tailscaleOnly: true },
      "B".repeat(40),
      { select: true },
    );
    expect(store.list().selectedID).toBe(added.id);
    store.select(LOCAL_HOST_ID);
    expect(store.list().selectedID).toBe(LOCAL_HOST_ID);
    expect(store.load()).toBeNull();
    expect(store.list().servers).toHaveLength(1);
  });
});

describe("HostRunJournal", () => {
  it("redacts secrets, truncates crashed partial tail lines, and replays backend_switched", () => {
    const dir = makeTempDir("cantrip-host-journal-");
    const journal = new HostRunJournal("TAB-1", dir);
    const runID = "RUN-1";
    journal.append({ runID, kind: "turn_started", prompt: "Use Bearer supersecrettoken12345 and sk-abcdefghijklmnop", backend: "Antigravity" }, true);
    journal.append({ runID, kind: "message_started", messageID: "MSG-1", role: "assistant", text: "" });
    journal.append({ runID, kind: "output", messageID: "MSG-1", text: "partial reply" });
    journal.append({ runID, kind: "interruption", reason: "usage limit" }, true);
    journal.append({ runID, kind: "backend_switched", backend: "Copilot" }, true);
    // Simulate a crashed half-written JSON line at EOF.
    const raw = readFileSync(journal.filePath, "utf8");
    expect(raw).not.toContain("supersecrettoken12345");
    expect(raw).not.toContain("sk-abcdefghijklmnop");
    expect(redactSecrets("password=mysecretvalue123")).toContain("[REDACTED]");
    writeFileSync(journal.filePath, `${raw}{"kind":"output","truncated`, "utf8");

    const reopened = new HostRunJournal("TAB-1", dir);
    const state = reopened.recoveryState();
    expect(state?.activeRun?.id).toBe(runID);
    expect(state?.activeRun?.backend).toBe("Copilot");
    expect(state?.activeRun?.stoppedOnFailure).toBe(true);
    expect(state?.activeRun?.messages[0]?.text).toBe("partial reply");
  });

  it("replays queue_reordered and keeps graceful restart interruptions resumable", () => {
    const dir = makeTempDir("cantrip-host-journal-reorder-");
    const journal = new HostRunJournal("TAB-2", dir);
    const runID = "RUN-2";
    journal.append({ runID, kind: "turn_started", prompt: "Active work", backend: "Copilot" }, true);
    journal.append({ runID, kind: "queue_added", queueItem: { id: "Q1", text: "first" } }, true);
    journal.append({ runID, kind: "queue_added", queueItem: { id: "Q2", text: "second" } }, true);
    journal.append({ runID, kind: "queue_added", queueItem: { id: "Q3", text: "third" } }, true);
    journal.append({ runID, kind: "queue_reordered", queueOrder: ["Q3", "Q1", "Q2"] }, true);
    journal.append({
      runID,
      kind: "interruption",
      reason: "Cantrip restarted gracefully before the run reached a terminal state.",
    }, true);

    const state = new HostRunJournal("TAB-2", dir).recoveryState();
    expect(state?.queued.map((q) => q.id)).toEqual(["Q3", "Q1", "Q2"]);
    expect(state?.activeRun?.id).toBe(runID);
    expect(state?.activeRun?.stoppedOnFailure).toBe(false);
  });
});
