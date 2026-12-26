# UserPromptSubmit hook: route the prompt to a tier and an effort gear. The rules are in
# _policy.ps1. The tier only ever rises here: this event also fires on subagent reports
# and scheduled tasks, which must not knock a session back down.

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_common.ps1')
. (Join-Path $PSScriptRoot '_policy.ps1')

try {
    $cfg = Get-TunerConfig
    # Everything this hook produces is advice to the model, which monitor leaves out.
    if (@('off', 'monitor') -contains $cfg['mode']) { exit 0 }

    $in = Get-HookInput
    $prompt = [string]$in['prompt']
    if ([string]::IsNullOrWhiteSpace($prompt)) { exit 0 }

    $d = Invoke-TunerDecision ([string]$in['session_id']) @{
        event    = 'prompt'
        ctx      = [int64](Get-ContextInfo -TranscriptPath ([string]$in['transcript_path'])).ctx
        prompt   = $prompt
        planMode = ([string]$in['permission_mode'] -eq 'plan')
        effort   = Get-SessionEffort
    } $cfg
    if ($d -and $d.context) {
        Write-HookJson @{ hookSpecificOutput = @{ hookEventName = 'UserPromptSubmit'; additionalContext = $d.context } }
    }
} catch { }
exit 0
