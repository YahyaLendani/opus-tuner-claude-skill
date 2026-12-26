# Turn the opus-tuner status line on or off in Claude Code's settings.json. A plugin
# cannot bring a status line of its own, so this adds the one entry it needs.
#
#   set-statusline.ps1              turn it on (the same as "on")
#   set-statusline.ps1 off          remove it again
#   set-statusline.ps1 show         say what is set, change nothing
#   set-statusline.ps1 on replace   turn it on in place of another status line
#
# Only that entry is edited, as text: reading and rewriting the file would reorder it,
# and PowerShell 7 would turn date strings into other date strings. The result has to
# parse and hold every other setting unchanged, or nothing is written. The file is
# copied to settings.json.bak-<time> first.

param([Parameter(Position = 0)][string]$Action = 'on', [Parameter(Position = 1)][string]$Option = '')

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_common.ps1')

$path = Join-Path $script:TunerRoot 'settings.json'
$target = (Join-Path $PSScriptRoot 'statusline.ps1') -replace '\\', '/'
$shell = if ($script:OnWindows) { 'powershell -NoProfile -ExecutionPolicy Bypass' } else { 'pwsh -NoProfile' }
$command = "$shell -File `"$target`""
$ours = 'opus-tuner[/\\]+scripts[/\\]+statusline\.ps1'

$do = $Action.Trim().ToLowerInvariant()
if (-not $do) { $do = 'on' }
$replace = ($Option.Trim().ToLowerInvariant() -eq 'replace')
if (@('on', 'off', 'show') -notcontains $do -or ($Option.Trim() -and -not ($replace -and $do -eq 'on'))) {
    "Unknown option '$("$Action $Option".Trim())'. Use: on, off or show."
    exit 1
}

function Stop-Unchanged {
    param([string]$Why)
    "$Why Nothing was changed."
    exit 1
}

# Every setting except the status line, as comparable text.
function Get-OtherSettings {
    param($Settings)
    return ((@($Settings.PSObject.Properties | Where-Object { $_.Name -ne 'statusLine' } | ForEach-Object { $_.Name + '=' + ($_.Value | ConvertTo-Json -Depth 50 -Compress) })) -join "`n")
}

$text = ''
if (Test-Path -LiteralPath $path) { $text = [System.IO.File]::ReadAllText($path) }
if ([string]::IsNullOrWhiteSpace($text)) { $text = "{`n}`n" }
$settings = $null
try { $settings = $text | ConvertFrom-Json } catch { }
if (-not ($settings -is [System.Management.Automation.PSCustomObject])) { Stop-Unchanged "$path is not valid JSON." }

$now = ''
if ($settings.PSObject.Properties['statusLine'] -and $settings.statusLine) { $now = [string]$settings.statusLine.command }
$isOurs = ($now -match $ours)

if ($do -eq 'show') {
    if (-not $now) { 'No status line is set.' }
    elseif ($isOurs) { "The opus-tuner status line is on: $now" }
    else { "Another status line is set: $now" }
    exit 0
}
if ($do -eq 'off') {
    if (-not $now) { 'No status line is set, so there is nothing to turn off.'; exit 0 }
    if (-not $isOurs) { Stop-Unchanged "The status line is not opus-tuner's: $now." }
} else {
    if ($now -ceq $command) { 'The opus-tuner status line is already on.'; exit 0 }
    if ($now -and -not $isOurs -and -not $replace) { Stop-Unchanged "You already have a status line: $now. To use the opus-tuner one instead, run this again with: on replace." }
}

# Where a top-level "statusLine" entry starts and ends in the text. Walks the JSON so
# that the same name inside a string or a nested object cannot be mistaken for it.
function Find-Entry {
    param([string]$Json)
    $depth = 0
    $i = 0
    $start = -1
    while ($i -lt $Json.Length) {
        $c = $Json[$i]
        if ($c -eq '"') {
            $from = $i
            $i++
            while ($Json[$i] -ne '"') { if ($Json[$i] -eq '\') { $i++ }; $i++ }
            if ($depth -eq 1 -and $start -lt 0 -and $Json.Substring($from, $i - $from + 1) -ceq '"statusLine"' -and $Json.Substring($i + 1) -match '^\s*:') { $start = $from }
        } elseif ($c -eq '{' -or $c -eq '[') { $depth++ }
        elseif ($c -eq '}' -or $c -eq ']') {
            $depth--
            if ($depth -eq 0 -and $start -ge 0) { return @($start, $i) }
        } elseif ($c -eq ',' -and $depth -eq 1 -and $start -ge 0) { return @($start, $i) }
        $i++
    }
    return $null
}

$nl = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
$new = $text
$at = Find-Entry $text
if ($at) {
    $before = $text.Substring(0, $at[0]).TrimEnd()
    $after = $text.Substring($at[1])
    if ($after[0] -eq ',') { $after = $after.Substring(1) }
    elseif ($before.EndsWith(',')) { $before = $before.Substring(0, $before.Length - 1); $after = $nl + $after.TrimStart() }
    else { $after = $nl + $after.TrimStart() }
    $new = $before + $after
}
if ($do -eq 'on') {
    $entry = '"statusLine": {' + $nl + '    "type": "command",' + $nl + '    "command": "' + $command.Replace('\', '\\').Replace('"', '\"') + '"' + $nl + '  }'
    $open = $new.IndexOf('{') + 1
    $rest = $new.Substring($open)
    if ($rest.TrimStart().StartsWith('}')) { $rest = $nl + $rest.TrimStart() } else { $entry += ',' }
    if ($rest[0] -ne "`r" -and $rest[0] -ne "`n") { $rest = "$nl  " + $rest.TrimStart() }
    $new = $new.Substring(0, $open) + "$nl  $entry" + $rest
}

$check = $null
try { $check = $new | ConvertFrom-Json } catch { }
$want = if ($do -eq 'on') { $command } else { '' }
$has = if ($check -and $check.PSObject.Properties['statusLine']) { [string]$check.statusLine.command } else { '' }
if (-not $check -or $has -cne $want -or (Get-OtherSettings $check) -cne (Get-OtherSettings $settings)) { Stop-Unchanged "Could not edit $path safely." }

$backup = ''
if (Test-Path -LiteralPath $path) {
    $backup = "$path.bak-$((Get-Date).ToString('yyyyMMdd-HHmmss-fff'))"
    [System.IO.File]::Copy($path, $backup)
}
if (-not (Write-AtomicText $path $new)) { Stop-Unchanged "Could not write $path." }

if ($do -eq 'off') { "The opus-tuner status line is off. Your previous settings are in $backup." }
else {
    'The opus-tuner status line is on. It shows in the terminal, not in the VS Code panel or the Desktop app. Restart Claude Code if it does not appear.'
    if ($backup) { "Your previous settings are in $backup." }
    if ($target -match '/plugins/cache/') { 'This plugin came from the /plugin menu, which gives each version its own folder: run this again after an update.' }
}
exit 0
