// Background Windows (CantripAgentWindowsView, CantripAgentWindows.swift): the Mac apps agents are using, live,
// with Show on Mac, Open Tab and Stop. The Mac owns every rule (docs/agent-windows.md); nothing here can open a
// window or act in one. It reads only while this window shows, and pictures stay in memory.
import type { JSX } from "preact";
import { batch, useSignal } from "@preact/signals";
import { useRef } from "preact/hooks";
import { api } from "../../api/client";
import type { AgentWindow, AgentWindowPicture, AgentWindowsStatus } from "../../api/types";
import { agents } from "../../state/agentsAndSpaces";
import * as nav from "../../state/nav";
import * as remote from "../../state/remote";
import { Icon } from "../icons";
import { Sheet } from "../kit";
import { Caption, Loading, Warning, useAlive, usePolling } from "./common";
import { agentWindowName, agentWindowsEmpty, agentWindowPictureURL, errorText, isUnsupported, writeFailure } from "./sheetLogic";

const PATH = "/api/v1/agent-windows";

/** Home, a specialist agent's chat or a project tab, whichever has the window. */
export function openAgentWindowTab(id: string): void {
  if (id === remote.homeID.value) nav.showHome("chat");
  else if (agents.value.some((agent) => agent.id === id)) nav.openAgent(id);
  else nav.openTab(id);
}

export function AgentWindowsSheet(props: { onClose: () => void }): JSX.Element {
  const status = useSignal<AgentWindowsStatus | null>(null);
  const pictures = useSignal<Record<string, string>>({});
  const problems = useSignal<Record<string, string>>({});
  const busy = useSignal<string[]>([]);
  const error = useSignal<string | null>(null);
  const focused = useSignal<string | null>(null);
  /** Moves with every Stop or Show, so a read that started before it can't bring a stopped window back. */
  const writes = useRef(0);
  const alive = useAlive();

  const take = (next: AgentWindowsStatus) => batch(() => {
    const ids = new Set(next.windows.map((window) => window.id));
    const keep = (values: Record<string, string>) => Object.fromEntries(Object.entries(values).filter(([id]) => ids.has(id)));
    status.value = next;
    pictures.value = keep(pictures.value);
    problems.value = keep(problems.value);
    if (focused.value && !ids.has(focused.value)) focused.value = null;
    remote.agentWindowCount.value = next.windows.length;
  });
  const has = (id: string) => status.value?.windows.some((window) => window.id === id) === true;

  usePolling(async () => {
    const started = writes.current;
    try {
      const next = await api<AgentWindowsStatus>(PATH);
      if (!alive.current || started !== writes.current) return 0;
      take(next);
      error.value = null;
    } catch (failure) {
      if (alive.current) error.value = isUnsupported(failure) ? "Update and reopen Cantrip on the Mac to use background windows." : errorText(failure);
      return 5000;
    }
    if (status.value?.problem) return 2000;
    // One after another: a slow connection never has several pictures on the way.
    for (const window of status.value?.windows ?? []) {
      if (!alive.current || document.visibilityState === "hidden") break;
      if (!has(window.id) || (focused.value && focused.value !== window.id)) continue;
      try {
        const url = agentWindowPictureURL(await api<AgentWindowPicture>(`${PATH}/${window.id}/picture`));
        if (!alive.current || !has(window.id)) continue;
        batch(() => {
          pictures.value = { ...pictures.value, [window.id]: url };
          const { [window.id]: _, ...rest } = problems.value;
          problems.value = rest;
        });
      } catch (failure) {
        if (alive.current && has(window.id)) problems.value = { ...problems.value, [window.id]: errorText(failure) };
      }
    }
    return 1000;
  });

  /** Its own request (not remote.mutate), so Stop never waits behind another change. */
  const write = async (path: string, id: string) => {
    writes.current++;
    busy.value = [...busy.value, id];
    try {
      const next = await api<AgentWindowsStatus>(`${PATH}${path}`, { method: "POST", body: {} });
      if (!alive.current) return;
      writes.current++;
      take(next);
      error.value = null;
    } catch (failure) {
      if (alive.current) error.value = writeFailure(failure);
    } finally {
      if (alive.current) busy.value = busy.value.filter((item) => item !== id);
    }
  };

  const windows = status.value?.windows ?? [];
  const shown = focused.value ? windows.filter((window) => window.id === focused.value) : windows;
  const stoppingAll = busy.value.includes("all");
  const empty = status.value && windows.length === 0 ? agentWindowsEmpty(status.value.enabled) : null;

  return (
    <Sheet title="Background Windows" onClose={props.onClose} width={860} height={660}
      actions={windows.length > 1 ? (
        <button type="button" class="btn destructive" disabled={stoppingAll} onClick={() => void write("/stop", "all")}>Stop All</button>
      ) : undefined}
      footer={<button type="button" class="btn primary" onClick={props.onClose}>Done</button>}>
      <div class="sh-stack wide">
        {error.value ? <Warning>{error.value}</Warning> : null}
        {status.value?.problem ? <Warning>{status.value.problem}</Warning> : null}
        {!status.value && !error.value ? <Loading text="Looking for windows…" /> : null}
        {empty ? (
          <div class="sh-windows-empty">
            <Icon name="macwindow.on.rectangle" size={28} />
            <span class="headline">{empty.title}</span>
            <p class="muted">{empty.text}</p>
          </div>
        ) : null}
        {focused.value && windows.length > 1 ? (
          <div class="sh-buttons" role="group" aria-label="Window">
            <button type="button" class="btn" onClick={() => { focused.value = null; }}>All</button>
            {windows.map((window) => (
              <button key={window.id} type="button" class="btn" aria-pressed={window.id === focused.value ? "true" : "false"}
                onClick={() => { focused.value = window.id; }}>{window.app}</button>
            ))}
          </div>
        ) : null}
        <div class={`sh-windows${focused.value ? " large" : ""}`}>
          {shown.map((window) => (
            <AgentWindowCard key={window.id} window={window} picture={pictures.value[window.id]} problem={problems.value[window.id]}
              large={focused.value === window.id} busy={stoppingAll || busy.value.includes(window.id)}
              onFocus={() => { focused.value = focused.value === window.id ? null : window.id; }}
              onShow={() => void write(`/${window.id}/show`, window.id)}
              onOpenTab={() => { props.onClose(); openAgentWindowTab(window.tabID); }}
              onStop={() => void write(`/${window.id}/stop`, window.id)} />
          ))}
        </div>
        {windows.length > 0 ? <Caption>Stop takes the window from the agent and leaves it open. Pictures aren't saved.</Caption> : null}
      </div>
    </Sheet>
  );
}

export function AgentWindowCard(props: {
  window: AgentWindow; picture?: string; problem?: string; large: boolean; busy: boolean;
  onFocus: () => void; onShow: () => void; onOpenTab: () => void; onStop: () => void;
}): JSX.Element {
  const { window } = props;
  const name = agentWindowName(window);
  return (
    <section class={`sh-window${window.waiting ? " waiting" : ""}`} aria-label={name}>
      <button type="button" class="sh-window-picture" aria-label={`Live picture of ${name}`}
        title={props.large ? "Show all windows" : "Show this window larger"} onClick={props.onFocus}>
        {props.picture ? <img src={props.picture} alt="" draggable={false} class={props.problem ? "old" : undefined} /> : null}
        {props.problem ? <span class="sh-window-problem">{props.problem}</span> : props.picture ? null : <Loading text="Loading picture…" />}
      </button>
      <div class="sh-stack">
        <span class="headline">{name}</span>
        <span class="muted">{window.tab}</span>
        <span class={window.waiting ? "sh-warning" : "muted"}>{window.activity}</span>
        {window.shared ? <Caption>This is your own window: the agent shares it with you.</Caption> : null}
      </div>
      <div class="sh-buttons">
        <button type="button" class="btn" disabled={props.busy} onClick={props.onOpenTab}>{window.waiting ? "Answer in Tab" : "Open Tab"}</button>
        <button type="button" class="btn" disabled={props.busy} onClick={props.onShow}>Show on Mac</button>
        <button type="button" class="btn destructive" disabled={props.busy} onClick={props.onStop}>Stop</button>
      </div>
    </section>
  );
}
