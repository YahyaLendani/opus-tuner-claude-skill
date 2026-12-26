# The gate in hooks/run.sh: which tool events finish without starting PowerShell. The
# rule it has to keep is that a skipped event is one post-tool.ps1 would have done
# nothing with, so every skipped case is also given to the real script.
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests/gate-test.ps1
#   pwsh -NoProfile -File tests/gate-test.ps1

param([string]$Interpreter = '')

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_testlib.ps1')
$script:Interpreter = Get-TestInterpreter $Interpreter
$null = New-TestSandbox 'gate'
. (Join-Path $script:ScriptDir '_common.ps1')

Write-Host "gate tests  (interpreter: $($script:Interpreter))" -ForegroundColor Cyan
$bash = Get-GitBash
Check 'bash found' ([bool]$bash)
if (-not $bash) { Complete-TestRun 'gate tests' }

# A plugin folder whose post-tool.ps1 only reports that it was started, and with what.
$fake = Join-Path $script:Sandbox 'plugin'
$fakeScripts = Join-Path (Join-Path (Join-Path $fake 'skills') 'opus-tuner') 'scripts'
New-Item -ItemType Directory -Force -Path $fakeScripts, (Join-Path $fake 'hooks') | Out-Null
Copy-Item -LiteralPath (Join-Path (Join-Path $script:RepoRoot 'hooks') 'run.sh') -Destination (Join-Path $fake 'hooks')
$stub = '$t = [Console]::In.ReadToEnd().TrimEnd(); [System.IO.File]::WriteAllText($env:GATE_OUT, "$($t.Length)|" + $t.Substring([Math]::Max(0, $t.Length - 20)))'
foreach ($n in @('post-tool', 'route')) { [System.IO.File]::WriteAllText((Join-Path $fakeScripts "$n.ps1"), $stub, $script:Utf8) }
$env:GATE_OUT = Join-Path $script:Sandbox 'started.txt'
$env:CLAUDE_PLUGIN_ROOT = $fake
$run = ((Join-Path (Join-Path $fake 'hooks') 'run.sh') -replace '\\', '/')

# Through a file, so the payload arrives byte for byte in every PowerShell.
function Invoke-Gate {
    param([string]$Json, [string]$Hook = 'post-tool')
    if (Test-Path -LiteralPath $env:GATE_OUT) { [System.IO.File]::Delete($env:GATE_OUT) }
    $file = Join-Path $script:Sandbox 'payload.json'
    [System.IO.File]::WriteAllText($file, $Json, $script:Utf8)
    $eap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $out = & $bash -c "bash '$run' $Hook < '$($file -replace '\\', '/')'" 2>&1 } finally { $ErrorActionPreference = $eap }
    $got = if (Test-Path -LiteralPath $env:GATE_OUT) { [System.IO.File]::ReadAllText($env:GATE_OUT) } else { '' }
    return @{ started = [bool]$got; got = $got; code = $LASTEXITCODE; out = [string]$out }
}

function New-Event {
    param([string]$Tool, $Response = 'ok', [string]$Event = 'PostToolUse', $In = @{ file_path = 'a.ts' }, [string]$Sid = 'gate01')
    return (([ordered]@{ session_id = $Sid; hook_event_name = $Event; tool_name = $Tool; tool_input = $In; tool_response = $Response }) | ConvertTo-Json -Depth 10 -Compress)
}

function Get-StateText {
    return (@(Get-ChildItem -LiteralPath $script:StateDir -File | Where-Object { $_.Name -match '^gate.*\.(json|pending)$' } | Sort-Object Name |
        ForEach-Object { $_.Name + ':' + [System.IO.File]::ReadAllText($_.FullName) }) -join "`n")
}

function Test-Skip {
    param([string]$Name, [string]$Json)
    $g = Invoke-Gate $Json
    Check "skips $Name" (-not $g.started -and $g.code -eq 0 -and -not $g.out) "$($g.got) $($g.out)"
    $before = Get-StateText
    $r = Invoke-Script -Name 'post-tool.ps1' -Stdin $Json
    Check "  and post-tool.ps1 does nothing with it" (-not $r.text -and (Get-StateText) -ceq $before) "$($r.text) $(Get-StateText)"
}

function Test-Start {
    param([string]$Name, [string]$Json)
    $g = Invoke-Gate $Json
    Check "starts PowerShell for $Name" ($g.started -and $g.code -eq 0) $g.out
    Check '  with the whole payload' ($g.got -ceq "$($Json.Length)|$($Json.Substring([Math]::Max(0, $Json.Length - 20)))") $g.got
}

$size = Join-Path $script:StateDir 'gate.size'

Write-Section 'before the hooks have said what matters'
Test-Start 'anything' (New-Event 'Read')
$null = Invoke-Hook 'session-start.ps1' @{ session_id = 'gate00'; cwd = $script:Sandbox; source = 'startup' }
Check 'session start writes the size' ((Test-Path -LiteralPath $size) -and [System.IO.File]::ReadAllText($size).Trim() -eq '23998')

Write-Section 'events with nothing to record'
foreach ($t in @('Read', 'Grep', 'Glob', 'WebFetch', 'mcp__github__get-issue', 'Bash', 'PowerShell')) { Test-Skip $t (New-Event $t) }
Test-Skip 'spaces around the colons' ((New-Event 'Read') -replace '":', '" : ')
Test-Skip 'text that is not ASCII' (New-Event 'Read' ([string][char]0x00E9 + [char]0x4E2D + [char]0xD83D + [char]0xDE00))
Test-Skip 'the keys quoted inside text' (New-Event 'Read' '{"tool_name":"Edit","hook_event_name":"PostToolUseFailure"}')

Write-Section 'events that need the script'
Test-Start 'an edit' (New-Event 'Edit')
Test-Start 'a failure' (New-Event 'Read' 'x' 'PostToolUseFailure')
Test-Start 'an unknown tool' (New-Event 'SomethingNew')
Test-Start 'a key that also appears in the tool''s own data' (New-Event 'mcp__x__y' @{ tool_name = 'Edit' })
Test-Start 'input that is not JSON' 'nonsense'
Test-Start 'a result just big enough for a note' (New-Event 'Read' ('x' * 23998))
Test-Start 'a result over 1 MB' (New-Event 'Bash' ('y' * 1200000))
$g = Invoke-Gate (New-Event 'Read') 'route'
Check 'other hooks are never skipped' $g.started

# At the exact edge both sides have to agree.
$edge = New-Event 'Read' ''
Test-Skip 'the largest payload under the size' (New-Event 'Read' ('x' * (23997 - $edge.Length)))

Write-Section 'a failure waiting to be cleared'
$null = Invoke-Script -Name 'post-tool.ps1' -Stdin (New-Event 'Bash' 'x' 'PostToolUseFailure')
Test-Start 'a success after a failure' (New-Event 'Bash')
Test-Skip 'a read after a failure' (New-Event 'Read')
Test-Skip 'another session' (New-Event 'Bash' 'ok' 'PostToolUse' @{ command = 'ls' } 'gate02')
$null = Invoke-Script -Name 'post-tool.ps1' -Stdin (New-Event 'Bash')
Check 'the success clears the count' ([int](Read-State 'gate01')['fails'] -eq 0)
Test-Skip 'the success after that' (New-Event 'Bash')
$null = Invoke-Script -Name 'post-tool.ps1' -Stdin (New-Event 'Bash' 'x' 'PostToolUseFailure')
$null = Reset-State 'gate01'
Test-Skip 'a success once the session has been reset' (New-Event 'Bash')

Write-Section 'settings'
Set-TestConfig '{"bigOutputTokens":100}'
[System.IO.File]::SetLastWriteTimeUtc($script:ConfigPath, [DateTime]::UtcNow.AddSeconds(5))
Test-Start 'anything after the settings change' (New-Event 'Read')
[System.IO.File]::SetLastWriteTimeUtc($script:ConfigPath, [DateTime]::UtcNow.AddSeconds(-5))
$r = Invoke-Script -Name 'post-tool.ps1' -Stdin (New-Event 'Edit')
Check 'the next run writes the new size' ([System.IO.File]::ReadAllText($size).Trim() -eq '398')
Test-Start 'a result over the new size' (New-Event 'Read' ('x' * 400))
Test-Skip 'a small one' (New-Event 'Read')
Set-TestConfig '{"bigOutputTokens":0}'
$null = Invoke-Script -Name 'post-tool.ps1' -Stdin (New-Event 'Edit')
[System.IO.File]::SetLastWriteTimeUtc($script:ConfigPath, [DateTime]::UtcNow.AddSeconds(-5))
Test-Skip 'a large result when the note is off' (New-Event 'Read' ('x' * 90000))
[System.IO.File]::WriteAllText($size, "junk`n", $script:Utf8)
Test-Start 'anything when the size cannot be read' (New-Event 'Read')

Complete-TestRun 'gate tests'
