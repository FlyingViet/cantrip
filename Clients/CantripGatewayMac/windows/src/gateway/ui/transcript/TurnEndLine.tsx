import type { JSX } from "preact";
import type { RemoteTurnEnd } from "../../api/types";
import { Icon } from "../icons";

/** Why a turn ended, in the host's words; nothing after a normal finish or from an older Mac. */
export function TurnEndLine({ end }: { end?: RemoteTurnEnd }): JSX.Element | null {
  return end?.label ? <div class="turn-end"><Icon name="info.circle" size={12} />{end.label}</div> : null;
}
