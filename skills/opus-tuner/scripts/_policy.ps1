# Every tier, gear and interruption decision, in one function. Dot-source it after
# _common.ps1, from the hooks that decide something.
#
# Get-TunerDecision reads no file, clock or environment and changes nothing: the hook
# gathers the facts, and saves and prints what comes back. That is what lets
# tests/policy-test.ps1 check the rules without starting a session.

$script:EffortOrder = @('low', 'medium', 'high', 'xhigh', 'max')

# Whether moving to $Gear changes anything for a session at $Effort. An effort Claude
# Code did not report, or one this version does not know, counts as 'high': the level
# the gears were written against.
function Test-GearHelps {
    param([string]$Gear, [string]$Effort)
    $now = [array]::IndexOf($script:EffortOrder, $Effort)
    if ($now -lt 0) { $now = [array]::IndexOf($script:EffortOrder, 'high') }
    $then = [array]::IndexOf($script:EffortOrder, $Gear)
    if ($Gear -eq 'low') { return ($then -lt $now) }
    return ($then -gt $now)
}

# Facts:    event (prompt, stop, compact, read, resume), ctx, tier, nudged, and per event
#           the ones its section reads. A missing fact reads as empty, zero or false.
# Decision: tier, gear, maxUses ($null leaves it alone), flags to set, clearLowFailed,
#           context (to Claude), message (to the user), reason (a refusal), and
#           rows (tier, gear, action) for the decision log.
function Get-TunerDecision {
    param([hashtable]$Facts, $Config)
    $d = @{
        tier = $null; gear = $null; maxUses = $null; clearLowFailed = $false
        flags = (New-Object System.Collections.ArrayList); rows = (New-Object System.Collections.ArrayList)
        context = ''; message = ''; reason = ''
    }
    $what = [string]$Facts['event']
    $ctx = [int64]$Facts['ctx']
    $monitor = ([string]$Config['mode'] -eq 'monitor')
    $nudged = $Facts['nudged']
    if (-not ($nudged -is [System.Collections.IDictionary])) { $nudged = @{} }
    $tier = if ([string]$Facts['tier'] -eq 'deep') { 'deep' } else { 'routine' }
    $ceiling = Get-Ceiling $Config $tier

    # Grace: a task that is nearly finished should not be cut off at the line. From the
    # routine ceiling to ceiling+grace the tier steps up to deep. This comes before
    # every ceiling test, or the ceiling would win and grace would be unreachable.
    $inGrace = ($tier -eq 'routine' -and $ctx -ge $ceiling -and $ctx -lt ($ceiling + [int64]$Config['graceTokens']))
    $graceEscalated = $false
    if ($inGrace -and ($what -eq 'prompt' -or ($what -eq 'stop' -and -not $monitor -and -not [bool]$nudged['escalated']))) {
        $graceEscalated = $true
        $tier = 'deep'
        $ceiling = Get-Ceiling $Config 'deep'
        $d.tier = 'deep'
    }
    $size = Format-Tokens $ctx
    $limit = Format-Tokens $ceiling

    if ($what -eq 'prompt') {
        $prompt = [string]$Facts['prompt']
        $fails = [int]$Facts['fails']
        $files = [int]$Facts['fileCount']
        $plan = [bool]$Facts['planMode']
        $effort = [string]$Facts['effort']

        # Did the previous low-gear turn go well? A failure during it means low effort
        # may have caused rework. One row per low turn lets session start switch the
        # downshift off when it keeps misfiring (see Update-AutoTune).
        if ([string]$Facts['gear'] -eq 'low') {
            $was = if ([string]$Facts['tier'] -eq 'deep') { 'deep' } else { 'routine' }
            $outcome = if ([bool]$Facts['lowFailed']) { 'low-failed' } else { 'low-ok' }
            [void]$d.rows.Add(@($was, 'low', $outcome))
            $d.gear = 'high'
            $d.clearLowFailed = $true
        }

        # The ceiling wins over any routing. One note per crossing: repeating it would
        # add the same tokens to a context that is already at its largest. Its own flag,
        # because nudged.ceiling belongs to the Stop banner.
        if ($ctx -ge $ceiling) {
            if (-not [bool]$nudged['routeCeiling']) {
                [void]$d.flags.Add('routeCeiling')
                [void]$d.rows.Add(@($tier, 'high', 'ceiling'))
                $d.context = "[tuner] ctx $size is at the $tier ceiling ($limit). If the user wants to continue in a fresh session, prepare and verify a handoff with /wrap, then ask them to run /clear."
                if (Test-Interruption $Config 'hardWrap') { $d.context += ' A one-time Stop prompt will ask for this at the next stop.' }
            }
            return $d
        }

        # Strong words ("race condition") escalate on their own. Weak ones ("why is")
        # also turn up in everyday questions, so they need a second sign of hard work.
        # An empty pattern means no words, never every prompt.
        $strong = ([string]$Config['deepPatterns']) -and ($prompt -match $Config['deepPatterns'])
        $weak = ([string]$Config['weakDeepPatterns']) -and ($prompt -match $Config['weakDeepPatterns'])
        $deepHit = $strong -or ($weak -and ($fails -ge 1 -or $files -ge 3 -or $plan -or $prompt.Length -ge 400))
        $mechanical = ($prompt -match $Config['mechanicalPatterns']) -and -not ($strong -or $weak) -and ($prompt.Length -lt 260)
        $bulk = $prompt -match $Config['bulkPatterns']

        # A session left at routine by mistake can still step up later. One raised by
        # mistake keeps the deep ceiling until it ends.
        $why = ''
        if ($tier -eq 'routine') {
            if ($deepHit) { $why = 'prompt' }
            elseif ($fails -ge 2) { $why = 'repair-loop' }
            elseif ($files -ge 6) { $why = 'breadth' }
            elseif ($plan) { $why = 'plan-mode' }
        }

        # A gear costs one extra request that re-reads the context, so it needs a clear
        # signal, and it has to change the effort the session already runs at.
        $gear = ''
        if ($deepHit -and $fails -ge 2) {
            $spent = ([int]$Facts['maxUses'] -ge [int]$Config['maxTurnsPerSession'])
            $gear = if ($spent) { 'xhigh' } else { 'max' }
        } elseif ($why -and $deepHit) {
            $gear = 'xhigh'
        } elseif ($mechanical -and [bool]$Config['downshift'] -and $ctx -ge [int64]$Config['minCtxForDownshift'] -and
            ($bulk -or $ctx -ge 200000 -or -not [bool]$Config['downshiftRequiresBulk'])) {
            $gear = 'low'
        }
        if ($gear -and -not (Test-GearHelps $gear $effort)) { $gear = '' }
        if ($gear -eq 'max') { $d.maxUses = [int]$Facts['maxUses'] + 1 }

        $notes = New-Object System.Collections.ArrayList
        $deepLimit = Format-Tokens $Config['deepTokens']
        if ($why) {
            $d.tier = 'deep'
            [void]$notes.Add("[tuner] tier=deep ($why), ceiling $deepLimit")
        } elseif ($graceEscalated) {
            [void]$notes.Add("[tuner] tier=deep (grace), ceiling $deepLimit")
        }
        if ($gear) {
            $d.gear = $gear
            [void]$notes.Add("[tuner] gear=$gear - invoke /gear-$gear before acting")
        }
        if ($notes.Count -gt 0) {
            $action = if ($why) { "escalate-$why" } elseif ($graceEscalated) { 'escalate-grace' } else { "gear-$gear" }
            $logTier = if ($d.tier) { $d.tier } else { $tier }
            $logGear = if ($gear) { $gear } else { 'high' }
            [void]$d.rows.Add(@($logTier, $logGear, $action))
            $d.context = $notes -join '. '
        }
        return $d
    }

    if ($what -eq 'stop') {
        $lines = New-Object System.Collections.ArrayList
        if ($graceEscalated) {
            [void]$d.flags.Add('escalated')
            [void]$d.rows.Add(@('deep', 'high', 'escalate-grace'))
            [void]$lines.Add("ctx $size passed the routine ceiling, auto-escalated to deep ($limit) so the task can finish.")
        }
        if ($ctx -ge $ceiling) {
            # Refusing one stop only hands Claude a reason: it is a prompt, not a limit.
            # The ceiling flag stays unset, so the next stop still shows the banner,
            # because pressing /clear is the user's step.
            if ((Test-Interruption $Config 'hardWrap') -and -not [bool]$nudged['hardWrap'] -and -not [bool]$Facts['stopHookActive']) {
                [void]$d.flags.Add('hardWrap')
                [void]$d.rows.Add(@($tier, 'high', 'hard-wrap'))
                $d.reason = "One-time handoff prompt: context is at the $tier ceiling ($size of $limit). This is not a limit, and your next stop will be allowed. " +
                    "If work remains, invoke /wrap, fill and verify the handoff, then ask the user to run /clear. " +
                    "If the work is done, say so."
                return $d
            }
            if (-not [bool]$nudged['ceiling']) {
                [void]$d.flags.Add('ceiling')
                $advice = if ($monitor) { '' } else { ' To continue in a fresh session, run /wrap, then /clear.' }
                [void]$lines.Add("ctx $size reached the $tier ceiling ($limit).$advice")
            }
        } elseif (-not $graceEscalated -and $ctx -ge [int64]([double]$Config['nudgeAt'] * $ceiling) -and -not [bool]$nudged['soft']) {
            [void]$d.flags.Add('soft')
            $advice = if ($monitor) { '' } else { ' To continue in a fresh session later, run /wrap when this unit of work is done.' }
            [void]$lines.Add("ctx $size/$limit ($tier).$advice")
        }
        $d.message = $lines -join ' '
        return $d
    }

    if ($what -eq 'compact') {
        $gear = [string]$Facts['gear']
        if (-not [bool]$Facts['manual'] -or -not (Test-Interruption $Config 'blockManualCompact') -or [bool]$nudged['compact']) {
            $kind = if ([bool]$Facts['manual']) { 'manual' } else { 'auto' }
            [void]$d.rows.Add(@($tier, $gear, "compact-$kind"))
            return $d
        }
        [void]$d.flags.Add('compact')
        [void]$d.rows.Add(@($tier, $gear, 'compact-blocked'))
        $where = if ($ctx -le 0) { '' }
                 elseif ($ctx -lt $ceiling) { "Context is at $size, below the $tier ceiling ($limit)." }
                 else { "Context is at $size, at the $tier ceiling." }
        $d.reason = "One-time prompt from the opus-tuner blockManualCompact setting. $where " +
            "If the user would rather continue in a fresh session, invoke /wrap to prepare and verify a handoff, then ask them to run /clear. " +
            "Otherwise run /compact again: it will not be blocked again this session."
        return $d
    }

    if ($what -eq 'read') {
        $lines = [int]$Facts['readLimit']
        if ($ctx -gt 0 -and $ctx -ge $ceiling -and ($lines -eq 0 -or $lines -gt 400)) {
            $d.reason = "Context is at $size, the $tier ceiling ($limit). Pass offset/limit <= 400 or grep first. If the user wants to continue in a fresh session, prepare a handoff with /wrap and ask them to run /clear."
        }
        return $d
    }

    if ($what -eq 'resume') {
        # The next request re-reads the context, or, once the prompt cache has expired,
        # writes all of it again. /wrap is no help then: running it is that request.
        if ([bool]$Facts['cacheExpired']) {
            if ($ctx -lt [int64]$Config['coldMinTokens']) { return $d }
            $usd = [double]$Facts['cacheWriteUsd']
            $cost = if ($usd -gt 0) { ' (about $' + $usd.ToString('0.00', [System.Globalization.CultureInfo]::InvariantCulture) + ' at API prices, by Claude Code''s estimate)' } else { '' }
            $advice = if ($monitor) { '' }
                      elseif ([bool]$Facts['handoffReady']) { ' This session has a verified handoff: /clear starts fresh and loads it, without that rebuild.' }
                      else { ' If you no longer need this conversation, /clear before your first message avoids that.' }
            $d.message = "resuming at ${size}: the prompt cache has expired, so the next request rebuilds it$cost.$advice"
        } elseif ($ctx -ge (Get-Ceiling $Config 'routine')) {
            $advice = if ($monitor) { '' } else { ' If that work is finished, /wrap then /clear starts a fresh session.' }
            $d.message = "resuming at ${size}: the next request re-reads it.$advice"
        }
    }
    return $d
}

# Runs one decision inside a state update, so that two overlapping hooks cannot both
# see a flag unset. Returns $null when it could not be saved: then nothing may be
# announced, because an interruption that is not on disk could repeat.
function Invoke-TunerDecision {
    param([string]$SessionId, [hashtable]$Facts, $Config)
    $box = @{ decision = $null }
    $saved = Update-State $SessionId {
        param($state)
        foreach ($k in @('tier', 'gear', 'maxUses', 'nudged', 'fails', 'lowFailed')) { $Facts[$k] = $state[$k] }
        $Facts['fileCount'] = 0
        if ($state['files'] -is [System.Collections.IEnumerable] -and -not ($state['files'] -is [string])) { $Facts['fileCount'] = @($state['files']).Count }
        $d = Get-TunerDecision -Facts $Facts -Config $Config
        if ($d.tier) { $state['tier'] = $d.tier }
        if ($d.gear) { $state['gear'] = $d.gear }
        if ($null -ne $d.maxUses) { $state['maxUses'] = $d.maxUses }
        foreach ($f in $d.flags) { $state['nudged'][$f] = $true }
        $box['decision'] = $d
    }
    if (-not $saved) { return $null }
    $d = $box['decision']
    foreach ($row in $d.rows) { Write-Decision $Config $SessionId ([int64]$Facts['ctx']) $row[0] $row[1] $row[2] }
    if ($d.clearLowFailed) { $null = Update-State $SessionId -Diagnostics { param($x) $x['lowFailed'] = $false } }
    return $d
}
