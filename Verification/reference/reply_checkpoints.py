"""Reference for how a reply is split into text and collapsed checkpoint rows.

Written from the rules, not from the Swift, browser or TypeScript splitters:

* a line that is ``` and the word cantrip-checkpoint opens a checkpoint; a line that is only ```
  closes it; another opening line, or the end of the reply, ends one that was never closed;
* rows are numbered in reply order, after the `after` checkpoints before this text;
* inside a longer fence (four or more backticks, three or more tildes) the format is only quoted;
* while the reply streams, a last line that could still become an opening line is not shown;
* text between rows loses its outer blank lines, and blank text is dropped. A reply with nothing
  to take out is returned as it is.

The cases are `Specs/turn-events/reply-checkpoints.v1.json`; the Windows `npm test` runs them too.
"""

from __future__ import annotations

import json
from pathlib import Path
from typing import Callable, List

CASES = Path(__file__).resolve().parents[2] / "Specs/turn-events/reply-checkpoints.v1.json"
OPENING = "```cantrip-checkpoint"


def load_cases(path: Path = CASES) -> List[dict]:
    return json.loads(path.read_text(encoding="utf-8"))["cases"]


def _opens(line: str) -> bool:
    return line.startswith("```") and line[3:].strip() == "cantrip-checkpoint"


def split(reply: str, streaming: bool = False, after: int = 0) -> List[dict]:
    lines = reply.split("\n")
    held = streaming and bool(lines[-1].strip()) and OPENING.startswith(lines[-1].strip())
    # Label every line first: prose, or the checkpoint it belongs to.
    runs: List[dict] = []
    quoted = ""
    inside = False

    def prose(line: str) -> None:
        if not runs or "text" not in runs[-1]:
            runs.append({"text": []})
        runs[-1]["text"].append(line)

    for number, line in enumerate(lines):
        bare = line.strip()
        if inside:
            if bare == "```":
                runs[-1]["complete"] = True
                inside = False
            elif _opens(bare):
                runs.append({"body": [], "complete": False})
            else:
                runs[-1]["body"].append(line)
        elif quoted:
            if len(bare) >= len(quoted) and set(bare) == {quoted[0]}:
                quoted = ""
            prose(line)
        elif _opens(bare):
            runs.append({"body": [], "complete": False})
            inside = True
        elif held and number == len(lines) - 1:
            continue
        else:
            for mark, least in (("`", 4), ("~", 3)):
                length = len(bare) - len(bare.lstrip(mark))
                if length >= least:
                    quoted = mark * length
            prose(line)
    if not held and not any("body" in run for run in runs):
        return [{"text": reply}]
    pieces: List[dict] = []
    for run in runs:
        if "text" in run:
            text = "\n".join(run["text"]).strip("\r\n")
            if text.strip():
                pieces.append({"text": text})
        else:
            after += 1
            pieces.append({"part": after, "checkpoint": "\n".join(run["body"]).strip(), "complete": run["complete"]})
    return pieces


def split_closed_only(reply: str, streaming: bool = False, after: int = 0) -> List[dict]:
    """Broken: sees a checkpoint only once its closing fence is there, so one being written shows raw."""
    pieces = split(reply, streaming, after)
    return pieces if all(p.get("complete", True) for p in pieces) else [{"text": reply}]


def no_split(reply: str, streaming: bool = False, after: int = 0) -> List[dict]:
    """Broken: the clients as they were, with the raw block in the text."""
    return [{"text": reply}]


def mismatches(recorded: List[dict], splitter: Callable[..., List[dict]] = split) -> List[dict]:
    """`recorded`: {name, splitter, pieces} from the real Swift and browser splitters."""
    cases = {case["name"]: case for case in load_cases()}
    out = []
    for who in ("swift", "web"):
        seen = {row["name"] for row in recorded if row.get("splitter") == who}
        out += [{"splitter": who, "not_recorded": name} for name in sorted(set(cases) - seen)]
    for row in recorded:
        case = cases.get(row.get("name", ""))
        want = splitter(case["reply"], case["streaming"], case["after"]) if case else None
        if row.get("pieces") != want:
            out.append({"splitter": row.get("splitter"), "case": row.get("name"), "recorded": row.get("pieces"), "reference": want})
    return out


def fixture_mismatches(splitter: Callable[..., List[dict]] = split) -> List[str]:
    return [case["name"] for case in load_cases()
            if splitter(case["reply"], case["streaming"], case["after"]) != case["pieces"]]
