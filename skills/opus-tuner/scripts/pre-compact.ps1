# PreCompact hook: make compaction visible, and optionally ask once before one.
#
# Two jobs:
#   1. Record every compaction in the decision log. PreCompact discards
#      systemMessage, so a log row is the only way "how often did it happen"
#      can be answered later (stats.ps1 counts them).
#   2. In guard mode with blockManualCompact on, refuse the first *manual*
#      /compact per session, once, so the user can choose a handoff instead.
#
# Automatic compaction is never blocked. If it was triggered to recover from a
# context-limit error the API already returned, blocking it surfaces that error
# and fails the request - a worse outcome than the compaction itself.

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_common.ps1')
. (Join-Path $PSScriptRoot '_policy.ps1')

try {
    $cfg = Get-TunerConfig
    if ($cfg['mode'] -eq 'off') { exit 0 }

    $in = Get-HookInput
    $sid = [string]$in['session_id']
    $facts = @{
        event  = 'compact'
        ctx    = [int64](Get-ContextInfo -TranscriptPath ([string]$in['transcript_path'])).ctx
        manual = ([string]$in['trigger'] -eq 'manual')
    }
    $state = Read-State $sid
    foreach ($k in @('tier', 'gear', 'nudged')) { $facts[$k] = $state[$k] }

    # Only a refusal has a flag to save. Everything else is one log row, which must not
    # depend on getting the state lock.
    $d = Get-TunerDecision -Facts $facts -Config $cfg
    if ($d.reason) { $d = Invoke-TunerDecision $sid $facts $cfg }
    elseif ($d.rows.Count) { Write-Decision $cfg $sid $facts['ctx'] $d.rows[0][0] $d.rows[0][1] $d.rows[0][2] }

    # Not saved means the flag is not on disk: blocking now could repeat.
    if (-not $d) { Write-Decision $cfg $sid $facts['ctx'] $facts['tier'] $facts['gear'] 'compact-manual' }
    elseif ($d.reason) { Write-HookJson @{ decision = 'block'; reason = $d.reason } }
} catch { }
exit 0
