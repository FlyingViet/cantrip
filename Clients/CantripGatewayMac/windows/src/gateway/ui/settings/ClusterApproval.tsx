// The approval sheet in this PC's own Settings: what is about to change, the code a joining device shows,
// then Windows Hello, which the host asks for. A paired PC never gets here: its buttons stay locked.
import { signal } from "@preact/signals";
import type { JSX } from "preact";
import { useState } from "preact/hooks";
import type { SettingsSigned } from "../../api/types";
import { Sheet } from "../kit";
import { approvalCopy, codeDigits } from "./clusterApprovalLogic";

const pending = signal<{ signed: SettingsSigned; resolve(code: string | null): void } | null>(null);

/** The typed code ("" when none is needed), or null when the owner cancelled. */
export function askToApprove(signed: SettingsSigned): Promise<string | null> {
  return new Promise((resolve) => {
    pending.value?.resolve(null);
    pending.value = { signed, resolve };
  });
}

export function ClusterApprovalLayer(): JSX.Element | null {
  const shown = pending.value;
  return shown ? <ApprovalSheet key={`${shown.signed.kind}/${shown.signed.name}`} signed={shown.signed} finish={(code) => { pending.value = null; shown.resolve(code); }} /> : null;
}

function ApprovalSheet(props: { signed: SettingsSigned; finish(code: string | null): void }): JSX.Element {
  const { signed, finish } = props;
  const [code, setCode] = useState("");
  const copy = approvalCopy(signed);
  const ready = !signed.needsCode || code.length === 6;
  return (
    <Sheet title={copy.title} onClose={() => finish(null)} width={440} fit class="alert-sheet"
      footer={<>
        <button type="button" class="btn" onClick={() => finish(null)}>Cancel</button>
        <button type="button" class={`btn primary${copy.destructive ? " destructive" : ""}`} data-autofocus={signed.needsCode ? undefined : true}
          disabled={!ready} onClick={() => finish(code)}>{copy.action}</button>
      </>}>
      {copy.rows.map(([label, value]) => (
        <div key={label} class="row gap-sm" style={{ padding: "4px 0", justifyContent: "space-between" }}><span class="muted">{label}</span><span class="selectable">{value}</span></div>
      ))}
      <p style={{ margin: "8px 0 4px" }}>{copy.detail}</p>
      {signed.needsCode ? (
        <div style={{ margin: "8px 0" }}>
          <label for="cluster-code" style={{ display: "block", marginBottom: "6px" }}>Code shown on {signed.name}</label>
          <input id="cluster-code" class="text-field mono" type="text" inputMode="numeric" autocomplete="one-time-code" placeholder="6-digit code" value={code} data-autofocus
            aria-describedby="cluster-code-help" onInput={(event) => setCode(codeDigits((event.currentTarget as HTMLInputElement).value))}
            onKeyDown={(event) => { if (event.key === "Enter" && ready) { event.preventDefault(); finish(code); } }} />
          <p id="cluster-code-help" class="caption muted">This request didn't come over Tailscale, so the code proves it's your device.</p>
        </div>
      ) : null}
      <p class="caption muted">Windows then asks for your face, fingerprint or PIN.</p>
    </Sheet>
  );
}
