// Runs On (CantripTabDeviceSheet, CantripTabDevice.swift): the devices a tab can run on, and why another can't take it.
import type { JSX } from "preact";
import { useEffect, useState } from "preact/hooks";
import type { ClusterDevice, TabPlacementResponse } from "../../api/types";
import { isRunningChecks } from "../../state/format";
import * as remote from "../../state/remote";
import { FormSection, Sheet, Spinner } from "../kit";
import { Warning, findSession, useAlive } from "./common";
import { placementFooter, writeFailure } from "./sheetLogic";

export function TabDeviceSheet(props: { sessionID: string; onClose: () => void }): JSX.Element {
  const [placement, setPlacement] = useState<TabPlacementResponse | null>(null);
  const [target, setTarget] = useState<string | null>(null);
  const [problem, setProblem] = useState<string | null>(null);
  const alive = useAlive();
  const session = findSession(props.sessionID);
  const device = session?.device;
  const busy = session && isRunningChecks(session) ? "checking" : session?.isStreaming ? "working" : null;
  const moving = target !== null || device?.state === "moving" || placement?.moving === true;

  const load = async () => {
    try {
      const next = await remote.tabPlacement(props.sessionID);
      if (alive.current) setPlacement(next);
    } catch (failure) {
      if (alive.current) setProblem(writeFailure(failure) || "Your devices couldn't be checked.");
    }
  };
  useEffect(() => { void load(); }, [busy, device?.id, device?.state, device?.online, device?.message]);

  const move = async (to: ClusterDevice) => {
    setTarget(to.id);
    setProblem(null);
    try {
      await remote.moveToDevice(props.sessionID, to.id);
    } catch (failure) {
      if (alive.current) setProblem(writeFailure(failure) || "The tab couldn't move.");
    }
    if (!alive.current) return;
    setTarget(null);
    await load();
  };

  const warning = problem ?? (device?.state === "failed" ? device.message ?? "The tab couldn't move. It still runs where it was." : null);
  return (
    <Sheet title="Runs On" onClose={props.onClose} width={440} height={320}
      footer={<button type="button" class="btn primary" onClick={props.onClose}>Done</button>}>
      {placement ? (
        <FormSection footer={placementFooter(placement, device, busy)}>
          {placement.devices.map((item) => {
            const stays = item.current === true && moving && target === null && placement.canStay === true;
            const note = stays ? "Runs here now. Select to keep it here." : item.current ? "Runs here now" : placement.reason ? null : item.reason;
            const waiting = target === item.id || (device?.state === "moving" && device.to === item.name);
            return (
              <button type="button" key={item.id} class="form-row btn plain device-row" aria-current={item.current ? "true" : undefined}
                disabled={!stays && (item.current || item.eligible !== true || moving || busy === "checking")} onClick={() => void move(item)}>
                <span class="device-text"><span>{item.name}</span>{note ? <small class="muted">{note}</small> : null}</span>
                {waiting ? <Spinner size="small" /> : item.current ? <span aria-hidden="true">✓</span> : null}
              </button>
            );
          })}
        </FormSection>
      ) : warning ? null : <p class="row muted"><Spinner size="small" /> Checking your devices…</p>}
      {warning ? <Warning>{warning}</Warning> : null}
    </Sheet>
  );
}
