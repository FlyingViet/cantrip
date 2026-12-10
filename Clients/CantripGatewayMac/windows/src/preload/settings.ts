// The Settings window's only access to the app (saved Macs, pairing links, the log, and the Mac's
// settings, shared MCP list and backend status through the main process, which holds the token).
import { contextBridge, ipcRenderer } from "electron";

contextBridge.exposeInMainWorld("gatewaySettings", {
  state: () => ipcRenderer.invoke("gateway:state"),
  parseLink: (link: string) => ipcRenderer.invoke("gateway:parse-link", link),
  test: (form: unknown) => ipcRenderer.invoke("gateway:test", form),
  probeServers: () => ipcRenderer.invoke("gateway:probe-servers"),
  add: (form: unknown) => ipcRenderer.invoke("gateway:add", form),
  updateFallback: (input: unknown) => ipcRenderer.invoke("gateway:update-fallback", input),
  select: (id: string) => ipcRenderer.invoke("gateway:select", id),
  remove: (id: string) => ipcRenderer.invoke("gateway:remove", id),
  openLog: () => ipcRenderer.invoke("gateway:open-log"),
  mcp: (request: unknown) => ipcRenderer.invoke("gateway:mcp", request),
  backends: (request: unknown) => ipcRenderer.invoke("gateway:backends", request),
  hooks: (request: unknown) => ipcRenderer.invoke("gateway:hooks", request),
  settings: (request: unknown) => ipcRenderer.invoke("gateway:settings", request),
  githubSignIn: () => ipcRenderer.invoke("gateway:github-sign-in"),
  openExternal: (url: string) => ipcRenderer.send("gateway:open-external", url),
  onStatus: (callback: (status: unknown) => void) => {
    ipcRenderer.on("gateway:status", (_event, status) => callback(status));
  },
  onServers: (callback: (state: unknown) => void) => {
    ipcRenderer.on("gateway:servers", (_event, state) => callback(state));
  },
  onServerReachability: (callback: (update: unknown) => void) => {
    const listener = (_event: Electron.IpcRendererEvent, update: unknown) => callback(update);
    ipcRenderer.on("gateway:server-reachability", listener);
    return () => ipcRenderer.removeListener("gateway:server-reachability", listener);
  },
  onLink: (callback: (link: string) => void) => {
    ipcRenderer.on("gateway:link", (_event, link) => callback(link));
  },
  onSettingsRevision: (callback: (info: unknown) => void) => {
    ipcRenderer.on("gateway:settings-revision", (_event, info) => callback(info));
  },
  onBack: (callback: () => void) => {
    ipcRenderer.on("gateway:settings-back", () => callback());
  },
});
