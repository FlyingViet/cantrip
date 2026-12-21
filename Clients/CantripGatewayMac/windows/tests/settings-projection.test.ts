import { describe, expect, it } from "vitest";
import type { SettingsManifest } from "../src/gateway/api/types";
import { settingsValues } from "../src/gateway/ui/settings/macSettingsLogic";
import {
  filterSettingsDestinations, LAST_PAGE_LEGACY_KEY, LAST_PAGE_V2_KEY, migrateSettingsDestination, partitionWindowsBackends,
  projectSettingsManifest, restoreSettingsDestination, saveSettingsDestination, searchSettings,
  SETTINGS_DESTINATIONS,
} from "../src/gateway/ui/settings/settingsProjection";
import { symbolIcon } from "../src/gateway/ui/icons";

function makeMemoryStorage(): { getItem(k: string): string | null; setItem(k: string, v: string): void; data: Record<string, string> } {
  const data: Record<string, string> = {};
  return { data, getItem: (k) => (k in data ? data[k] : null), setItem: (k, v) => { data[k] = v; } };
}

const fullManifest: SettingsManifest = {
  version: 1,
  revision: "rev-w1",
  mac: "Studio Mac",
  local: true,
  pages: [
    {
      id: "macs", title: "Macs", sections: [
        {
          id: "remote", title: "Remote control", fields: [
            { key: "remoteControlEnabled", type: "toggle", label: "Remote control", value: false },
            { key: "remoteControlPort", type: "port", label: "HTTP port", value: 8765, visibleWhen: { key: "remoteControlEnabled", values: [true] } },
            { key: "remoteLANPort", type: "port", label: "Direct port", value: 0, visibleWhen: { key: "remoteControlEnabled", values: [true] } },
            { key: "remoteLANStatus", type: "info", label: "Local network", value: "Listening on 8766" },
            { key: "revokePairingTickets", type: "action", label: "Revoke Pending Pairing Codes" },
            { key: "rotatePairingToken", type: "action", label: "Replace Pairing Token" },
          ],
        },
        { id: "pairing", title: "Pair a device", fields: [{ key: "showPairingCode", type: "action", label: "Show Pairing Code" }] },
        { id: "watch", title: "Apple Watch", fields: [{ key: "watchInternetRouteEnabled", type: "toggle", label: "Watch route", value: false }] },
      ],
    },
    {
      id: "models", title: "Models", sections: [
        {
          id: "defaults", title: "New tabs", fields: [
            { key: "backend", type: "choice", label: "Backend", value: "Copilot" },
            { key: "allowActions", type: "toggle", label: "Act on my behalf", value: false },
          ],
        },
        { id: "claude", title: "Claude Code", link: true, fields: [{ key: "claudeModel", type: "choice", label: "Model", value: "" }] },
        { id: "acp", title: "ACP Agents", link: true, fields: [{ key: "acpDefaultProfileID", type: "choice", label: "Default ACP agent", value: "" }] },
        { id: "duplexVoice", title: "Full-Duplex Voice brain", fields: [{ key: "duplexVoiceEnabled", type: "toggle", label: "Full-Duplex Voice", value: false }] },
      ],
    },
    {
      id: "tools", title: "Tools & sign-ins", sections: [
        { id: "endpoint", title: "OpenAI API", fields: [{ key: "openAIEndpointEnabled", type: "toggle", label: "OpenAI API", value: false }] },
        { id: "cli", title: "Command-line tools", link: true, fields: [{ key: "claudePath", type: "path", label: "claude", value: "/tmp/secret-path" }] },
        { id: "skills", title: "Skills", fields: [{ key: "skillsAutoLink", type: "toggle", label: "Link skills", value: true }] },
        { id: "codeMode", title: "Code mode", fields: [{ key: "codeModeEnabled", type: "toggle", label: "Code mode", value: false }] },
        { id: "muse", title: "Muse", fields: [{ key: "museEnabled", type: "toggle", label: "Muse", value: false }] },
      ],
    },
    {
      id: "home", title: "Home & tabs", sections: [
        { id: "home", title: "Cantrip Home", fields: [{ key: "cantripHomeEnabled", type: "toggle", label: "Cantrip Home", value: true }] },
        { id: "childTabs", title: "Child tabs", fields: [{ key: "childTabsAutoFork", type: "toggle", label: "Auto-fork", value: true }] },
        { id: "tabs", title: "Tabs", fields: [{ key: "claudeWorkdir", type: "path", label: "Default folder", value: "/tmp/private-ws" }] },
        { id: "builds", title: "Builds", fields: [{ key: "buildQueueEnabled", type: "toggle", label: "Build queue", value: false }] },
      ],
    },
    {
      id: "memory", title: "Memory", sections: [
        { id: "memory", title: "Memory", fields: [{ key: "memoryEnabled", type: "toggle", label: "Memory vault", value: false }] },
        { id: "context", title: "Context", fields: [{ key: "fileRAGEnabled", type: "toggle", label: "Document RAG", value: false }, { key: "shareCalendar", type: "toggle", label: "Calendar context", value: false }] },
      ],
    },
    { id: "location", title: "Location", sections: [{ id: "mac", title: "This Mac", fields: [{ key: "shareLocation", type: "toggle", label: "Share Mac location", value: false }] }] },
    { id: "appearance", title: "Appearance", sections: [{ id: "panel", title: "Cantrip on this Mac", fields: [{ key: "interfaceMode", type: "choice", label: "Interface", value: "window" }] }] },
    {
      id: "about", title: "About & Updates", sections: [
        { id: "startup", title: "Startup", fields: [{ key: "launchAtLogin", type: "toggle", label: "Launch at login", value: true }] },
        { id: "cli", title: "Command-line tool", fields: [{ key: "installCommandLineTool", type: "action", label: "Install CLI" }] },
        { id: "access", title: "View Mac", fields: [{ key: "remoteDesktopEnabled", type: "toggle", label: "View Mac", value: false }] },
        { id: "storage", title: "Storage upkeep", fields: [{ key: "storageUpkeepEnabled", type: "toggle", label: "Storage upkeep", value: true }] },
        { id: "simulators", title: "Simulator pool", link: true, fields: [{ key: "simulatorPoolPhone", type: "text", label: "iPhone model", value: "iPhone 17 Pro" }] },
      ],
    },
    { id: "futurePage", title: "Future", sections: [{ id: "beta", title: "Beta", fields: [{ key: "futureFlag", type: "toggle", label: "Future flag", value: true }] }] },
  ],
};

describe("7-page Windows settings projection, migration, and search", () => {
  it("exposes 7 canonical destinations with Devices first and migrates all 10 legacy lastPage IDs with dual-write", () => {
    expect(SETTINGS_DESTINATIONS.map((d) => d.id)).toEqual([
      "devices", "general", "models", "workspace", "tools", "voice", "privacy",
    ]);
    expect(filterSettingsDestinations("paired macs").map((d) => d.id)).toEqual(["devices"]);
    expect(filterSettingsDestinations("privacy").map((d) => d.id)).toEqual(["privacy"]);
    expect(filterSettingsDestinations("").length).toBe(7);
    const legacyPairs: Array<[string, string]> = [
      ["macs", "devices"], ["models", "models"], ["tools", "tools"], ["home", "workspace"],
      ["memory", "workspace"], ["voice", "voice"], ["location", "privacy"],
      ["notifications", "voice"], ["appearance", "general"], ["about", "general"],
    ];
    for (const [legacy, expected] of legacyPairs) {
      expect(migrateSettingsDestination(legacy)).toBe(expected);
    }
    const store = makeMemoryStorage();
    store.setItem(LAST_PAGE_LEGACY_KEY, "notifications");
    expect(restoreSettingsDestination(store)).toBe("voice");
    saveSettingsDestination("privacy", store);
    expect(store.data[LAST_PAGE_V2_KEY]).toBe("privacy");
    expect(store.data[LAST_PAGE_LEGACY_KEY]).toBe("location");
    expect(restoreSettingsDestination(store)).toBe("privacy");
  });

  it("projects every wire field exactly once, prunes empty groups, and routes future pages safely", () => {
    const values = settingsValues(fullManifest);
    const unfiltered = projectSettingsManifest(fullManifest, values, { filterVisible: false });
    const wireKeys = fullManifest.pages.flatMap((p) => p.sections.flatMap((s) => s.fields.map((f) => f.key)));
    const projectedKeys = SETTINGS_DESTINATIONS.flatMap((d) => [
      ...unfiltered[d.id].primary, ...unfiltered[d.id].advanced,
    ].flatMap((s) => s.section.fields.map((f) => f.key)));

    expect(projectedKeys.length).toBe(wireKeys.length);
    expect(new Set(projectedKeys)).toEqual(new Set(wireKeys));
    expect(unfiltered.voice.primary.some((s) => s.wireSectionID === "duplexVoice")).toBe(true);
    expect(unfiltered.models.primary.some((s) => s.wireSectionID === "duplexVoice")).toBe(false);
    expect(unfiltered.models.advanced.some((s) => s.wireSectionID === "acp")).toBe(true);
    expect(unfiltered.workspace.advanced.some((s) => s.wireSectionID === "builds")).toBe(true);
    expect(unfiltered.privacy.primary.flatMap((s) => s.section.fields).some((f) => f.key === "allowActions")).toBe(true);
    expect(unfiltered.general.primary.flatMap((s) => s.section.fields).some((f) => f.key === "futureFlag")).toBe(true);

    const filtered = projectSettingsManifest(fullManifest, values, { filterVisible: true });
    expect(filtered.devices.advanced).toEqual([]);
  });

  it("partitions Ready/Needs-Sign-In backends before Unavailable backends", () => {
    const parts = partitionWindowsBackends([
      { id: "copilot", name: "Copilot", state: "ready" },
      { id: "claude", name: "Claude Code", state: "needsSignIn" },
      { id: "codex", name: "Codex", state: "notInstalled" },
    ] as Parameters<typeof partitionWindowsBackends>[0]);
    expect(parts.primary.map((b) => b.id)).toEqual(["copilot", "claude"]);
    expect(parts.unavailable.map((b) => b.id)).toEqual(["codex"]);
  });

  it("indexes manifest labels and native sections with prerequisite hints and never leaks field values", () => {
    const values = settingsValues(fullManifest);
    const portHits = searchSettings("HTTP port", fullManifest, values, "Studio Mac");
    expect(portHits[0]?.destination).toBe("devices");
    expect(portHits[0]?.isAdvanced).toBe(true);
    expect(portHits[0]?.prerequisiteFieldKey).toBe("remoteControlEnabled");
    expect(portHits[0]?.prerequisiteHint).toContain("Remote control");

    const nativeHits = searchSettings("seatbelt", fullManifest, values, "Studio Mac");
    expect(nativeHits.some((h) => h.destination === "privacy" && h.isAdvanced)).toBe(true);
    expect(searchSettings("hooks", fullManifest, values, "Studio Mac").some((h) => h.destination === "tools" && h.isAdvanced)).toBe(true);
    expect(searchSettings("ACP Profiles", fullManifest, values, "Studio Mac").some((h) => h.destination === "models" && h.isAdvanced)).toBe(true);
    expect(searchSettings("Build Resources", fullManifest, values, "Studio Mac").some((h) => h.destination === "workspace" && h.isAdvanced)).toBe(true);

    // Unavailable backend field search sets openUnavailableBackends=true and routes to Models › Add another backend.
    const unavailableHits = searchSettings("Claude Code", fullManifest, values, "Studio Mac", new Set(["claude"]));
    const claudeHit = unavailableHits.find((h) => h.id === "field.claudeModel");
    expect(claudeHit?.destination).toBe("models");
    expect(claudeHit?.openUnavailableBackends).toBe(true);
    expect(claudeHit?.sectionID).toBe("claude");

    const leaked = searchSettings("/tmp/private-ws", fullManifest, values, "Studio Mac");
    expect(leaked).toEqual([]);
  });
});

describe("the Settings sidebar", () => {
  it("draws every destination's icon: a missing one leaves the whole window blank", () => {
    expect(SETTINGS_DESTINATIONS.filter((item) => symbolIcon(item.icon) !== item.icon).map((item) => item.icon)).toEqual([]);
    expect(symbolIcon("lock.shield"), "control: the icon 0.5.2 to 0.5.5 asked for doesn't exist").toBeUndefined();
  });
});
