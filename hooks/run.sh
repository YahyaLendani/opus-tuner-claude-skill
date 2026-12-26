#!/usr/bin/env bash
# Runs one opus-tuner hook for the plugin install: hooks.json calls
#   bash "${CLAUDE_PLUGIN_ROOT}/hooks/run.sh" <script name without .ps1>
# and this picks the PowerShell the platform has. stdin and stdout pass straight
# through, so the hook script sees the payload and Claude Code sees its output.
#
# Windows always has Windows PowerShell 5.1. macOS and Linux need pwsh 7; set
# OPUS_TUNER_PWSH to its path when it is not on the PATH Claude Code was given.

root="${CLAUDE_PLUGIN_ROOT:-$(dirname "$0")/..}"
script="$root/skills/opus-tuner/scripts/$1.ps1"

# The gate. Most tool events need nothing recorded, and starting PowerShell to find
# that out costs far more than this check. Returns 0 only when post-tool.ps1 would
# certainly do nothing; anything unusual returns 1. What it has read from stdin stays
# in $taken for PowerShell. Has to run in bash 3.2, which macOS still ships.
taken=""
nothing_to_do() {
    local LC_ALL=C home state config size most key value rest event="" tool="" sid=""
    home="${USERPROFILE:-$HOME}"
    config="${CLAUDE_CONFIG_DIR:-$home/.claude}"
    state="${OPUS_TUNER_STATE:-$config/state/tuner}"
    config="${OPUS_TUNER_CONFIG:-$config/tuner.config.json}"

    # Written by the hooks. Missing, or older than the settings: do not guess.
    [ -r "$state/gate.size" ] || return 1
    [ "$config" -nt "$state/gate.size" ] && return 1
    read -r size < "$state/gate.size" || return 1
    case "$size" in ''|*[!0-9]*) return 1 ;; esac
    most=$size
    [ "$size" -eq 0 ] && most=200000

    taken="$(head -c "$most")"
    [ "${#taken}" -lt "$most" ] || return 1

    # A key that appears twice may belong to a tool's own data, so it proves nothing.
    for key in hook_event_name tool_name session_id; do
        value="\"$key\"[[:space:]]*:[[:space:]]*\"([A-Za-z0-9_-]+)\""
        [[ $taken =~ $value ]] || return 1
        value="${BASH_REMATCH[1]}"
        rest="${taken#*\"$key\"}"
        case "$rest" in *"\"$key\""*) return 1 ;; esac
        case "$key" in
            hook_event_name) event="$value" ;;
            tool_name) tool="$value" ;;
            session_id) sid="$value" ;;
        esac
    done

    [ "$event" = "PostToolUse" ] || return 1
    case "$tool" in
        Read|Grep|Glob|WebFetch|mcp__*) return 0 ;;
        # A success here clears a failure count, when there is one.
        Bash|PowerShell) [ ! -e "$state/$sid.pending" ]; return ;;
    esac
    return 1
}
if [ "$1" = "post-tool" ] && nothing_to_do; then exit 0; fi

run() {
    if [ -n "$taken" ]; then
        { printf '%s' "$taken"; cat; } 2>/dev/null | "$@"
        exit
    fi
    exec "$@"
}

# The hook scripts read this to know they came through the plugin.
export OPUS_TUNER_VIA_PLUGIN=1

if [ "$OS" = "Windows_NT" ]; then
    run powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$script"
fi

pwsh_bin="${OPUS_TUNER_PWSH:-}"
if [ -z "$pwsh_bin" ]; then
    pwsh_bin="$(command -v pwsh 2>/dev/null)"
fi
if [ -z "$pwsh_bin" ]; then
    # An app started from the Dock or a launcher may not get the shell's PATH.
    for p in /opt/homebrew/bin/pwsh /usr/local/bin/pwsh /usr/bin/pwsh /snap/bin/pwsh "$HOME/.dotnet/tools/pwsh"; do
        if [ -x "$p" ]; then pwsh_bin="$p"; break; fi
    done
fi
if [ -n "$pwsh_bin" ] && [ -x "$pwsh_bin" ]; then
    run "$pwsh_bin" -NoProfile -File "$script"
fi

# No pwsh: fail open, so a missing interpreter never blocks Claude Code, and say
# so once per session rather than on every prompt.
if [ "$1" = "session-start" ]; then
    printf '%s\n' '{"systemMessage":"opus-tuner is installed but cannot run: it needs PowerShell 7 (pwsh) on macOS and Linux. Install it (brew install --cask powershell, or see https://aka.ms/install-powershell), then restart Claude Code. If pwsh is installed outside PATH, set OPUS_TUNER_PWSH to its full path."}'
fi
exit 0
