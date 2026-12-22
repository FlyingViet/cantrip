// The Gateway page's only access to the app (top frame only; MCP App frames get nothing).
import { contextBridge, ipcRenderer } from "electron";

interface Hello {
  key: string;
  version: string;
  platform: string;
  server: string;
  focused: boolean;
  status: { connected: boolean; route: string; message: string; server: string; connectionID: string; isLocal?: boolean; isFallback?: boolean };
  servers?: Array<{ id: string; name: string; isLocal: boolean; selected: boolean }>;
}

const hello = ipcRenderer.sendSync("gateway:hello") as Hello | null;

if (hello) {
  contextBridge.exposeInMainWorld("cantripGateway", {
    key: hello.key,
    version: hello.version,
    platform: hello.platform,
    server: hello.server,
    focused: hello.focused,
    status: hello.status,
    servers: hello.servers ?? [],
    openSettings: () => ipcRenderer.send("gateway:open-settings"),
    switchServer: (id: string) => ipcRenderer.invoke("gateway:switch-server", id),
    openExternal: (url: string) => ipcRenderer.send("gateway:open-external", url),
    showLog: () => ipcRenderer.send("gateway:show-log"),
    reportSettings: (info: { supportsSettings: boolean; settingsRevision: string }) =>
      ipcRenderer.send("gateway:settings-revision", info),
    saveArtifact: (request: { id: string; folder: boolean; name: string }) =>
      ipcRenderer.invoke("gateway:save-artifact", request),
    registerSpaceFrame: (html: string) =>
      ipcRenderer.invoke("gateway:register-space-frame", html) as Promise<{ id: string; url: string }>,
    disposeSpaceFrame: (id: string) =>
      ipcRenderer.send("gateway:dispose-space-frame", id),
    notifyApproval: (notice: { id: string; title: string; body: string }) =>
      ipcRenderer.send("gateway:notify-approval", notice),
    onApproval: (callback: (id: string) => void) => {
      ipcRenderer.on("gateway:approval", (_event, id) => callback(String(id)));
    },
    onStatus: (callback: (status: Hello["status"]) => void) => {
      ipcRenderer.on("gateway:status", (_event, status) => callback(status));
    },
    onServers: (callback: (servers: NonNullable<Hello["servers"]>) => void) => {
      ipcRenderer.on("gateway:servers-summary", (_event, servers) => callback(servers));
    },
    onCommand: (callback: (command: string) => void) => {
      ipcRenderer.on("gateway:command", (_event, command) => callback(command));
    },
    onActive: (callback: (active: boolean) => void) => {
      ipcRenderer.on("gateway:active", (_event, active) => callback(Boolean(active)));
    },
  });
}
