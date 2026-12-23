"""Cantrip's cumulative verification gate (driver: Scripts/verify-gate, docs: Verification/README.md)."""

SCHEMA = 1
TIERS = ("MODEL CHECKED", "TRACE CONFORMANCE", "DIFFERENTIAL", "REPLAY FIXTURE", "SOURCE CONTRACT")
# Existing checks the gate folds in or governs itself with; never an entry's only coverage.
SUPPORT_TIERS = ("EXISTING SUITE", "RECORDED SUITE", "GOVERNANCE")
