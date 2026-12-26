# SessionStart hook: reset the tier, warn about things the user cannot see, and
# re-seed from the handoff brief on /clear (or on a fresh startup, which is how
# the VS Code panel often begins a new conversation). A fresh session has no
# cache to invalidate, which is why this is the right moment to change model or
# effort - never mid-session.
#
# Everything it reports goes out as one JSON object: two writes to stdout would
# not parse. systemMessage is free (it never enters the model's context), so the
# warnings cost nothing; only the brief is additionalContext.

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_common.ps1')

try {
    $cfg = Get-TunerConfig
    if ($cfg['mode'] -eq 'off') { exit 0 }
    # Monitor reports to the user and adds nothing to the model's context.
    $monitor = ([string]$cfg['mode'] -eq 'monitor')

    $in = Get-HookInput
    $sid = [string]$in['session_id']
    $cwd = [string]$in['cwd']
    $source = [string]$in['source']

    # A resume keeps the tier it had: dropping a 300k deep session back to the
    # routine ceiling would instantly ask it to wrap. Everything else is a slate.
    # A compaction is the same session with a smaller context: the tier and the
    # counters reset, but the once-per-session limits (the manual /compact
    # refusal and the gear-max ration) must not re-arm, or they stop being
    # once per session.
    if ($source -eq 'compact') {
        $null = Reset-State $sid -KeepLimits
    } elseif ($source -ne 'resume' -and $source -ne 'fork') {
        $null = Reset-State $sid
    }

    Save-GateSize $cfg

    $msgs = New-Object System.Collections.ArrayList

    # A typo in tuner.config.json is invisible otherwise: Get-TunerConfig fails
    # open by design, so every knob would silently run on its default.
    $issue = Get-TunerConfigIssue
    if ($issue) { [void]$msgs.Add($issue) }
    if ($cfg.ContainsKey('profileInvalid')) {
        [void]$msgs.Add("tuner.config.json names an unknown profile '$($cfg['profileInvalid'])', so the dev profile is active. Known: dev, creative.")
    }
    if ($cfg.ContainsKey('modeInvalid')) {
        [void]$msgs.Add("tuner.config.json names an unknown mode '$($cfg['modeInvalid'])', so assist is active. Known: off, monitor, assist, guard.")
    }

    # Once a week, on a fresh start, summarise what the tuner itself did and
    # how much context its gear switches re-read. Each switch re-reads the whole
    # context once, so that figure comes from the logged context size. Whether
    # the effort change was worth it takes a measurement this summary cannot make.
    # The summary rides on systemMessage, so it costs no model tokens.
    if ($source -eq 'startup') {
        $digest = Get-WeeklyDigest $cfg
        if ($digest) { [void]$msgs.Add($digest) }
    }

    # Automatic tuning, safe direction only: switch the low gear off when the
    # log shows it keeps causing failures. Checked on fresh starts and /clear.
    if (-not $monitor -and ($source -eq 'startup' -or $source -eq 'clear')) {
        $tuned = Update-AutoTune $cfg
        if ($tuned) { [void]$msgs.Add($tuned) }
    }

    # Say what resuming a large conversation means before the first request pays for
    # it. Claude Code 2.1.251 and later report the size and whether the prompt cache has
    # expired; the transcript gives the size on older versions. Costs no model tokens.
    if ($source -eq 'resume' -or $source -eq 'fork') {
        # Loaded here because no other kind of start decides anything.
        . (Join-Path $PSScriptRoot '_policy.ps1')
        $info = Get-ContextInfo -TranscriptPath ([string]$in['transcript_path'])
        $size = [int64]$info.ctx
        if ($in['context_tokens']) { $size = [int64]$in['context_tokens'] }
        $ready = $false
        if (-not [string]::IsNullOrWhiteSpace($sid)) {
            $h = Read-Handoff (Get-HandoffPath $sid)
            $ready = ($h -and $h['status'] -eq 'ready' -and $h['session_id'] -ceq $sid -and (Get-HandoffAgeHours $h['path']) -le 24)
        }
        $d = Get-TunerDecision -Config $cfg -Facts @{
            event = 'resume'; ctx = $size; handoffReady = $ready
            cacheExpired = ($in['prompt_cache_likely_expired'] -eq $true)
            cacheWriteUsd = [double]$in['estimated_cache_write_usd']
        }
        if ($d.message) { [void]$msgs.Add($d.message) }
    }

    # A resumed session is alive again, so its handoff is no longer up for grabs.
    if (($source -eq 'resume' -or $source -eq 'fork') -and -not [string]::IsNullOrWhiteSpace($sid)) {
        Remove-HandoffMarkers $sid
    }
    if ($source -eq 'startup') { Remove-OldTunerFiles }

    # Which handoff this start may load. /clear takes the one its own session
    # claimed on the way out, when no other /clear is pending. In the VS Code panel
    # and the Desktop app a new conversation often starts as 'startup' instead, so
    # there the only candidate qualifies once the session that wrote it has ended,
    # again when no other /clear is pending. Anything less certain is announced,
    # never injected: the handoff may belong to another session still running in
    # this project.
    $body = ''
    if (($source -eq 'clear' -or $source -eq 'startup') -and -not [string]::IsNullOrWhiteSpace($cwd)) {
        $waiting = Get-WaitingHandoffs $cwd
        $picked = $null
        $ambiguous = $false
        if ($monitor) {
            # Announced below like any other handoff this start may not load.
        } else {
            $resolved = if ($source -eq 'clear') { Resolve-ClearStart $cwd } else { Resolve-StartupStart $cwd $waiting }
            $picked = $resolved['picked']
            $ambiguous = $resolved['ambiguous']
        }

        if ($picked) {
            $received = Receive-Handoff $picked
            if ($received) {
                $body = "Resuming from a handoff brief. It is the working state; continue from its Next step and do not re-explore what it already records.`n`n$(Get-HandoffInjection $received)"
            }
            $waiting = @($waiting | Where-Object { $_['path'] -ne $picked['path'] })
        }

        $paths = @($waiting | ForEach-Object { $_['path'] })
        if ($paths.Count -gt 0) {
            $why = if ($monitor) { 'monitor mode does not load one automatically' }
                   elseif ($ambiguous -and $source -eq 'clear') { 'several sessions in this project were cleared at once, so none was loaded' }
                   elseif ($ambiguous) { 'a session in this project was cleared with no handoff and this may be its start, so none was loaded' }
                   else { 'only the session that wrote a handoff may load it automatically' }
            [void]$msgs.Add("$($paths.Count) handoff(s) wait for this project; $why. If one is yours, ask Claude to read it: $($paths -join ', ')")
        }

        # A shared file from an older version has no owner, so it is only reported.
        $legacy = Join-Path (Join-Path $cwd '.claude') 'handoff.md'
        if (Test-Path -LiteralPath $legacy) {
            [void]$msgs.Add("An older opus-tuner left $legacy. It is shared by every session in the project, so it is no longer loaded automatically. Ask Claude to read it if it is yours, then delete it.")
        }
    }

    # The profile note is the one standing instruction a profile adds. A resumed
    # or forked session already carries it, and compaction may have summarised
    # it away, so it goes in on every source except those two.
    $context = New-Object System.Collections.ArrayList
    $note = [string]$cfg['profileNote']
    if ($note -and -not $monitor -and $source -ne 'resume' -and $source -ne 'fork') { [void]$context.Add($note) }

    # install.ps1 writes the token-discipline rules into CLAUDE.md. A plugin cannot
    # touch CLAUDE.md, so the plugin install adds them here, on the same sources as
    # the profile note, unless CLAUDE.md already carries the installer's block.
    if ($env:OPUS_TUNER_VIA_PLUGIN -and -not $monitor -and $source -ne 'resume' -and $source -ne 'fork') {
        $claudeMd = Join-Path $script:TunerRoot 'CLAUDE.md'
        $hasBlock = $false
        try { $hasBlock = ([System.IO.File]::ReadAllText($claudeMd)).Contains('<!-- opus-tuner:begin -->') } catch { }
        if (-not $hasBlock) {
            [void]$context.Add((@(
                '# token discipline (opus-tuner)'
                '- Batch independent tool calls in one message; every turn re-reads all context.'
                '- Grep before Read; bound reads with offset/limit.'
                '- A `[tuner] gear=X` line means invoke the `opus-tuner:gear-X` skill first.'
                '- Send breadth (locating code, many files, suites) to a subagent; keep judgement local.'
                '- When the user wants to continue in a fresh session, prepare and verify a handoff with the `opus-tuner:wrap` skill, then ask them to run `/clear`.'
                '- Never trade verification for tokens.'
            ) -join "`n"))
        }
    }
    if ($body) { [void]$context.Add($body) }

    $out = @{}
    if ($msgs.Count -gt 0) { $out['systemMessage'] = ($msgs -join ' ') }
    if ($context.Count -gt 0) {
        $out['hookSpecificOutput'] = @{ hookEventName = 'SessionStart'; additionalContext = ($context -join "`n`n") }
    }
    if ($out.Count -gt 0) { Write-HookJson $out }
} catch { }
exit 0
