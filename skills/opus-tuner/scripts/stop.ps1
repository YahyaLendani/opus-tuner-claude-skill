# Stop hook: the zero-token banner at 70% and at the ceiling, and in guard mode with
# hardWrap an optional one-time handoff prompt. The rules are in _policy.ps1.
#
# The prompt is not a limit. `decision: "block"` refuses one stop and hands the model a
# reason; nothing stops work between stops, or after this one. `stop_hook_active` covers
# the continuation Claude Code starts and a saved flag covers everything else, so a model
# that ignores the reason can still finish. Never loop a user's session.

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_common.ps1')
. (Join-Path $PSScriptRoot '_policy.ps1')

try {
    $cfg = Get-TunerConfig
    if ($cfg['mode'] -eq 'off') { exit 0 }

    $in = Get-HookInput
    $ctx = [int64](Get-ContextInfo -TranscriptPath ([string]$in['transcript_path'])).ctx
    if ($ctx -le 0) { exit 0 }

    $d = Invoke-TunerDecision ([string]$in['session_id']) @{ event = 'stop'; ctx = $ctx; stopHookActive = [bool]$in['stop_hook_active'] } $cfg
    if (-not $d) { exit 0 }
    if ($d.reason) {
        Write-HookJson @{ decision = 'block'; reason = $d.reason }
    } elseif ($d.message) {
        Write-HookJson @{ systemMessage = $d.message }
    }
} catch { }
exit 0
