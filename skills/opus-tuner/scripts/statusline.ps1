# Status line: live context, tier, effort, and rate-limit windows.
# Runs on every assistant message, so it does no transcript parsing: the status
# line JSON already carries context_window, effort, and rate_limits.

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_common.ps1')

$esc = [char]27
$dim = "$esc[2m"; $grn = "$esc[32m"; $yel = "$esc[33m"; $red = "$esc[31m"; $cyn = "$esc[36m"; $rst = "$esc[0m"

try {
    $in = Get-HookInput
    if (-not ($in -is [System.Collections.IDictionary]) -or $in.Count -eq 0) { Write-Output 'tuner: no input'; exit 0 }

    $cfg = Get-TunerConfig
    $state = Read-State ([string]$in['session_id'])
    $tier = [string]$state['tier']
    if ($tier -ne 'deep') { $tier = 'routine' }
    $ceiling = Get-Ceiling $cfg $tier

    $model = 'opus'
    if ($in['model'] -is [System.Collections.IDictionary] -and $in['model']['display_name']) {
        $model = [string]$in['model']['display_name']
    }

    $ctx = [int64]0
    if ($in['context_window'] -is [System.Collections.IDictionary]) {
        $t = $in['context_window']['total_input_tokens']
        if ($t) { $ctx = [int64]$t }
    }

    $effort = ''
    if ($in['effort'] -is [System.Collections.IDictionary] -and $in['effort']['level']) {
        $effort = [string]$in['effort']['level']
    }

    $pct = 0
    if ($ceiling -gt 0) { $pct = [Math]::Min(100, [int][Math]::Round(100.0 * $ctx / $ceiling)) }

    $bar = ''
    $width = 10
    $filled = [int][Math]::Floor($pct * $width / 100)
    if ($filled -gt $width) { $filled = $width }
    $bar = ('#' * $filled) + ('.' * ($width - $filled))

    $color = $grn
    if ($pct -ge 90) { $color = $red } elseif ($pct -ge 70) { $color = $yel }

    $parts = New-Object System.Collections.ArrayList
    [void]$parts.Add("$cyn$model$rst")
    if ($effort) { [void]$parts.Add("$dim$effort$rst") }
    [void]$parts.Add("$color[$bar]$rst $(Format-Tokens $ctx)/$(Format-Tokens $ceiling) $pct%")
    [void]$parts.Add("$dim$tier$rst")
    # Dev is the default and stays off the line; any other profile is shown, so
    # a forgotten creative switch is visible in a code session.
    if ([string]$cfg['profile'] -ne 'dev') { [void]$parts.Add("$yel$($cfg['profile'])$rst") }

    # How long the prompt cache has left. After that the next request writes the whole
    # context again. Claude Code re-runs the status line when the time comes.
    $pc = $in['prompt_cache']
    if ($pc -is [System.Collections.IDictionary] -and $pc['expires_at'] -and $ctx -ge [int64]$cfg['coldMinTokens']) {
        $epoch = New-Object System.DateTime(1970, 1, 1, 0, 0, 0, [System.DateTimeKind]::Utc)
        $left = [double]$pc['expires_at'] - ([DateTime]::UtcNow - $epoch).TotalSeconds
        if ($left -le 0) {
            [void]$parts.Add("${yel}cache expired$rst")
        } else {
            $at = $epoch.AddSeconds([double]$pc['expires_at']).ToLocalTime().ToString('HH:mm', [System.Globalization.CultureInfo]::InvariantCulture)
            [void]$parts.Add("${dim}cache to $at$rst")
        }
    }

    if ($in['rate_limits'] -is [System.Collections.IDictionary]) {
        $rl = $in['rate_limits']
        if ($rl['five_hour'] -is [System.Collections.IDictionary] -and $null -ne $rl['five_hour']['used_percentage']) {
            [void]$parts.Add(("5h {0:0}%" -f [double]$rl['five_hour']['used_percentage']))
        }
        if ($rl['seven_day'] -is [System.Collections.IDictionary] -and $null -ne $rl['seven_day']['used_percentage']) {
            [void]$parts.Add(("7d {0:0}%" -f [double]$rl['seven_day']['used_percentage']))
        }
    }

    Write-Output ($parts -join " $dim|$rst ")

    # Monitor shows the numbers without suggesting anything.
    $monitor = ([string]$cfg['mode'] -eq 'monitor')
    if ($pct -ge 100) {
        $advice = if ($monitor) { '' } else { ' To continue in a fresh session: /wrap, then /clear' }
        Write-Output "$red-> ceiling reached.$advice$rst"
    } elseif ($pct -ge 70 -and -not $monitor) {
        Write-Output "$yel-> to continue in a fresh session later: /wrap when this unit is done$rst"
    }
} catch { }
exit 0
