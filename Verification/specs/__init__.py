"""Executable forms of the TLA+ protocol specs in Specs/tla/.

Each module mirrors one spec's Init / Next / invariants as plain Python so recorded
implementation traces can be replayed step by step. `engine.explore` enumerates the same
bounded state space TLC does; the gate requires both to report the same number of distinct
states, which ties this executable form to the model-checked one.
"""
