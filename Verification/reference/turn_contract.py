"""Reference for the normalized turn-event contract (`Specs/turn-events/turn-events.v1.json`).

Written from the contract, not from the Swift or the TypeScript. It holds three things:

* `validate_*`: an event, a decision, a capability declaration or a fixture against the contract;
* `Engine`: the checkpoint engine as the contract describes it. It reads normalized events and
  returns decisions, and knows nothing about any backend or host;
* `parse` and `estimate`: the checkpoint block reader and the context estimate.

The fixtures in `Specs/turn-events/fixtures/` are generated from this engine
(`Specs/turn-events/make_fixtures.py`, which also asserts each scenario's decisions by hand). The
Swift tests and the Windows `npm test` replay the same files, so a host that decides differently
from this reference fails its own suite.
"""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any, Dict, List, Optional

REPO = Path(__file__).resolve().parents[2]
CONTRACT_PATH = REPO / "Specs/turn-events/turn-events.v1.json"
CAPABILITIES_PATH = REPO / "Specs/turn-events/capabilities.v1.json"
FIXTURES = REPO / "Specs/turn-events/fixtures"


def load_contract(path: Path = CONTRACT_PATH) -> dict:
    return json.loads(path.read_text(encoding="utf-8"))


# --------------------------------------------------------------------------------------------
# Validation
# --------------------------------------------------------------------------------------------

def _type_ok(value: Any, kind: str) -> bool:
    if kind == "string":
        return isinstance(value, str)
    if kind == "boolean":
        return isinstance(value, bool)
    if kind == "integer":
        return isinstance(value, int) and not isinstance(value, bool)
    if kind == "number":
        return isinstance(value, (int, float)) and not isinstance(value, bool)
    if kind == "integerOrNull":
        return value is None or (isinstance(value, int) and not isinstance(value, bool))
    if kind == "stringList":
        return isinstance(value, list) and all(isinstance(item, str) for item in value)
    return False


def contract_problems(contract: dict) -> List[str]:
    """What is wrong with the contract file itself."""
    out: List[str] = []
    if contract.get("contract") != "cantrip.turn-events":
        out.append("`contract` is not \"cantrip.turn-events\"")
    if not isinstance(contract.get("version"), int) or isinstance(contract.get("version"), bool):
        out.append("`version` is not an integer")
    types = contract.get("types") or []
    for section in ("events", "decisions"):
        entries = contract.get(section)
        if not isinstance(entries, dict) or not entries:
            out.append(f"`{section}` is missing or empty")
            continue
        for name, entry in entries.items():
            fields = entry.get("fields") if isinstance(entry, dict) else None
            if not isinstance(fields, dict):
                out.append(f"{section}.{name} has no `fields` object")
                continue
            if section == "events" and entry.get("from") not in ("backend", "host"):
                out.append(f"events.{name}.from is {entry.get('from')!r}, not \"backend\" or \"host\"")
            for field, spec in fields.items():
                kind = spec.get("type") if isinstance(spec, dict) else None
                if kind not in types:
                    out.append(f"{section}.{name}.{field} has type {kind!r}, which is not one of {types}")
                values = spec.get("values") if isinstance(spec, dict) else None
                if values is not None and (kind != "string" or not _type_ok(values, "stringList") or not values):
                    out.append(f"{section}.{name}.{field}.values must be a list of strings on a string field")
    capability_fields = (contract.get("capabilities") or {}).get("fields")
    if not isinstance(capability_fields, dict) or not capability_fields:
        out.append("`capabilities.fields` is missing or empty")
    else:
        for name, spec in capability_fields.items():
            if not isinstance(spec.get("values"), dict) or not spec["values"]:
                out.append(f"capabilities.fields.{name}.values is missing or empty")
    policy = contract.get("policy") or {}
    for key in ("contextTokens", "minToolCalls", "toolCalls", "inputTokens", "wallSeconds", "floorTokens",
                "retrySpacing", "maxRequestsPerSegment"):
        if not _type_ok(policy.get(key), "integer") or policy.get(key, 0) < 0:
            out.append(f"policy.{key} is not a non-negative integer")
    for key in ("enabled", "moving"):
        if not _type_ok(policy.get(key), "boolean"):
            out.append(f"policy.{key} is not a boolean")
    estimate = contract.get("estimate") or {}
    for key in ("overheadTokens", "charactersPerToken"):
        if not _type_ok(estimate.get(key), "integer") or estimate.get(key, 0) <= 0:
            out.append(f"estimate.{key} is not a positive integer")
    checkpoint = contract.get("checkpoint") or {}
    sections = checkpoint.get("sections")
    required = checkpoint.get("required")
    if not _type_ok(sections, "stringList") or not sections:
        out.append("checkpoint.sections is not a list of names")
    elif not _type_ok(required, "stringList") or any(name not in sections for name in required):
        out.append("checkpoint.required names a part that is not in checkpoint.sections")
    if not isinstance(checkpoint.get("fence"), str) or not checkpoint.get("fence"):
        out.append("checkpoint.fence is missing")
    reasons = set(_values(contract, "decisions", "request", "reason"))
    if set((checkpoint.get("reasonPhrases") or {}).keys()) != reasons:
        out.append("checkpoint.reasonPhrases does not have exactly one phrase per request reason")
    whys = set(_values(contract, "decisions", "carryOn", "why"))
    if set((checkpoint.get("carryOnPhrases") or {}).keys()) != whys:
        out.append("checkpoint.carryOnPhrases does not have exactly one phrase per carryOn reason")
    for name in ("request", "defer", "switch", "checkpointWritten"):
        if set(_values(contract, "decisions", name, "reason")) != reasons:
            out.append(f"decisions.{name}.reason does not list the same reasons as decisions.request.reason")
    channels = set(_values(contract, "decisions", "request", "channel"))
    delivery = set(((capability_fields or {}).get("noteDelivery") or {}).get("values", {}).keys())
    if capability_fields and channels != delivery - {"none"}:
        out.append("decisions.request.channel and capabilities.fields.noteDelivery name different channels")
    for key in ("hosts", "backends"):
        if not _type_ok(contract.get(key), "stringList") or not contract.get(key):
            out.append(f"`{key}` is not a list of names")
    return out


def _values(contract: dict, section: str, name: str, field: str) -> List[str]:
    try:
        return list(contract[section][name]["fields"][field].get("values") or [])
    except (KeyError, TypeError, AttributeError):
        return []


def record_problems(contract: dict, section: str, record: Any) -> List[str]:
    """An event (`section` = "events") or a decision ("decisions") against the contract."""
    if not isinstance(record, dict) or not isinstance(record.get("type"), str):
        return [f"not an object with a `type`: {record!r}"]
    kind = record["type"]
    entry = (contract.get(section) or {}).get(kind)
    if entry is None:
        return [f"`{kind}` is not in the contract's {section}"]
    out = []
    fields = entry["fields"]
    for field, spec in fields.items():
        if field not in record:
            if spec.get("required"):
                out.append(f"{kind} lacks required `{field}`")
            continue
        if not _type_ok(record[field], spec["type"]):
            out.append(f"{kind}.{field} is {record[field]!r}, not {spec['type']}")
        elif spec.get("values") and record[field] not in spec["values"]:
            out.append(f"{kind}.{field} is {record[field]!r}, not one of {spec['values']}")
    for field in record:
        if field != "type" and field not in fields:
            out.append(f"{kind} has `{field}`, which the contract does not define")
    return out


def capability_problems(contract: dict, declaration: Any) -> List[str]:
    fields = contract["capabilities"]["fields"]
    if not isinstance(declaration, dict):
        return [f"not an object: {declaration!r}"]
    out = []
    for name, spec in fields.items():
        if declaration.get(name) not in spec["values"]:
            out.append(f"{name} is {declaration.get(name)!r}, not one of {sorted(spec['values'])}")
    for name in declaration:
        if name not in fields:
            out.append(f"`{name}` is not a capability field")
    return out


def table_problems(contract: dict, table: dict) -> List[str]:
    """The per-host, per-backend declarations (`capabilities.v1.json`)."""
    out = []
    if table.get("version") != contract.get("version"):
        out.append(f"capabilities version {table.get('version')!r} is not the contract's {contract.get('version')!r}")
    hosts = table.get("hosts")
    if not isinstance(hosts, dict):
        return out + ["`hosts` is missing"]
    if sorted(hosts) != sorted(contract["hosts"]):
        out.append(f"hosts are {sorted(hosts)}, the contract names {sorted(contract['hosts'])}")
    for host, rows in hosts.items():
        if not isinstance(rows, dict) or sorted(rows) != sorted(contract["backends"]):
            out.append(f"{host} does not have exactly one row per backend {contract['backends']}")
            continue
        for backend, row in rows.items():
            where = f"{host}/{backend}"
            if not isinstance(row, dict):
                out.append(f"{where} is not an object")
                continue
            if row.get("hosted") is False:
                if not row.get("gap"):
                    out.append(f"{where} is not hosted and gives no `gap`")
                continue
            declared = {k: row.get(k) for k in contract["capabilities"]["fields"]}
            out += [f"{where}: {problem}" for problem in capability_problems(contract, declared)]
            supported = checkpoints_supported(declared)
            if supported and not row.get("proof"):
                out.append(f"{where} supports checkpoints and names no `proof` test")
            if not supported and not row.get("gap"):
                out.append(f"{where} does not support checkpoints and gives no `gap`")
            uses_fallback = declared.get("noteDelivery") == "toolResult" or declared.get("contextUsage") == "estimated"
            if supported and uses_fallback and not row.get("fallback"):
                out.append(f"{where} uses a fallback and does not describe it in `fallback`")
    return out


def checkpoints_supported(declaration: dict) -> bool:
    return declaration.get("noteDelivery") in ("midTurn", "toolResult") and declaration.get("sessionReset") == "native"


# --------------------------------------------------------------------------------------------
# Checkpoint block and context estimate
# --------------------------------------------------------------------------------------------

def parse(contract: dict, reply: str) -> dict:
    """The last checkpoint block in `reply`: {"kind": "none" | "incomplete" | "valid", ...}."""
    fence = contract["checkpoint"]["fence"]
    sections = contract["checkpoint"]["sections"]
    required = contract["checkpoint"]["required"]
    lines = reply.split("\n")
    opened = None
    for index, line in enumerate(lines):
        stripped = line.strip(" \t")
        if stripped.startswith("```") and stripped[3:].strip(" \t") == fence:
            opened = index
    if opened is None:
        return {"kind": "none"}
    closed = len(lines)
    for index in range(opened + 1, len(lines)):
        if lines[index].strip(" \t") == "```":
            closed = index
            break
    body = lines[opened + 1:closed]
    found: Dict[str, str] = {}
    current = None
    for line in body:
        stripped = line.strip(" \t")
        name = next((s for s in sections if len(stripped) > len(s) and stripped.lower().startswith(s.lower() + ":")), None)
        if name is not None:
            current = name
            found[name] = stripped[len(name) + 1:].strip(" \t")
        elif current is not None:
            found[current] = found[current] + "\n" + line
    found = {name: value.strip(" \t\n\r") for name, value in found.items()}
    missing = [name for name in required if not found.get(name)]
    if missing:
        return {"kind": "incomplete", "missing": missing}
    return {"kind": "valid", "text": "\n".join(body).strip(" \t\n\r"), "sections": found}


def estimate(contract: dict, characters: int) -> int:
    per = contract["estimate"]["charactersPerToken"]
    return contract["estimate"]["overheadTokens"] + (max(0, characters) + per - 1) // per


# --------------------------------------------------------------------------------------------
# The engine
# --------------------------------------------------------------------------------------------

class Engine:
    """One turn's checkpoint state. `handle(event, at)` returns the decisions for that event;
    `at` is seconds on any clock that only moves forward."""

    def __init__(self, contract: dict, capabilities: dict, policy: Optional[dict] = None, at: float = 0.0):
        self.contract = contract
        self.capabilities = capabilities
        self.policy = dict(contract["policy"])
        self.policy.update(policy or {})
        self.index = 0
        self.finished: List[dict] = []
        self.phase = "watching"   # watching | requested | repairing | switching | off
        self.reason: Optional[str] = None
        self.pending: Optional[str] = None   # a request decision the host has not answered yet
        self.tail = ""
        self._open(at)

    def _open(self, at: float) -> None:
        self.started = at
        self.tools: set = set()
        self.model_calls = 0
        self.input_tokens = 0
        self.context: Optional[int] = None
        self.first: Optional[int] = None
        self.peak: Optional[int] = None
        self.estimated = False
        self.requests = 0
        self.next_request_at = 0
        self.move_asked = False

    # -- the rule ---------------------------------------------------------------------------

    def due(self, at: float) -> Optional[str]:
        p = self.policy
        if p["moving"]:   # someone waits for it: neither size nor the off switch matters
            return "move" if self.tools else None
        if not p["enabled"] or len(self.tools) < p["minToolCalls"] or self.context is None:
            return None
        if self.context >= p["contextTokens"]:
            return "context"
        if self.context < p["floorTokens"]:
            return None
        if len(self.tools) >= p["toolCalls"]:
            return "toolCalls"
        if self.input_tokens >= p["inputTokens"]:
            return "inputTokens"
        if max(0.0, at - self.started) >= p["wallSeconds"]:
            return "wallTime"
        return None

    def _channel(self) -> Optional[str]:
        delivery = self.capabilities.get("noteDelivery")
        if delivery not in ("midTurn", "toolResult") or self.capabilities.get("sessionReset") != "native":
            return None
        return delivery

    def _lapse(self) -> None:
        self.phase = "watching"
        self.reason = None
        self.next_request_at = len(self.tools) + self.policy["retrySpacing"]

    def _record(self, ended_by: Optional[str], at: float) -> dict:
        record = {"index": self.index, "toolCalls": len(self.tools), "modelCalls": self.model_calls,
                  "inputTokens": self.input_tokens, "firstContextTokens": self.first,
                  "peakContextTokens": self.peak, "wallMS": max(0, int(round((at - self.started) * 1000))),
                  "endedBy": ended_by}
        if self.estimated:
            record["estimated"] = True
        return record

    def records(self, at: float) -> Optional[List[dict]]:
        """Every segment, the running one last; None for a turn that was never checkpointed."""
        return self.finished + [self._record(None, at)] if self.finished else None

    # -- events -----------------------------------------------------------------------------

    def handle(self, event: dict, at: float) -> List[dict]:
        kind = event["type"]
        if kind == "toolStarted":
            if event["id"] in self.tools:
                return []
            self.tools.add(event["id"])
            if self.phase == "requested":
                # A step started after the request: a checkpoint written before it is stale.
                self.tail = ""
                if len(self.tools) >= self.next_request_at:
                    self._lapse()
                    return [{"type": "lapse"}]
            return []
        if kind == "toolEnded":
            return []
        if kind == "modelCall":
            self.model_calls += 1
            tokens = event.get("inputTokens")
            self.input_tokens += tokens or 0
            if event.get("estimated"):
                self.estimated = True
            if not event.get("subagent") and tokens is not None:
                self.context = tokens
                self.first = tokens if self.first is None else self.first
                self.peak = max(self.peak or 0, tokens)
            return []
        if kind == "text":
            if self.phase in ("requested", "repairing"):
                self.tail += event["text"]
            return []
        if kind == "safePoint":
            if self.phase != "watching" or self.pending is not None:
                return []
            # The first request for a move waits for no spacing an earlier request left behind.
            if self.policy["moving"]:
                blocked = self.move_asked and len(self.tools) < self.next_request_at
            else:
                blocked = self.requests >= self.policy["maxRequestsPerSegment"] or len(self.tools) < self.next_request_at
            if blocked:
                return []
            reason = self.due(at)
            channel = self._channel()
            if reason is None or channel is None or event.get("deliverable") is False:
                return []
            # Put off, not dropped: asked again some tool calls later.
            self.next_request_at = len(self.tools) + self.policy["retrySpacing"]
            self.move_asked = reason == "move"
            if event.get("backgroundWork"):
                return [{"type": "defer", "reason": reason, "why": "backgroundWork"}]
            if event.get("pendingInput"):
                return [{"type": "defer", "reason": reason, "why": "pendingInput"}]
            self.pending = reason
            return [{"type": "request", "reason": reason, "channel": channel}]
        if kind == "hold":
            if self.pending is not None:
                reason, self.pending = self.pending, None
                return [{"type": "defer", "reason": reason, "why": event["why"]}]
            if self.phase == "switching":
                self._lapse()
                return [{"type": "carryOn", "why": event["why"] if event["why"] != "pendingInput" else "lease"}]
            return []
        if kind == "noteDelivery":
            if event["state"] == "sent":
                if self.pending is None:
                    return []
                self.reason, self.pending = self.pending, None
                self.phase = "requested"
                self.requests += 1
                self.next_request_at = len(self.tools) + self.policy["retrySpacing"]
                self.tail = ""
                return []
            if self.pending is not None:
                self.pending = None
                self.next_request_at = len(self.tools) + self.policy["retrySpacing"]
                return [{"type": "lapse"}]
            if self.phase == "requested":
                self._lapse()
                return [{"type": "lapse"}]
            return []
        if kind == "turnEnded":
            self.pending = None
            if self.phase not in ("requested", "repairing"):
                return [{"type": "finish"}]
            repaired = self.phase == "repairing"
            parsed = parse(self.contract, self.tail)
            if parsed["kind"] == "valid":
                if event.get("backgroundWork"):
                    self._lapse()
                    return [{"type": "carryOn", "why": "backgroundWork"}]
                self.phase = "switching"
                return [{"type": "switch", "reason": self.reason, "segment": self.index + 1}]
            if repaired:
                # Never drop a context without a usable checkpoint: the run keeps its session.
                self.phase = "off"
                return [{"type": "carryOn", "why": "incomplete"}]
            if parsed["kind"] == "incomplete":
                self.phase = "repairing"
                self.tail = ""
                return [{"type": "repair", "missing": parsed["missing"]}]
            self.phase = "watching"
            self.reason = None
            return [{"type": "finish"}]
        if kind == "sessionReset":
            if self.phase != "switching":
                return []
            reason = self.reason
            self.finished.append(self._record(reason, at))
            self.index += 1
            self._open(at)
            self.phase = "watching"
            self.reason = None
            self.tail = ""
            return [{"type": "checkpointWritten", "reason": reason, "segment": self.index}]
        raise ValueError(f"unknown event type {kind!r}")


# --------------------------------------------------------------------------------------------
# Fixtures
# --------------------------------------------------------------------------------------------

def replay(contract: dict, fixture: dict, engine_class=Engine) -> dict:
    """The decisions, segments and checkpoint count this engine gives for a fixture's events."""
    engine = engine_class(contract, fixture["capabilities"], fixture.get("policy"), at=0.0)
    at = 0.0
    decisions = []
    for step in fixture["steps"]:
        at = step.get("at", at)
        decisions.append(engine.handle(step["event"], at))
    return {"decisions": decisions, "segments": engine.records(at), "checkpoints": len(engine.finished)}


def fixture_problems(contract: dict, fixture: dict, engine_class=Engine) -> List[str]:
    """A fixture against the contract and against the reference engine."""
    out = []
    name = fixture.get("name", "?")
    out += [f"{name}: capabilities: {p}" for p in capability_problems(contract, fixture.get("capabilities"))]
    for key in (fixture.get("policy") or {}):
        if key not in contract["policy"]:
            out.append(f"{name}: policy.{key} is not in the contract")
    last = 0.0
    for number, step in enumerate(fixture.get("steps") or []):
        out += [f"{name} step {number}: {p}" for p in record_problems(contract, "events", step.get("event"))]
        for decision in step.get("decisions") or []:
            out += [f"{name} step {number}: decision: {p}" for p in record_problems(contract, "decisions", decision)]
        if step.get("at", last) < last:
            out.append(f"{name} step {number}: time goes backwards")
        last = step.get("at", last)
    if out:
        return out
    got = replay(contract, fixture, engine_class)
    for number, step in enumerate(fixture["steps"]):
        want = step.get("decisions") or []
        if got["decisions"][number] != want:
            out.append(f"{name} step {number} ({step['event']['type']}): reference decides "
                       f"{json.dumps(got['decisions'][number], sort_keys=True)}, fixture says {json.dumps(want, sort_keys=True)}")
            break
    if got["segments"] != fixture.get("segments"):
        out.append(f"{name}: reference segments {json.dumps(got['segments'], sort_keys=True)} differ from the fixture's")
    if got["checkpoints"] != fixture.get("checkpoints"):
        out.append(f"{name}: reference took {got['checkpoints']} checkpoint(s), fixture says {fixture.get('checkpoints')}")
    return out


def load_fixtures(directory: Path = FIXTURES) -> List[dict]:
    """The turns in `turns.json`."""
    return json.loads((directory / "turns.json").read_text(encoding="utf-8"))["turns"]


def load_support(directory: Path = FIXTURES) -> dict:
    return json.loads((directory / "support.json").read_text(encoding="utf-8"))


class EngineWithoutStaleGuard(Engine):
    """A broken engine for the gate's negative control: a checkpoint the agent wrote and then
    worked past is still read (the bug fixed in 9ecb7594)."""

    def handle(self, event: dict, at: float) -> List[dict]:
        if event["type"] == "toolStarted" and self.phase == "requested" and event["id"] not in self.tools:
            kept = self.tail
            out = super().handle(event, at)
            if self.phase == "requested":
                self.tail = kept
            return out
        return super().handle(event, at)


class EngineThatSwitchesOnAnyBlock(Engine):
    """A broken engine: an incomplete checkpoint replaces the context."""

    def handle(self, event: dict, at: float) -> List[dict]:
        if event["type"] == "turnEnded" and self.phase in ("requested", "repairing"):
            if parse(self.contract, self.tail)["kind"] != "none" and not event.get("backgroundWork"):
                self.pending = None
                self.phase = "switching"
                return [{"type": "switch", "reason": self.reason, "segment": self.index + 1}]
        return super().handle(event, at)
