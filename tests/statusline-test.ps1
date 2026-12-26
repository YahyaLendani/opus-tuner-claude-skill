# /opus-tuner:statusline edits the user's own settings.json, so what matters most is
# what it leaves alone.
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests/statusline-test.ps1
#   pwsh -NoProfile -File tests/statusline-test.ps1

param([string]$Interpreter = '')

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_testlib.ps1')
$script:Interpreter = Get-TestInterpreter $Interpreter
$null = New-TestSandbox 'status line'
Write-Host "statusline tests  (interpreter: $($script:Interpreter))" -ForegroundColor Cyan

$file = Join-Path $script:ClaudeDir 'settings.json'
function Set-Settings {
    param([string]$Text)
    Get-ChildItem -LiteralPath $script:ClaudeDir -Filter 'settings.json*' | Remove-Item -Force
    if ($Text) { [System.IO.File]::WriteAllText($file, $Text, $script:Utf8) }
}
function Get-Settings { if (Test-Path -LiteralPath $file) { return [System.IO.File]::ReadAllText($file) } return '' }
function Get-Command2 { return [string]((Get-Settings) | ConvertFrom-Json).statusLine.command }
function Invoke-Set { param([string[]]$Arguments = @()) return (Invoke-Script 'set-statusline.ps1' $Arguments) }
function Get-Backups { return @(Get-ChildItem -LiteralPath $script:ClaudeDir -Filter 'settings.json.bak-*') }

Write-Section 'on'
Set-Settings ''
$r = Invoke-Set
Check 'works without a settings.json' ($r.code -eq 0 -and (Get-Command2) -match 'opus-tuner/scripts/statusline\.ps1"$') $r.text
Check 'the path uses forward slashes, which Git Bash needs' ((Get-Command2) -notmatch '\\') (Get-Command2)
$m = [regex]::Match((Get-Command2), '"([^"]+)"')
Check 'and names a script that exists' (Test-Path -LiteralPath $m.Groups[1].Value) $m.Groups[1].Value
$was = Get-Settings
$r = Invoke-Set @('on')
Check 'a second time changes nothing' ($r.code -eq 0 -and $r.text -match 'already on' -and (Get-Settings) -ceq $was -and (Get-Backups).Count -eq 0) $r.text

$samples = [ordered]@{
    'an empty object'       = '{}'
    'several settings'      = "{`n  `"model`": `"opus`",`n  `"env`": { `"A`": `"1`" }`n}`n"
    'one line'              = '{"model":"opus","permissions":{"allow":["Bash(ls:*)"]}}'
    'Windows line endings'  = "{`r`n  `"model`": `"opus`"`r`n}`r`n"
    'the name elsewhere'    = '{"env":{"statusLine":"x"},"note":"\"statusLine\": {} , }","list":[{"statusLine":1}]}'
    'values a rewrite harms' = '{"when":"2026-01-02T03:04:05Z","none":[],"one":["a"],"deep":{"a":{"b":{"c":{"d":{"e":1}}}}},"s":"<&>\u00e9"}'
}
foreach ($n in $samples.Keys) {
    Set-Settings $samples[$n]
    $r = Invoke-Set @('on')
    $inner = $samples[$n].Trim().TrimStart('{').TrimEnd('}').Trim()
    Check "keeps every character of $n" ($r.code -eq 0 -and (Get-Command2) -and (Get-Settings).Contains($inner)) "$($r.text) $(Get-Settings)"
    Check '  and leaves a backup of the original' ((Get-Backups).Count -eq 1 -and [System.IO.File]::ReadAllText((Get-Backups)[0].FullName) -ceq $samples[$n])
    $r = Invoke-Set @('off')
    $left = (Get-Settings) | ConvertFrom-Json
    Check '  and off takes only the status line out' ($r.code -eq 0 -and -not $left.PSObject.Properties['statusLine'] -and (Get-Settings).Contains($inner)) (Get-Settings)
}

Write-Section 'an entry between others'
foreach ($t in @('{"a":1,"statusLine":{"type":"command","command":"X"},"b":2}', '{"statusLine":{"type":"command","command":"X"},"b":2}', '{"a":1,"statusLine":{"type":"command","command":"X"}}', '{"statusLine":{"type":"command","command":"X"}}')) {
    $old = $t.Replace('X', 'powershell -File \"C:/old/skills/opus-tuner/scripts/statusline.ps1\"')
    Set-Settings $old
    $r = Invoke-Set @('on')
    $j = (Get-Settings) | ConvertFrom-Json
    Check 'an old opus-tuner path is updated' ($r.code -eq 0 -and (Get-Command2) -notmatch 'C:/old' -and [string]$j.a -eq [string]($old | ConvertFrom-Json).a -and [string]$j.b -eq [string]($old | ConvertFrom-Json).b) (Get-Settings)
    Set-Settings $old
    $r = Invoke-Set @('off')
    Check '  or removed' ($r.code -eq 0 -and -not ((Get-Settings) | ConvertFrom-Json).PSObject.Properties['statusLine']) (Get-Settings)
}

Write-Section 'a status line of your own'
$mine = '{"statusLine":{"type":"command","command":"echo mine"},"b":2}'
Set-Settings $mine
$r = Invoke-Set @('on')
Check 'is not replaced' ($r.code -eq 1 -and (Get-Settings) -ceq $mine -and $r.text -match 'on replace') $r.text
$r = Invoke-Set @('off')
Check 'nor removed' ($r.code -eq 1 -and (Get-Settings) -ceq $mine) $r.text
$r = Invoke-Set @('show')
Check 'show names it' ($r.code -eq 0 -and $r.text -match 'echo mine' -and (Get-Settings) -ceq $mine) $r.text
$r = Invoke-Set @('on', 'replace')
Check 'unless you say so, and then it is backed up' ($r.code -eq 0 -and (Get-Command2) -match 'opus-tuner' -and [System.IO.File]::ReadAllText((Get-Backups)[0].FullName) -ceq $mine) $r.text

Write-Section 'refusals'
foreach ($bad in @('{"a":1,', '[1]', 'nonsense')) {
    Set-Settings $bad
    $r = Invoke-Set
    Check "leaves broken settings alone: $bad" ($r.code -eq 1 -and (Get-Settings) -ceq $bad -and (Get-Backups).Count -eq 0) $r.text
}
Set-Settings '{}'
foreach ($a in @(@('maybe'), @('off', 'replace'), @('on', 'now'))) {
    $r = Invoke-Set $a
    Check "does not guess at '$($a -join ' ')'" ($r.code -eq 1 -and (Get-Settings) -ceq '{}') $r.text
}

Complete-TestRun 'statusline tests'
