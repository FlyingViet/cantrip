"""Reference for model-scoped usage limits (`BackendLimitTracker.refusalScope`, `modelScope`,
`BackendFallback.next`, `applyReadings`). Written from the documented rules (docs/backends.md,
"Per-model limits"), not translated from the Swift.

- A refusal that names its model limits only that model's quota: Claude by family (Fable and
  Mythos are one), Antigravity by model group, Codex and Copilot by the run's model when the
  refusal names it and no account-wide window. Anything else limits the whole backend.
- A backup on the same backend comes first when only the run's model is blocked.
- A usage read lifts a limit only when the window shows at least 5% unused.
"""

from __future__ import annotations

from typing import List, Optional

from reference.limit_phrases import MODEL_WORDS, named_model

CLAUDE_FAMILIES = ("fable", "opus", "sonnet", "haiku")
ROOM_NEEDED = 5.0


def model_scope(backend: str, model: str) -> Optional[str]:
    slug = model.lower()
    if backend == "Claude Code":
        return next((f for f in CLAUDE_FAMILIES if f in slug), None)
    if backend == "Antigravity":
        if slug.startswith("claude") or slug.startswith("gpt"):
            return "claude-gpt"
        return "argon" if "argon" in slug else "gemini"
    if backend in ("Codex", "Copilot", "Copilot Remote"):
        # One shared quota; a refusal that names the model limits that model alone.
        slug = slug.strip()
        return "model:" + slug if slug else None
    return None


def refusal_scope(backend: str, model: str, message: str, window: bool) -> Optional[str]:
    named = named_model(message)
    named = named.lower() if named else None
    per_model = backend in ("Codex", "Copilot", "Copilot Remote")
    if named is None and per_model and model and model.lower() in message.lower():
        named = model.lower()
    if named is None:
        return None
    if backend == "Claude Code":
        if "mythos" in named:
            return "fable"
        return next((f for f in CLAUDE_FAMILIES if f in named), None)
    if backend == "Antigravity":
        if not any(word in named for word in MODEL_WORDS):
            return None
        return model_scope(backend, named.replace(" ", "-"))
    if per_model:
        if window or not model:
            return None
        if model.lower() in named or named.replace(" ", "-") in model.lower():
            return model_scope(backend, model)
    return None


def scope_rule(row: dict) -> Optional[str]:
    return refusal_scope(row["backend"], row["model"], row["message"], row["window"])


def whole_backend_rule(row: dict) -> Optional[str]:
    """Deliberately broken: the rule before 2026-12-21, where no refusal named a Fable scope."""
    return None


def expected_blocked(row: dict, rule=scope_rule) -> List[bool]:
    scope = rule(row)
    return [scope is None or model_scope(row["backend"], probe) == scope for probe in row["probes"]]


def expected_next(row: dict, rule=scope_rule) -> str:
    scope = rule(row)
    chain = [("Antigravity", "gemini-4-neon-xhigh"), ("Claude Code", "claude-opus-5-5")]

    def blocked(backend: str, model: str) -> bool:
        return backend == row["backend"] and (scope is None or model_scope(backend, model) == scope)

    usable = [entry for entry in chain if not blocked(*entry)]
    if scope is not None and blocked(row["backend"], row["model"]):
        usable = [e for e in usable if e[0] == row["backend"]] + [e for e in usable if e[0] != row["backend"]]
    return f"{usable[0][0]}|{usable[0][1]}" if usable else ""


def read_lifts(refused: bool, room: float) -> bool:
    return room > 0 and room >= ROOM_NEEDED


def read_lifts_before_fix(refused: bool, room: float) -> bool:
    """Deliberately broken: a reading's own limit lifted on any window not called used up."""
    return room > 0 if not refused else room >= ROOM_NEEDED
