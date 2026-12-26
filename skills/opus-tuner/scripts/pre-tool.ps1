# PreToolUse hook (Read): in guard mode, refuse bulk reads once the tier ceiling
# is reached. A burst of full-file reads is what pushes a session past the ceiling
# between two of the model's decisions. Registered only by install.ps1 -Enforce;
# in every other mode this script exits immediately.

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_common.ps1')
. (Join-Path $PSScriptRoot '_policy.ps1')

try {
    $cfg = Get-TunerConfig
    if ($cfg['mode'] -ne 'guard') { exit 0 }

    $in = Get-HookInput
    if ([string]$in['tool_name'] -ne 'Read') { exit 0 }

    $ti = $in['tool_input']
    $limit = 0
    if ($ti -is [System.Collections.IDictionary] -and $ti['limit']) { $limit = [int]$ti['limit'] }

    $d = Get-TunerDecision -Config $cfg -Facts @{
        event     = 'read'
        ctx       = [int64](Get-ContextInfo -TranscriptPath ([string]$in['transcript_path'])).ctx
        tier      = (Read-State ([string]$in['session_id']))['tier']
        readLimit = $limit
    }
    if ($d.reason) {
        Write-HookJson @{ hookSpecificOutput = @{
            hookEventName            = 'PreToolUse'
            permissionDecision       = 'deny'
            permissionDecisionReason = $d.reason
        } }
    }
} catch { }
exit 0
