#!/usr/bin/env bash
set -euo pipefail

# Runs TLC model checking over Specs/tla/*.tla and negative-control broken variants
# in Specs/tla/broken/*Broken.tla using OpenJDK (/usr/bin/java), caches tla2tools.jar
# outside git (~/.cache/Cantrip/tools/tla2tools.jar), and exports TLC-verified Mermaid
# statecharts + counterexample verification metadata into Specs/tla/charts/.

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
JAVA_BIN="${JAVA_BIN:-/usr/bin/java}"
TOOLS_DIR="${CANTRIP_TOOLS_CACHE:-$HOME/.cache/Cantrip/tools}"
TLA_JAR="${TLA2TOOLS_JAR:-$TOOLS_DIR/tla2tools.jar}"
TLC_WORKERS="${TLC_WORKERS:-4}"
SPECS_DIR="$REPO_ROOT/Specs/tla"
BROKEN_DIR="$SPECS_DIR/broken"
CHARTS_DIR="$SPECS_DIR/charts"

if [ ! -x "$JAVA_BIN" ]; then
    JAVA_BIN="$(command -v java || true)"
fi
if [ -z "$JAVA_BIN" ] || [ ! -x "$JAVA_BIN" ]; then
    echo "error: Java runtime not found (expected /usr/bin/java or java in PATH)" >&2
    exit 1
fi

mkdir -p "$TOOLS_DIR" "$CHARTS_DIR"
if [ ! -s "$TLA_JAR" ]; then
    echo "Fetching tla2tools.jar into $TLA_JAR (cached outside git)..."
    curl -fsSL -L "https://github.com/tlaplus/tlaplus/releases/latest/download/tla2tools.jar" -o "$TLA_JAR.tmp"
    mv "$TLA_JAR.tmp" "$TLA_JAR"
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

SPECS=(
    "DuplexVoiceLifecycle"
    "ChildTabMergeRollout"
    "BackendFailoverLifecycle"
    "SSEResyncReplay"
    "InputPromptDelivery"
    "MCPRelayIdentity"
)

# Negative-control broken specs: "<SpecName>:<ExpectedViolatedInvariant>"
BROKEN_SPECS=(
    "BackendFailoverLifecycleBroken:NoSilentEmptySuccess"
    "SSEResyncReplayBroken:NoLostOrDuplicatedEvents"
    "InputPromptDeliveryBroken:PendingPromptVisibleOrRefreshArmed"
    "MCPRelayIdentityBroken:EveryLegitimateSpawnAccepted"
)

SUMMARY_JSON="$CHARTS_DIR/tlc-summary.json"
python3 -c 'import json; print(json.dumps({"specs": [], "negativeControls": []}, indent=2))' > "$TMP_DIR/summary.json"

for SPEC in "${SPECS[@]}"; do
    TLA_FILE="$SPECS_DIR/$SPEC.tla"
    CFG_FILE="$SPECS_DIR/$SPEC.cfg"
    DOT_FILE="$TMP_DIR/$SPEC.dot"
    LOG_FILE="$TMP_DIR/$SPEC.log"
    META_DIR="$TMP_DIR/meta-$SPEC"
    OUT_MMD="$CHARTS_DIR/$SPEC.mmd"

    echo "=== TLC checking $SPEC ==="
    if ! "$JAVA_BIN" -XX:+UseParallelGC -Xmx1024m -cp "$TLA_JAR" tlc2.TLC \
        -workers "$TLC_WORKERS" -cleanup -metadir "$META_DIR" \
        -config "$CFG_FILE" \
        -dump dot,actionlabels "$DOT_FILE" \
        "$TLA_FILE" > "$LOG_FILE" 2>&1; then
        cat "$LOG_FILE"
        echo "TLC FAILED for $SPEC" >&2
        exit 1
    fi

    GENERATED="$(grep -Eo '[0-9]+ states generated' "$LOG_FILE" | tail -n 1 | awk '{print $1}')"
    DISTINCT="$(grep -Eo '[0-9]+ distinct states found' "$LOG_FILE" | tail -n 1 | awk '{print $1}')"
    DEPTH="$(grep -Eo 'depth of the complete state graph search is [0-9]+' "$LOG_FILE" | tail -n 1 | awk '{print $NF}')"
    GENERATED="${GENERATED:-0}"
    DISTINCT="${DISTINCT:-0}"
    DEPTH="${DEPTH:-0}"

    if ! grep -q "Model checking completed. No error has been found." "$LOG_FILE"; then
        cat "$LOG_FILE"
        echo "TLC did not confirm zero errors for $SPEC" >&2
        exit 1
    fi

    echo "  PASS: $DISTINCT distinct states ($GENERATED generated, depth $DEPTH, 0 invariant violations)"

    PYTHONDONTWRITEBYTECODE=1 python3 "$REPO_ROOT/Scripts/export_tla_statechart.py" \
        --dot "$DOT_FILE" \
        --spec "$SPEC" \
        --out "$OUT_MMD" \
        --distinct "$DISTINCT" \
        --generated "$GENERATED" \
        --depth "$DEPTH"

    PYTHONDONTWRITEBYTECODE=1 python3 - "$TMP_DIR/summary.json" "$SPEC" "$GENERATED" "$DISTINCT" "$DEPTH" "Specs/tla/charts/$SPEC.mmd" <<'PY'
import json, sys
p, spec, gen, dist, depth, chart = sys.argv[1:7]
data = json.load(open(p))
data["specs"].append({
    "spec": spec,
    "statesGenerated": int(gen),
    "distinctStates": int(dist),
    "searchDepth": int(depth),
    "invariantViolations": 0,
    "chart": chart,
})
json.dump(data, open(p, "w"), indent=2)
PY
done

for ENTRY in "${BROKEN_SPECS[@]}"; do
    BSPEC="${ENTRY%%:*}"
    EXPECTED_INV="${ENTRY##*:}"
    TLA_FILE="$BROKEN_DIR/$BSPEC.tla"
    CFG_FILE="$BROKEN_DIR/$BSPEC.cfg"
    LOG_FILE="$TMP_DIR/$BSPEC.log"
    META_DIR="$TMP_DIR/meta-$BSPEC"

    echo "=== TLC negative control $BSPEC (expecting $EXPECTED_INV violation) ==="
    if "$JAVA_BIN" -XX:+UseParallelGC -Xmx512m -cp "$TLA_JAR" tlc2.TLC \
        -workers 1 -cleanup -metadir "$META_DIR" \
        -config "$CFG_FILE" \
        "$TLA_FILE" > "$LOG_FILE" 2>&1; then
        cat "$LOG_FILE"
        echo "TLC NEGATIVE CONTROL FAILED: $BSPEC unexpectedly passed without counterexample!" >&2
        exit 1
    fi

    VIOLATED_LINE="$(grep -E 'Error: Invariant [A-Za-z0-9_]+ is violated\.' "$LOG_FILE" | head -n 1 || true)"
    if [ -z "$VIOLATED_LINE" ]; then
        cat "$LOG_FILE"
        echo "TLC NEGATIVE CONTROL FAILED: $BSPEC failed without an invariant counterexample!" >&2
        exit 1
    fi
    ACTUAL_INV="$(echo "$VIOLATED_LINE" | awk '{print $3}')"
    if [ "$ACTUAL_INV" != "$EXPECTED_INV" ]; then
        cat "$LOG_FILE"
        echo "TLC NEGATIVE CONTROL MISMATCH for $BSPEC: expected $EXPECTED_INV, got $ACTUAL_INV" >&2
        exit 1
    fi
    TRACE_STATES="$(grep -c '^State [0-9][0-9]*:' "$LOG_FILE" || true)"
    echo "  CAUGHT: $BSPEC rejected with counterexample ($TRACE_STATES-state trace violating $ACTUAL_INV)"

    PYTHONDONTWRITEBYTECODE=1 python3 - "$TMP_DIR/summary.json" "$BSPEC" "$EXPECTED_INV" "$TRACE_STATES" <<'PY'
import json, sys
p, bspec, inv, trace_len = sys.argv[1:5]
data = json.load(open(p))
data["negativeControls"].append({
    "spec": bspec,
    "expectedInvariant": inv,
    "violatedInvariant": inv,
    "counterexampleFound": True,
    "counterexampleStates": int(trace_len),
})
json.dump(data, open(p, "w"), indent=2)
PY
done

mv "$TMP_DIR/summary.json" "$SUMMARY_JSON"
echo "Formal verification complete. Summary: $SUMMARY_JSON"
