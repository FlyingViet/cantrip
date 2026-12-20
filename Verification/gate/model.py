"""What every obligation reports."""

from __future__ import annotations

from dataclasses import dataclass, field
from typing import Optional


@dataclass
class Control:
    """The obligation's negative control: the same check run against a deliberately broken
    implementation, trace or source. `caught` must be True for the obligation to count."""
    description: str
    caught: bool
    detail: str = ""


@dataclass
class Result:
    id: str
    tier: str
    passed: bool
    detail: str
    control: Optional[Control] = None
    counterexample: str = ""
    suite: str = "python"
    # True for a probe of a known, unresolved gap: it is expected to fail and never counts as a pass.
    probe: bool = False
    extra: dict = field(default_factory=dict)

    @property
    def ok(self) -> bool:
        return self.passed and (self.control is None or self.control.caught)

    def to_json(self) -> dict:
        out = {"id": self.id, "tier": self.tier, "passed": self.passed, "ok": self.ok,
               "detail": self.detail, "suite": self.suite}
        if self.control:
            out["control"] = {"description": self.control.description, "caught": self.control.caught,
                              "detail": self.control.detail}
        if self.counterexample:
            out["counterexample"] = self.counterexample
        if self.probe:
            out["probe"] = True
        return out

    @classmethod
    def from_json(cls, raw: dict) -> "Result":
        control = raw.get("control")
        return cls(raw["id"], raw["tier"], bool(raw.get("passed")), raw.get("detail", ""),
                   Control(control["description"], bool(control["caught"]), control.get("detail", "")) if control else None,
                   raw.get("counterexample", ""), raw.get("suite", "python"), bool(raw.get("probe")))
