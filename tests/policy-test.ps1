# The decision core against what the 0.8.0 hooks did. Every case runs through the real
# hook script, and its output, saved state and log rows are compared with a recording
# made from the 0.8.0 scripts before the rules moved into _policy.ps1.
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests/policy-test.ps1
#   pwsh -NoProfile -File tests/policy-test.ps1
#
# -Record rewrites the fixture from the scripts as they are now. Only do that on
# purpose: it turns the current behaviour into the reference.

param([string]$Interpreter = '', [switch]$Record)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_testlib.ps1')
$script:Interpreter = Get-TestInterpreter $Interpreter
$null = New-TestSandbox 'policy'
# Running the tests from inside Claude Code would otherwise lend them its effort.
$env:CLAUDE_EFFORT = ''
$fixture = Join-Path (Join-Path (Join-Path $PSScriptRoot 'fixtures') 'policy') 'hooks-0.8.0.json'

Write-Host "policy tests  (interpreter: $($script:Interpreter))" -ForegroundColor Cyan

$proj = Join-Path $script:Sandbox 'proj'
New-Item -ItemType Directory -Force -Path $proj | Out-Null

$guard = '{"mode":"guard","hardWrap":true,"blockManualCompact":true}'
$cases = New-Object System.Collections.ArrayList
function Add-Case {
    param([string]$Name, [string]$Hook, [int64]$Ctx, [hashtable]$In = @{}, [hashtable]$State = @{}, [hashtable]$Diag = @{}, [string]$Config = '{}')
    [void]$cases.Add(@{ name = $Name; hook = $Hook; ctx = $Ctx; in = $In; state = $State; diag = $Diag; config = $Config })
}

$long = 'why does the page time out ' + ('for some of the users on large carts ' * 12)
$prompts = [ordered]@{
    plain = 'carry on'; strong = 'fix the race condition'; weak = 'why is this slow'; weaklong = $long
    mech = 'rename this function'; bulk = 'rename all the variables in the codebase'; both = 'refactor and format every file'
}
foreach ($p in $prompts.Keys) {
    foreach ($ctx in @(80000, 120000, 160000, 210000)) { Add-Case "route $p at $ctx" 'route' $ctx @{ prompt = $prompts[$p] } }
}
foreach ($ctx in @(149999, 150000, 174999, 175000, 249999, 250000)) {
    foreach ($tier in @('routine', 'deep')) {
        Add-Case "route boundary $tier $ctx" 'route' $ctx @{ prompt = 'carry on' } @{ tier = $tier }
        Add-Case "stop boundary $tier $ctx" 'stop' $ctx @{ stop_hook_active = $false } @{ tier = $tier }
    }
}
Add-Case 'route plan mode' 'route' 80000 @{ prompt = 'carry on'; permission_mode = 'plan' }
Add-Case 'route two failures' 'route' 80000 @{ prompt = 'carry on' } @{} @{ fails = 2 }
Add-Case 'route one failure and weak' 'route' 80000 @{ prompt = 'why is this slow' } @{} @{ fails = 1 }
Add-Case 'route max' 'route' 80000 @{ prompt = 'fix the race condition' } @{} @{ fails = 2 }
Add-Case 'route max spent' 'route' 80000 @{ prompt = 'fix the race condition' } @{ maxUses = 2 } @{ fails = 2 }
Add-Case 'route max in deep' 'route' 80000 @{ prompt = 'fix the race condition' } @{ tier = 'deep' } @{ fails = 3 }
Add-Case 'route strong in deep' 'route' 80000 @{ prompt = 'fix the race condition' } @{ tier = 'deep' }
Add-Case 'route six files' 'route' 80000 @{ prompt = 'carry on' } @{} @{ files = @('a', 'b', 'c', 'd', 'e', 'f') }
Add-Case 'route three files and weak' 'route' 80000 @{ prompt = 'why is this slow' } @{} @{ files = @('a', 'b', 'c') }
Add-Case 'route after a good low turn' 'route' 120000 @{ prompt = 'carry on' } @{ gear = 'low' }
Add-Case 'route after a failed low turn' 'route' 120000 @{ prompt = 'carry on' } @{ gear = 'low' } @{ lowFailed = $true }
Add-Case 'route ceiling said already' 'route' 260000 @{ prompt = 'carry on' } @{ nudged = @{ routeCeiling = $true } }
Add-Case 'route low then ceiling' 'route' 260000 @{ prompt = 'carry on' } @{ gear = 'low'; nudged = @{ routeCeiling = $true } }
Add-Case 'route ceiling in guard' 'route' 260000 @{ prompt = 'carry on' } @{} @{} $guard
Add-Case 'route no downshift' 'route' 120000 @{ prompt = $prompts['bulk'] } @{} @{} '{"downshift":false}'
Add-Case 'route creative' 'route' 80000 @{ prompt = 'outline chapter three' } @{} @{} '{"profile":"creative"}'
Add-Case 'route empty patterns' 'route' 80000 @{ prompt = 'fix the race condition' } @{} @{} '{"deepPatterns":"","weakDeepPatterns":""}'
Add-Case 'route monitor' 'route' 260000 @{ prompt = 'fix the race condition' } @{} @{} '{"mode":"monitor"}'
Add-Case 'route off' 'route' 260000 @{ prompt = 'fix the race condition' } @{} @{} '{"mode":"off"}'
foreach ($cfg in @('{}', $guard, '{"mode":"monitor"}', '{"mode":"off"}')) {
    foreach ($ctx in @(80000, 110000, 160000, 260000)) { Add-Case "stop $cfg $ctx" 'stop' $ctx @{ stop_hook_active = $false } @{} @{} $cfg }
}
Add-Case 'stop guard already asked' 'stop' 260000 @{ stop_hook_active = $false } @{ nudged = @{ hardWrap = $true } } @{} $guard
Add-Case 'stop guard continuing' 'stop' 260000 @{ stop_hook_active = $true } @{} @{} $guard
Add-Case 'stop soft said already' 'stop' 110000 @{ stop_hook_active = $false } @{ nudged = @{ soft = $true } }
Add-Case 'stop ceiling said already' 'stop' 260000 @{ stop_hook_active = $false } @{ nudged = @{ ceiling = $true } }
Add-Case 'stop escalated flag set' 'stop' 160000 @{ stop_hook_active = $false } @{ nudged = @{ escalated = $true } }
foreach ($cfg in @('{}', $guard, '{"mode":"monitor"}')) {
    foreach ($t in @('manual', 'auto')) { foreach ($ctx in @(0, 80000, 260000)) { Add-Case "compact $t $cfg $ctx" 'pre-compact' $ctx @{ trigger = $t } @{} @{} $cfg } }
}
Add-Case 'compact refused before' 'pre-compact' 80000 @{ trigger = 'manual' } @{ nudged = @{ compact = $true } } @{} $guard
foreach ($limit in @(0, 400, 401)) {
    foreach ($ctx in @(80000, 260000)) {
        $ti = @{ file_path = 'a.ts' }
        if ($limit) { $ti['limit'] = $limit }
        Add-Case "read limit $limit at $ctx" 'pre-tool' $ctx @{ tool_name = 'Read'; tool_input = $ti } @{} @{} $guard
    }
}
Add-Case 'read in assist' 'pre-tool' 260000 @{ tool_name = 'Read'; tool_input = @{ file_path = 'a.ts' } }

$events = @{ 'route' = 'UserPromptSubmit'; 'stop' = 'Stop'; 'pre-compact' = 'PreCompact'; 'pre-tool' = 'PreToolUse' }

# One "path=value" per leaf, sorted: key order and the characters each PowerShell
# escapes in JSON cannot make two equal answers differ.
function Get-Leaves {
    param($Value, [string]$Path = '')
    if ($null -eq $Value -or $Value -is [string] -or $Value -is [ValueType]) { return "$Path=$Value" }
    foreach ($p in $Value.PSObject.Properties) { Get-Leaves $p.Value ($Path + '/' + $p.Name) }
}

function Invoke-Case {
    param($Case, [int]$Index, [string]$Effort = '')
    $sid = 'pt{0:d4}{1}' -f $Index, $Effort
    Set-TestConfig $Case.config
    $path = Join-Path $script:StateDir $sid
    if ($Case.state.Count) {
        $nudged = if ($Case.state['nudged']) { $Case.state['nudged'] } else { @{} }
        $s = @{ tier = 'routine'; gear = 'high'; maxUses = 0 }
        foreach ($k in $Case.state.Keys) { $s[$k] = $Case.state[$k] }
        $s['nudged'] = $nudged
        [System.IO.File]::WriteAllText("$path.json", ($s | ConvertTo-Json -Depth 5), $script:Utf8)
    }
    if ($Case.diag.Count) { [System.IO.File]::WriteAllText("$path.diag.json", ($Case.diag | ConvertTo-Json -Depth 5), $script:Utf8) }
    $payload = @{ session_id = $sid; cwd = $proj; hook_event_name = $events[$Case.hook]; transcript_path = '' }
    if ($Case.ctx) { $payload['transcript_path'] = New-TestTranscript -Project $proj -Sid $sid -Ctx ($Case.ctx - 2) }
    foreach ($k in $Case.in.Keys) { $payload[$k] = $Case.in[$k] }
    if ($Effort) { $payload['effort'] = @{ level = $Effort } }
    $r = Invoke-Hook "$($Case.hook).ps1" $payload

    $out = ''
    if ($r.text) { $out = @(Get-Leaves ($r.text | ConvertFrom-Json) | Sort-Object) -join ' | ' }
    $state = ''
    if (Test-Path -LiteralPath "$path.json") {
        $j = [System.IO.File]::ReadAllText("$path.json") | ConvertFrom-Json
        $set = @($j.nudged.PSObject.Properties | Where-Object { $_.Value } | ForEach-Object { $_.Name } | Sort-Object) -join '+'
        $state = "$($j.tier)/$($j.gear)/$($j.maxUses)/$set"
    }
    $rows = ''
    $log = Join-Path $script:StateDir 'decisions.csv'
    if (Test-Path -LiteralPath $log) {
        $rows = (@(Import-Csv -LiteralPath $log | Where-Object { $_.session -eq $sid.Substring(0, [Math]::Min(8, $sid.Length)) } | ForEach-Object { "$($_.ctx):$($_.tier):$($_.gear):$($_.action)" }) -join ' ')
        [System.IO.File]::Delete($log)
    }
    $lowFailed = ''
    if (Test-Path -LiteralPath "$path.diag.json") { $lowFailed = [string][bool]([System.IO.File]::ReadAllText("$path.diag.json") | ConvertFrom-Json).lowFailed }
    return [ordered]@{ name = $Case.name; code = $r.code; out = $out; state = $state; rows = $rows; lowFailed = $lowFailed }
}

$got = New-Object System.Collections.ArrayList
for ($i = 0; $i -lt $cases.Count; $i++) { [void]$got.Add((Invoke-Case $cases[$i] $i)) }

if ($Record) {
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $fixture) | Out-Null
    [System.IO.File]::WriteAllText($fixture, "[`n  " + (@($got | ForEach-Object { $_ | ConvertTo-Json -Compress }) -join ",`n  ") + "`n]`n", $script:Utf8)
    Write-Host "recorded $($got.Count) cases to $fixture"
    Remove-TestSandbox
    exit 0
}

Write-Section 'the same answers as 0.8.0'
$want = @([System.IO.File]::ReadAllText($fixture) | ConvertFrom-Json)
if ($want.Count -eq 1 -and $want[0] -is [array]) { $want = $want[0] }
Check 'the recording covers every case' ($want.Count -eq $got.Count) "recorded $($want.Count), have $($got.Count)"
for ($i = 0; $i -lt $got.Count; $i++) {
    $w = $want[$i]
    $g = $got[$i]
    $diff = @(foreach ($k in @('name', 'code', 'out', 'state', 'rows', 'lowFailed')) { if ([string]$w.$k -cne [string]$g[$k]) { "$k was [$($w.$k)] now [$($g[$k])]" } })
    Check $g['name'] ($diff.Count -eq 0) ($diff -join '; ')
}

# ---------- the core on its own ----------
. (Join-Path $script:ScriptDir '_common.ps1')
. (Join-Path $script:ScriptDir '_policy.ps1')
Set-TestConfig '{}'
$cfg = Get-TunerConfig

Write-Section 'gears start from the effort the session has'
$low = @{ event = 'prompt'; ctx = 120000; prompt = 'rename all the variables in the codebase' }
$hard = @{ event = 'prompt'; ctx = 80000; prompt = 'fix the race condition' }
$stuck = @{ event = 'prompt'; ctx = 80000; prompt = 'fix the race condition'; fails = 2 }
foreach ($t in @(
    @('low', '', 'xhigh', 'max'), @('medium', 'low', 'xhigh', 'max'), @('high', 'low', 'xhigh', 'max'),
    @('xhigh', 'low', '', 'max'), @('max', 'low', '', ''), @('', 'low', 'xhigh', 'max'), @('ultra', 'low', 'xhigh', 'max')
)) {
    $n = if ($t[0]) { $t[0] } else { 'unreported' }
    $got = @(foreach ($f in @($low, $hard, $stuck)) { $x = $f.Clone(); $x['effort'] = $t[0]; [string](Get-TunerDecision -Facts $x -Config $cfg).gear })
    Check "at $n effort" (($got -join ',') -ceq "$($t[1]),$($t[2]),$($t[3])") ($got -join ',')
}
$x = $stuck.Clone(); $x['effort'] = 'max'
$d = Get-TunerDecision -Facts $x -Config $cfg
Check 'no gear change spends no limit, and the tier still rises' ($null -eq $d.maxUses -and $d.tier -eq 'deep' -and $d.context -notmatch 'gear=') $d.context
$r = Invoke-Case @{ hook = 'route'; ctx = 80000; in = @{ prompt = 'fix the race condition' }; state = @{}; diag = @{}; config = '{}' } 9001 'xhigh'
Check 'the route hook passes the reported effort on' ($r.out -match 'tier=deep' -and $r.out -notmatch 'gear=') $r.out

Write-Section 'the core changes nothing it is given'
$n = @{ soft = $false }
$x = @{ event = 'stop'; ctx = 160000; tier = 'routine'; nudged = $n }
$null = Get-TunerDecision -Facts $x -Config $cfg
Check 'facts are left as they were' ($x['tier'] -eq 'routine' -and $n.Count -eq 1 -and -not $n['soft'])

Write-Section 'resuming after the prompt cache expired'
function Invoke-Resume {
    param([hashtable]$Extra, [string]$Config = '{}', [string]$Sid = 'resume01')
    Set-TestConfig $Config
    $p = @{ session_id = $Sid; cwd = $proj; hook_event_name = 'SessionStart'; source = 'resume'; transcript_path = (New-TestTranscript -Project $proj -Sid $Sid -Ctx 119998) }
    foreach ($k in $Extra.Keys) { $p[$k] = $Extra[$k] }
    $r = Invoke-Hook 'session-start.ps1' $p
    $j = $null
    if ($r.text) { $j = $r.text | ConvertFrom-Json }
    return @{ text = $r.text; msg = [string]$j.systemMessage; context = [bool]($j -and $j.PSObject.Properties['hookSpecificOutput']) }
}
$cold = @{ context_tokens = 210000; prompt_cache_likely_expired = $true; estimated_cache_write_usd = 1.6789 }
$r = Invoke-Resume $cold
Check 'says the cache expired, the size and the estimate' ($r.msg -match 'resuming at 210k' -and $r.msg -match 'has expired' -and $r.msg -match '\$1\.68') $r.text
Check 'does not suggest /wrap, which would pay for the rebuild' ($r.msg -notmatch '/wrap' -and $r.msg -match '/clear') $r.msg
Check 'costs no context' (-not $r.context) $r.text
$r = Invoke-Resume $cold '{"mode":"monitor"}'
Check 'monitor mode states it without advice' ($r.msg -match 'has expired' -and $r.msg -notmatch '/clear') $r.msg
$r = Invoke-Resume @{ context_tokens = 90000; prompt_cache_likely_expired = $true }
Check 'a small conversation is not worth a note' (-not $r.msg) $r.msg
$r = Invoke-Resume @{ prompt_cache_likely_expired = $true }
Check 'without a reported size or estimate the transcript is used' ($r.msg -match 'resuming at 120k' -and $r.msg -notmatch '\$') $r.msg
$r = Invoke-Resume @{ context_tokens = 160000; prompt_cache_likely_expired = $false }
Check 'a warm cache keeps the old note' ($r.msg -match 'resuming at 160k: the next request re-reads it' -and $r.msg -match '/wrap') $r.msg
$h = Get-HandoffFile 'resume02'
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $h) | Out-Null
[System.IO.File]::WriteAllText($h, "---`nsession_id: resume02`nproject: $proj`nstatus: ready`n---`n# Handoff`n", $script:Utf8)
$r = Invoke-Resume $cold '{}' 'resume02'
Check 'a verified handoff is pointed out' ($r.msg -match 'verified handoff: /clear') $r.msg

Write-Section 'cache time on the status line'
$now = [int64]([DateTime]::UtcNow - (New-Object System.DateTime(1970, 1, 1, 0, 0, 0, [System.DateTimeKind]::Utc))).TotalSeconds
Set-TestConfig '{}'
function Get-Line { param($Cache, [int]$Ctx = 150000)
    $p = @{ session_id = 'line01'; context_window = @{ total_input_tokens = $Ctx } }
    if ($Cache) { $p['prompt_cache'] = $Cache }
    return (Invoke-Hook 'statusline.ps1' $p).text
}
$t = Get-Line @{ warm = $true; ttl = '1h'; expires_at = $now + 1800 }
Check 'a warm cache shows when it ends' ($t -match 'cache to \d\d:\d\d') $t
$t = Get-Line @{ warm = $false; ttl = '1h'; expires_at = $now - 60 }
Check 'an expired one says so' ($t -match 'cache expired') $t
$t = Get-Line $null
Check 'nothing is shown when Claude Code sends no cache data' ($t -and $t -notmatch 'cache') $t
$t = Get-Line @{ warm = $true; expires_at = $now + 1800 } 40000
Check 'nor for a small conversation' ($t -and $t -notmatch 'cache') $t

Complete-TestRun 'policy tests'
