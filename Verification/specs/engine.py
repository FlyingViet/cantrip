"""Tiny explicit-state engine shared by the executable specs.

A spec is an object with:
  name          TLA+ module name it mirrors
  init()        -> dict (the single initial state)
  next(state)   -> iterable of (action_label, next_state)
  invariants    -> dict name -> predicate(state)
States are flat dicts whose values are hashable (str, int, bool, tuple, frozenset).
"""

from __future__ import annotations

from collections import deque
from typing import Any, Dict, Iterable, List, Optional, Tuple

State = Dict[str, Any]


def freeze(state: State) -> Tuple:
    return tuple(sorted(state.items(), key=lambda kv: kv[0]))


def canonical(value: Any) -> Any:
    """JSON-decoded value -> the hashable form the specs use (lists become tuples)."""
    if isinstance(value, list):
        return tuple(canonical(v) for v in value)
    if isinstance(value, dict):
        if set(value.keys()) == {"set"}:
            return frozenset(canonical(v) for v in value["set"])
        return tuple(sorted((k, canonical(v)) for k, v in value.items()))
    return value


def canonical_state(raw: Dict[str, Any]) -> State:
    return {k: canonical(v) for k, v in raw.items()}


def to_json(value: Any) -> Any:
    """The inverse of `canonical`: a spec value in the JSON form traces are recorded in."""
    if isinstance(value, frozenset):
        return {"set": sorted(to_json(v) for v in value)}
    if isinstance(value, tuple):
        if value and all(isinstance(v, tuple) and len(v) == 2 and isinstance(v[0], str) for v in value):
            return {k: to_json(v) for k, v in value}
        return [to_json(v) for v in value]
    return value


def state_to_json(state: State, ghost=()) -> Dict[str, Any]:
    return {k: to_json(v) for k, v in state.items() if k not in ghost}


def violated(spec, state: State) -> Optional[str]:
    for name, predicate in spec.invariants.items():
        if not predicate(state):
            return name
    return None


def explore(spec, max_states: int = 2_000_000) -> Dict[str, Any]:
    """Breadth-first search of every reachable state, like TLC's default mode.

    Returns distinct/generated counts, the search depth (TLC counts the initial state as depth
    1) and, if an invariant fails, the invariant's name with the shortest trace to it.
    """
    init = spec.init()
    seen = {freeze(init): None}
    queue = deque([(init, 1)])
    # A spec may say that states sharing a key have the same successors (`successor_key`); one
    # state per key is expanded, the first BFS reaches, so counts and depth stay exact.
    key_of = getattr(spec, "successor_key", None)
    expanded = set()
    generated = 1
    depth = 1
    bad = violated(spec, init)
    if bad:
        return {"distinct": 1, "generated": 1, "depth": 1, "violation": bad, "trace": [init]}
    while queue:
        state, level = queue.popleft()
        depth = max(depth, level)
        if key_of is not None:
            group = key_of(state)
            if group in expanded:
                continue
            expanded.add(group)
        for label, nxt in spec.next(state):
            generated += 1
            key = freeze(nxt)
            if key in seen:
                continue
            seen[key] = (freeze(state), label)
            bad = violated(spec, nxt)
            if bad:
                trace = [dict(key)]
                cursor = seen[key]
                while cursor is not None:
                    trace.append(dict(cursor[0]))
                    cursor = seen[cursor[0]]
                trace.reverse()
                return {"distinct": len(seen), "generated": generated, "depth": level + 1,
                        "violation": bad, "trace": trace}
            if len(seen) > max_states:
                raise RuntimeError(f"{spec.name}: more than {max_states} states; bound the model")
            queue.append((nxt, level + 1))
    return {"distinct": len(seen), "generated": generated, "depth": depth, "violation": None, "trace": []}


def check_trace(spec, trace: Dict[str, Any]) -> Optional[Dict[str, Any]]:
    """Replays a recorded trace through the spec. Returns None when every step is one the spec
    allows, else a description of the first forbidden step.

    Trace shape: {"init": state, "steps": [{"action": label, "state": post_state}, ...],
    "ghost": [names]}. Ghost variables are the spec's own bookkeeping, which an implementation
    cannot record: they are left out of the comparison and carried forward from the spec.
    A step whose state equals the previous one is a stutter and always allowed.
    """
    ghost = set(trace.get("ghost", []))

    def seen(state: State) -> Tuple:
        return freeze({k: v for k, v in state.items() if k not in ghost})

    current = spec.init()
    recorded = canonical_state(trace["init"])
    if seen(current) != seen(recorded):
        return {"step": 0, "action": "Init", "reason": "initial state is not the spec's Init",
                "diff": _diff(current, recorded, ghost)}
    bad = violated(spec, current)
    if bad:
        return {"step": 0, "action": "Init", "reason": f"invariant {bad} violated"}
    for index, step in enumerate(trace["steps"], start=1):
        post = canonical_state(step["state"])
        label = step.get("action", "")
        if seen(post) == seen(current):
            continue
        successors = list(spec.next(current))
        matches = [(a, s) for a, s in successors if seen(s) == seen(post)]
        if not matches:
            same_action = [_diff(s, post, ghost) for a, s in successors if _base(a) == _base(label)]
            return {"step": index, "action": label,
                    "reason": "the spec has no transition from the previous state to this one",
                    "diff": min(same_action, key=len) if same_action else {},
                    "enabled": sorted({_base(a) for a, _ in successors})}
        labelled = [(a, s) for a, s in matches if _base(a) == _base(label)]
        if label and not labelled:
            return {"step": index, "action": label,
                    "reason": f"this state change is allowed only as {sorted({_base(a) for a, _ in matches})}"}
        nxt = (labelled or matches)[0][1]
        bad = violated(spec, nxt)
        if bad:
            return {"step": index, "action": label, "reason": f"invariant {bad} violated"}
        current = nxt
    return None


def _base(label: str) -> str:
    return label.split("(", 1)[0]


def _diff(expected: State, actual: State, ghost=()) -> Dict[str, Any]:
    out = {}
    for key in sorted((set(expected) | set(actual)) - set(ghost)):
        if expected.get(key) != actual.get(key):
            out[key] = {"spec": _plain(expected.get(key)), "trace": _plain(actual.get(key))}
    return out


def _plain(value: Any) -> Any:
    if isinstance(value, frozenset):
        return sorted(_plain(v) for v in value)
    if isinstance(value, tuple):
        return [_plain(v) for v in value]
    return value
