#!/bin/sh
# Cantrip installer — run from a cloned repo:  ./install.sh [--update-rc] [--cli-only]
# User-local only (never uses sudo). Idempotent and non-clobbering.
set -eu

CLI_ONLY=0
UPDATE_RC=0
for arg in "$@"; do
    case "$arg" in
        --cli-only) CLI_ONLY=1 ;;
        --update-rc) UPDATE_RC=1 ;;
        -h|--help)
            echo "Usage: ./install.sh [--update-rc] [--cli-only]"
            echo "  --update-rc  Safely append an idempotent PATH block to ~/.zshrc (off by default)."
            echo "  --cli-only   Install only the ~/.local/bin/cantrip CLI symlink (skip app build/launch)."
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 2
            ;;
    esac
done

if [ "$(id -u)" -eq 0 ]; then
    echo "Refusing to run install.sh as root or via sudo; Cantrip installs user-locally." >&2
    exit 1
fi

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname "$0")" && pwd -P)"
cd "$SCRIPT_DIR"

bold() { printf "\033[1m%s\033[0m\n" "$1"; }
fail() { printf "install.sh error: %s\n" "$1" >&2; exit 1; }

owner_uid() {
    if stat -f '%u' "$1" >/dev/null 2>&1; then
        stat -f '%u' "$1"
    else
        stat -c '%u' "$1"
    fi
}

perm_mode() {
    if stat -f '%Lp' "$1" >/dev/null 2>&1; then
        stat -f '%Lp' "$1"
    else
        stat -c '%a' "$1"
    fi
}

ensure_safe_dir() {
    target="$1"
    expected_uid="$(id -u)"
    if [ -L "$target" ]; then
        fail "Refusing to use symlinked directory: $target"
    fi
    if [ -e "$target" ]; then
        if [ ! -d "$target" ]; then
            fail "Expected directory but found non-directory: $target"
        fi
    else
        mkdir -m 0755 "$target" || fail "Could not create directory: $target"
    fi
    actual_uid="$(owner_uid "$target")"
    if [ "$actual_uid" != "$expected_uid" ]; then
        fail "Directory $target is owned by uid $actual_uid, expected $expected_uid."
    fi
    mode="$(perm_mode "$target")"
    case "$mode" in
        *2|*3|*6|*7)
            fail "Refusing to install into group/world-writable directory $target (mode $mode)."
            ;;
    esac
    # Reject group-writable bit as well (middle octal digit in 2,3,6,7).
    case "$mode" in
        ?[2367]?|??[2367]?)
            fail "Refusing to install into group-writable directory $target (mode $mode)."
            ;;
    esac
}

resolve_canonical_path() {
    target="$1"
    base_dir="$2"
    case "$target" in
        /*) full="$target" ;;
        *) full="$base_dir/$target" ;;
    esac
    parent="$(dirname "$full")"
    name="$(basename "$full")"
    if [ ! -d "$parent" ]; then
        return 1
    fi
    canon_parent="$(CDPATH= cd -- "$parent" && pwd -P)" || return 1
    if [ -L "$canon_parent/$name" ]; then
        # Follow one symlink hop when resolving nested links safely without external realpath dependency.
        next="$(readlink "$canon_parent/$name" || true)"
        [ -n "$next" ] || return 1
        case "$next" in
            /*) next_full="$next" ;;
            *) next_full="$canon_parent/$next" ;;
        esac
        next_parent="$(dirname "$next_full")"
        next_name="$(basename "$next_full")"
        [ -d "$next_parent" ] || return 1
        canon_next_parent="$(CDPATH= cd -- "$next_parent" && pwd -P)" || return 1
        printf '%s/%s\n' "$canon_next_parent" "$next_name"
        return 0
    fi
    printf '%s/%s\n' "$canon_parent" "$name"
}

install_cli_symlink() {
    src="$SCRIPT_DIR/Scripts/cantrip"
    [ -f "$src" ] || fail "CLI script not found at $src"
    [ ! -L "$src" ] || fail "Refusing to symlink from symlinked source script: $src"
    [ -x "$src" ] || chmod 0755 "$src"

    [ -n "${HOME:-}" ] || fail "HOME is not set."
    [ ! -L "$HOME" ] || fail "Refusing to install under symlinked HOME: $HOME"
    ensure_safe_dir "$HOME/.local"
    ensure_safe_dir "$HOME/.local/bin"

    dest="$HOME/.local/bin/cantrip"
    if [ -e "$dest" ] || [ -L "$dest" ]; then
        if [ -L "$dest" ]; then
            existing_target="$(readlink "$dest" || true)"
            resolved_existing="$(resolve_canonical_path "$existing_target" "$HOME/.local/bin" 2>/dev/null || true)"
            if [ -z "$resolved_existing" ] || [ "$resolved_existing" != "$src" ]; then
                fail "Refusing to clobber existing symlink $dest -> $existing_target (does not resolve to $src). Move or remove it manually first."
            fi
        else
            fail "Refusing to clobber existing non-symlink file at $dest. Move or remove it manually first."
        fi
    fi

    stage_dir="$(mktemp -d "$HOME/.local/bin/.cantrip.stage.XXXXXX")" || fail "Could not create staging directory"
    trap 'rm -rf "$stage_dir"' EXIT # also after an interruption
    tmp_link="$stage_dir/cantrip"
    if ! ln -s "$src" "$tmp_link"; then
        rmdir "$stage_dir" 2>/dev/null || true
        fail "Could not stage symlink at $tmp_link"
    fi
    if ! mv -f "$tmp_link" "$dest"; then
        rm -f "$tmp_link"
        rmdir "$stage_dir" 2>/dev/null || true
        fail "Could not atomically replace $dest"
    fi
    rmdir "$stage_dir" 2>/dev/null || true
    echo "Installed the \`cantrip\` CLI at $dest (pipe anything: cat log | cantrip \"why?\")."
}

update_zshrc_safely() {
    zshrc="$HOME/.zshrc"
    expected_uid="$(id -u)"
    if [ -L "$zshrc" ]; then
        fail "Refusing to edit symlinked $zshrc"
    fi
    if [ -e "$zshrc" ]; then
        [ -f "$zshrc" ] || fail "Refusing to edit non-regular file $zshrc"
        actual_uid="$(owner_uid "$zshrc")"
        [ "$actual_uid" = "$expected_uid" ] || fail "$zshrc is owned by uid $actual_uid, expected $expected_uid."
    fi
    marker="# >>> cantrip cli >>>"
    if [ -f "$zshrc" ] && grep -Fq "$marker" "$zshrc"; then
        return 0
    fi
    umask 077
    tmp_rc="$(mktemp "$HOME/.zshrc.cantrip.XXXXXX")" || fail "Could not create temp file for $zshrc"
    if [ -f "$zshrc" ]; then
        cp -p "$zshrc" "$tmp_rc" || { rm -f "$tmp_rc"; fail "Could not stage $zshrc copy"; }
    fi
    {
        printf '\n%s\n' "$marker"
        printf 'case ":$PATH:" in\n'
        printf '  *":$HOME/.local/bin:"*) ;;\n'
        printf '  *) export PATH="$HOME/.local/bin:$PATH" ;;\n'
        printf 'esac\n'
        printf '# <<< cantrip cli <<<\n'
    } >> "$tmp_rc"
    mv -f "$tmp_rc" "$zshrc" || { rm -f "$tmp_rc"; fail "Could not atomically update $zshrc"; }
    echo "Updated $zshrc with an idempotent PATH block for \$HOME/.local/bin."
}

if [ "$CLI_ONLY" -eq 0 ]; then
    bold "✦ Installing Cantrip"

    # 1. Xcode Command Line Tools (provides swift, git, codesign)
    if ! xcode-select -p > /dev/null 2>&1; then
        bold "Xcode Command Line Tools are required. Launching installer…"
        xcode-select --install || true
        echo "Re-run ./install.sh after the tools finish installing."
        exit 1
    fi
    command -v swift > /dev/null || { echo "swift not found — install Xcode CLT first"; exit 1; }

    # 2. Optional AI backends — report, don't block.
    echo ""
    bold "Checking AI backends (need at least one):"
    if command -v claude > /dev/null 2>&1; then
        echo "  ✓ Claude Code CLI found"
    else
        echo "  ✗ Claude Code CLI not found → npm install -g @anthropic-ai/claude-code"
        echo "    (then run \`claude\` once to log in) — https://code.claude.com"
    fi
    if command -v copilot > /dev/null 2>&1; then
        echo "  ✓ GitHub Copilot CLI found"
    else
        echo "  ✗ Copilot CLI not found → npm install -g @github/copilot (optional)"
    fi
    if command -v codex > /dev/null 2>&1; then
        echo "  ✓ OpenAI Codex CLI found"
    else
        echo "  ✗ Codex CLI not found → npm install -g @openai/codex (optional)"
    fi
    echo "  · Local models: any OpenAI-compatible server works (configure in-app)"

    # 3. Build: creates the signing cert (one password dialog possible),
    #    renders the icon, compiles, signs, bundles.
    # 3a. The verification gate: `make app` builds only sources it has passed (Verification/README.md).
    #     It reuses the stamp when the sources are unchanged; otherwise it runs TLC (needs Java),
    #     the Swift suites (need Xcode's XCTest) and `make check`. An emergency override is logged.
    echo ""
    if [ -n "${CANTRIP_VERIFY_OVERRIDE:-}" ]; then
        bold "Skipping verification (CANTRIP_VERIFY_OVERRIDE is set; the reason is logged)…"
    else
        bold "Verifying…"
        python3 Scripts/verify-gate || fail "the verification gate did not pass, so nothing was built or installed (see above). Emergency only: CANTRIP_VERIFY_OVERRIDE=\"why\" ./install.sh, which is logged."
    fi

    echo ""
    bold "Building…"
    make app
fi

# 4. Hardened user-local CLI symlink (never clobbers unrelated files, rejects symlinked parents).
install_cli_symlink

if [ "$UPDATE_RC" -eq 1 ]; then
    update_zshrc_safely
else
    case ":${PATH:-}:" in
        *":$HOME/.local/bin:"*) ;;
        *)
            echo "Add \$HOME/.local/bin to your shell PATH (or re-run with --update-rc):"
            echo '  export PATH="$HOME/.local/bin:$PATH"'
            ;;
    esac
fi

if [ -f "$HOME/.zshrc" ] && [ ! -L "$HOME/.zshrc" ] && grep -qs "alias cantrip=" "$HOME/.zshrc"; then
    echo "NOTE: you have an old 'alias cantrip=' in ~/.zshrc that will shadow the CLI."
fi

if [ "$CLI_ONLY" -eq 0 ]; then
    # 5. Launch.
    open Cantrip.app

    echo ""
    bold "✦ Done. Press ⌥Space."
    echo ""
    echo "First-run notes:"
    echo "  • macOS will ask for permissions as features are used (mic, speech,"
    echo "    location, calendar). Screen Recording must be enabled manually in"
    echo "    System Settings → Privacy & Security, then relaunch."
    echo "  • Open the gear in the panel to pick your backend & model, and to"
    echo "    enable 'Act on my behalf' if you want it to run tasks for you."
    echo "  • Tick 'Launch at login' in the gear so it's always available."
fi
