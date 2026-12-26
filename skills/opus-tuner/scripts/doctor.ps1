# Install health check. Answers "why is nothing firing?" without making the user
# read the settings file by hand.
#
#   powershell -NoProfile -File doctor.ps1
#   powershell -NoProfile -File doctor.ps1 -Json
#   powershell -NoProfile -File doctor.ps1 -Root C:\temp\sandbox
#   powershell -NoProfile -File doctor.ps1 -Replay
#   powershell -NoProfile -File doctor.ps1 -SkillsOnly
#
# Exit code 0 means everything it checks is healthy, 1 means something needs
# attention. It is read-only apart from a probe file in the state directory, and
# it never touches a transcript.
#
# -Replay goes one step further than registration: it executes each registered
# command exactly as written, in a throwaway config dir, and asserts exit 0 and
# empty-or-valid-JSON output. Registration plus a script that parses is not the
# same as a hook that runs: a quoting error in the command string, or a shell
# that cannot find the interpreter, fails only at invocation time.
#
# -SkillsOnly checks the skills, config and scripts without requiring hooks. It
# is implied automatically when settings.json registers no opus-tuner hooks, so
# a copy that is deliberately advisory (a vendored skills-only install) reports
# healthy instead of failing six wiring checks it never asked for.
#
# Run from a vendored copy (<root>/skills/opus-tuner/scripts) it checks that
# copy, not the user-wide ~/.claude. The installed copy derives ~/.claude, so
# the default is unchanged there. -Root and CLAUDE_CONFIG_DIR still win.

param(
    [switch]$Json,
    # Check a different config dir than the one in use.
    [string]$Root = '',
    # Execute the registered commands, not just check that they exist.
    [switch]$Replay,
    # Do not require or validate hook registration.
    [switch]$SkillsOnly
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_common.ps1')

# The version lives next to the skill, so the installed copy can answer "which
# build is this?" without the repo. SECURITY.md asks reporters for it, and until
# this file existed there was nothing to ask.
$script:TunerVersion = 'unknown'
$versionFile = Join-Path (Split-Path -Parent $PSScriptRoot) 'VERSION'
if (Test-Path -LiteralPath $versionFile) {
    $raw = (Get-Content -LiteralPath $versionFile -Raw).Trim()
    if ($raw) { $script:TunerVersion = $raw }
}

# Installed as a plugin, this runs from <plugin root>/skills/opus-tuner/scripts in
# Claude Code's plugin cache. The hooks then come from <plugin root>/hooks/hooks.json
# and the skills from <plugin root>/skills, while config and state stay in the
# config dir as usual, so the vendored derivation below must not apply.
$pluginRoot = ''
if (-not $Root) {
    $candidate = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
    if ($candidate -and (Test-Path -LiteralPath (Join-Path (Join-Path $candidate '.claude-plugin') 'plugin.json'))) {
        $pluginRoot = $candidate
    }
}

if ($Root) {
    $script:TunerRoot = $Root
    $script:TunerState = Join-Path (Join-Path $Root 'state') 'tuner'
    $script:TunerConfig = Join-Path $Root 'tuner.config.json'
} elseif (-not $env:CLAUDE_CONFIG_DIR -and -not $pluginRoot) {
    # A vendored copy lives at <root>/skills/opus-tuner/scripts, so the tree the
    # doctor belongs to is three levels up. The installed copy derives ~/.claude,
    # which is what _common.ps1 already chose, so this is a no-op there.
    $derivedRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
    if ($derivedRoot -and $derivedRoot -ne $script:TunerRoot -and
        (Test-Path -LiteralPath (Join-Path (Join-Path $derivedRoot 'skills') 'opus-tuner'))) {
        $script:TunerRoot = $derivedRoot
        if (-not $env:OPUS_TUNER_STATE) { $script:TunerState = Join-Path (Join-Path $derivedRoot 'state') 'tuner' }
        if (-not $env:OPUS_TUNER_CONFIG) { $script:TunerConfig = Join-Path $derivedRoot 'tuner.config.json' }
    }
}

$settingsPath = Join-Path $script:TunerRoot 'settings.json'
$skillsDir = if ($pluginRoot) { Join-Path $pluginRoot 'skills' } else { Join-Path $script:TunerRoot 'skills' }
$checks = New-Object System.Collections.ArrayList
$fail = 0

function Add-Check {
    param([string]$Name, [bool]$Ok, [string]$Detail = '')
    [void]$script:checks.Add([pscustomobject]@{ check = $Name; ok = $Ok; detail = $Detail })
    if (-not $Ok) { $script:fail++ }
}

# A check that does not apply here. Recorded, printed, never counted as a
# failure: an advisory install is a legitimate configuration, not a broken one.
function Add-Skip {
    param([string]$Name, [string]$Detail = '')
    [void]$script:checks.Add([pscustomobject]@{ check = $Name; ok = $true; skipped = $true; detail = $Detail })
}

# Worth knowing, not a fault: the install works, it just may not do what was meant.
function Add-Note {
    param([string]$Name, [string]$Detail = '')
    [void]$script:checks.Add([pscustomobject]@{ check = $Name; ok = $true; note = $true; detail = $Detail })
}

function Get-HookPaths {
    param($Settings, [string]$Event)
    $out = New-Object System.Collections.ArrayList
    if (-not $Settings -or -not $Settings.PSObject.Properties['hooks']) { return , $out }
    $hooks = $Settings.hooks
    if (-not $hooks.PSObject.Properties[$Event]) { return , $out }
    foreach ($group in @($hooks.$Event)) {
        foreach ($h in @($group.hooks)) {
            $cmd = [string]$h.command
            if ($cmd -notmatch 'opus-tuner[/\\]scripts[/\\]') { continue }
            $m = [regex]::Match($cmd, '"([^"]+)"')
            if ($m.Success) { [void]$out.Add($m.Groups[1].Value) }
        }
    }
    return , $out
}

# Run one registered command the way Claude Code would: the command string from
# settings.json, through the shell declared next to it, with a realistic payload
# on stdin. The config dir is redirected so state and the decision log land in a
# sandbox rather than the live install.
#
# A plugin command names ${CLAUDE_PLUGIN_ROOT}. Claude Code substitutes it (with
# forward slashes on Windows) and also exports it, so the replay does both.
function Invoke-RegisteredHook {
    param($Settings, [string]$Event, [string]$Payload, [string]$ConfigDir, [string]$PluginRoot = '')

    $group = @($Settings.hooks.$Event) | Where-Object {
        (@($_.hooks | ForEach-Object { [string]$_.command }) -join ' ') -match 'opus-tuner[/\\]scripts[/\\]|hooks/run\.sh"'
    } | Select-Object -First 1
    if (-not $group) { return @{ ran = $false; detail = 'no opus-tuner hook registered' } }

    $h = @($group.hooks)[0]
    $cmd = [string]$h.command
    $shell = [string]$h.shell
    if ($PluginRoot) { $cmd = $cmd.Replace('${CLAUDE_PLUGIN_ROOT}', ($PluginRoot -replace '\\', '/')) }
    $errFile = Join-Path $ConfigDir ("replay-$Event.err")
    $bash = ''
    if ($script:OnWindows -and $shell -eq 'bash') {
        $bash = Get-GitBash
        if (-not $bash) { return @{ ran = $false; detail = 'Git Bash not found; plugin hooks on Windows need Git for Windows' } }
    }

    $prev = $env:CLAUDE_CONFIG_DIR
    $prevState = $env:OPUS_TUNER_STATE
    $prevPlugin = $env:CLAUDE_PLUGIN_ROOT
    $env:CLAUDE_CONFIG_DIR = $ConfigDir
    $env:OPUS_TUNER_STATE = Join-Path (Join-Path $ConfigDir 'state') 'tuner'
    if ($PluginRoot) { $env:CLAUDE_PLUGIN_ROOT = $PluginRoot }
    try {
        if ($script:OnWindows -and $shell -ne 'bash') {
            $out = $Payload | & powershell -NoProfile -ExecutionPolicy Bypass -Command $cmd 2> $errFile
        } elseif ($script:OnWindows) {
            $out = $Payload | & $bash -c $cmd 2> $errFile
        } else {
            $out = $Payload | & sh -c $cmd 2> $errFile
        }
        $code = $LASTEXITCODE
        $err = if (Test-Path -LiteralPath $errFile) { (Get-Content -LiteralPath $errFile -Raw) } else { '' }
        return @{ ran = $true; code = $code; text = (@($out) -join "`n"); err = [string]$err }
    } catch {
        return @{ ran = $false; detail = $_.Exception.Message }
    } finally {
        $env:CLAUDE_CONFIG_DIR = $prev
        $env:OPUS_TUNER_STATE = $prevState
        $env:CLAUDE_PLUGIN_ROOT = $prevPlugin
    }
}

# The script a plugin hook command runs: bash "${CLAUDE_PLUGIN_ROOT}/hooks/run.sh" <name>
function Get-PluginHookScript {
    param($Hooks, [string]$Event)
    if (-not $Hooks -or -not $Hooks.PSObject.Properties['hooks'] -or -not $Hooks.hooks.PSObject.Properties[$Event]) { return '' }
    foreach ($group in @($Hooks.hooks.$Event)) {
        foreach ($h in @($group.hooks)) {
            $m = [regex]::Match([string]$h.command, 'hooks/run\.sh"\s+([a-z-]+)')
            if ($m.Success) { return "$($m.Groups[1].Value).ps1" }
        }
    }
    return ''
}

$expected = [ordered]@{
    UserPromptSubmit   = 'route.ps1'
    PostToolUse        = 'post-tool.ps1'
    PostToolUseFailure = 'post-tool.ps1'
    Stop               = 'stop.ps1'
    SessionEnd         = 'session-end.ps1'
    SessionStart       = 'session-start.ps1'
    PreCompact         = 'pre-compact.ps1'
}

# ---------- settings and wiring ----------
$settings = $null
$settingsExists = Test-Path -LiteralPath $settingsPath
if ($settingsExists) {
    try {
        $settings = Get-Content -LiteralPath $settingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
        Add-Check 'settings.json parses' $true
    } catch {
        Add-Check 'settings.json parses' $false $_.Exception.Message
    }
}

# What is actually registered decides what "healthy" means here. A skills-only
# copy has no hooks by design, and a row of red wiring checks for that would teach
# people to ignore the doctor.
$hookCount = 0
$installerHookCount = 0
if ($settings) {
    foreach ($ev in $expected.Keys) {
        # Not @(...): the list comes back whole, so wrapping it always counts one.
        if ((Get-HookPaths $settings $ev).Count -gt 0) { $installerHookCount++ }
    }
}
$hookCount = $installerHookCount

# A plugin install registers nothing in settings.json: its hooks are in hooks.json.
$pluginHooks = $null
if ($pluginRoot) {
    $hooksJson = Join-Path (Join-Path $pluginRoot 'hooks') 'hooks.json'
    try {
        $pluginHooks = Get-Content -LiteralPath $hooksJson -Raw -Encoding UTF8 | ConvertFrom-Json
        Add-Check 'plugin hooks.json parses' ($null -ne $pluginHooks -and $null -ne $pluginHooks.PSObject.Properties['hooks']) $hooksJson
    } catch {
        Add-Check 'plugin hooks.json parses' $false $_.Exception.Message
    }
    $hookCount = 0
    foreach ($ev in $expected.Keys) {
        if (Get-PluginHookScript $pluginHooks $ev) { $hookCount++ }
    }
}
$advisory = $SkillsOnly -or ($hookCount -eq 0)

if ($pluginRoot -and -not $SkillsOnly) {
    foreach ($ev in $expected.Keys) {
        $name = Get-PluginHookScript $pluginHooks $ev
        Add-Check "$ev registered (plugin)" ($name -eq $expected[$ev]) "found '$name'"
        if ($name) {
            $path = Join-Path (Join-Path (Join-Path (Join-Path $pluginRoot 'skills') 'opus-tuner') 'scripts') $name
            Add-Check "$ev script exists" (Test-Path -LiteralPath $path) $path
        }
    }
    $runner = Join-Path (Join-Path $pluginRoot 'hooks') 'run.sh'
    Add-Check 'plugin hook runner exists' (Test-Path -LiteralPath $runner) $runner
    if ($script:OnWindows) {
        $bash = Get-GitBash
        Add-Check 'Git Bash available for plugin hooks' ([bool]$bash) 'install Git for Windows: https://git-scm.com/download/win'
    }
    if ($installerHookCount -gt 0) {
        Add-Note 'installer hooks registered too' 'settings.json also has the hooks install.ps1 added. Those run and the plugin copies stand down, so nothing runs twice; run uninstall.ps1 to keep only the plugin.'
    }
}

if (-not $settingsExists) {
    if ($pluginRoot) {
        Add-Skip 'settings.json exists' 'plugin install: hooks come from hooks.json'
    } elseif ($advisory) {
        Add-Skip 'settings.json exists' 'advisory install: nothing to register'
    } else {
        Add-Check 'settings.json exists' $false $settingsPath
    }
}

if ($settings) {
    foreach ($ev in $expected.Keys) {
        $paths = Get-HookPaths $settings $ev
        if ($SkillsOnly) {
            Add-Skip "$ev registered" 'skills-only: hooks not checked'
            continue
        }
        if ($advisory) {
            Add-Skip "$ev registered" 'advisory install: no hooks registered'
            continue
        }
        # Checked against hooks.json above.
        if ($pluginRoot) { continue }
        Add-Check "$ev registered" (@($paths).Count -ge 1) "found $(@($paths).Count)"
        if (@($paths).Count -ge 1) {
            $missing = @($paths | Where-Object { -not (Test-Path -LiteralPath $_) })
            Add-Check "$ev script exists" ($missing.Count -eq 0) ($missing -join '; ')
        }
    }

    $pre = Get-HookPaths $settings 'PreToolUse'
    if (@($pre).Count -gt 0) {
        $missing = @($pre | Where-Object { -not (Test-Path -LiteralPath $_) })
        Add-Check 'PreToolUse (optional) script exists' ($missing.Count -eq 0) ($missing -join '; ')
    }

    $sl = $settings.statusLine
    if ($sl -and ([string]$sl.command -match 'opus-tuner[/\\]scripts[/\\]statusline\.ps1')) {
        $m = [regex]::Match([string]$sl.command, '"([^"]+)"')
        Add-Check 'status line script exists' ($m.Success -and (Test-Path -LiteralPath $m.Groups[1].Value))
    }

    # Validate every per-model effort level, not just Opus 5.5's. Keying off one
    # model name turns this check into a silent no-op the day a new model ships:
    # an invalid value would sit in settings.json with the doctor reporting
    # healthy. `max` is a transient routing choice, not a persisted value.
    if ($settings.modelSettings) {
        $valid = New-Object System.Collections.ArrayList
        $invalid = New-Object System.Collections.ArrayList
        foreach ($entry in @($settings.modelSettings.PSObject.Properties)) {
            $lvl = [string]$entry.Value.effortLevel
            if (-not $lvl) { continue }
            if (@('low', 'medium', 'high', 'xhigh') -contains $lvl) {
                [void]$valid.Add("$($entry.Name)=$lvl")
            } else {
                [void]$invalid.Add("$($entry.Name)=$lvl")
            }
        }
        if ($invalid.Count -gt 0) {
            Add-Check 'model effort levels valid' $false ("invalid: " + ($invalid -join ', '))
        } elseif ($valid.Count -gt 0) {
            Add-Check 'model effort levels valid' $true ($valid -join ', ')
            # Levels are saved per model, so a new model silently starts at its own
            # default. Look at the model the newest conversation used.
            $newest = Get-ChildItem -LiteralPath (Join-Path $script:TunerRoot 'projects') -Recurse -Filter '*.jsonl' -File -ErrorAction SilentlyContinue |
                Sort-Object LastWriteTime -Descending | Select-Object -First 1
            $used = if ($newest) { ([string](Get-ContextInfo -TranscriptPath $newest.FullName).model) -replace '\[1m\]$', '' } else { '' }
            $saved = @($settings.modelSettings.PSObject.Properties | Where-Object { $_.Value.effortLevel } | ForEach-Object { $_.Name -replace '\[1m\]$', '' })
            if ($used -and $saved -notcontains $used) {
                Add-Note 'effort level' "none is saved for $used, the last model used, so it runs at that model's default. Saved: $($saved -join ', ')."
            }
        }
    }
}

# ---------- replay ----------
if ($Replay) {
    if ($SkillsOnly -or $advisory) {
        $why = if ($SkillsOnly) { 'skills-only: hooks not checked' } else { 'advisory install: no hook commands to execute' }
        Add-Skip 'replay' $why
    } elseif (-not $settings -and -not $pluginRoot) {
        Add-Check 'replay: settings.json available' $false 'install first'
    } else {
        # A plugin install replays its own hooks.json, whatever settings.json holds.
        $replaySource = if ($pluginRoot) { $pluginHooks } else { $settings }
        $replayRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('opus-tuner-replay-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $replayProject = Join-Path $replayRoot 'project'
        $replayHandoffs = Join-Path (Join-Path (Join-Path $replayRoot 'state') 'tuner') 'handoffs'
        New-Item -ItemType Directory -Force -Path $replayProject, $replayHandoffs | Out-Null
        # A ready handoff makes SessionEnd and SessionStart do their real work, so
        # the replay exercises the /clear pickup and the output shape rather than
        # only the empty-output path.
        [System.IO.File]::WriteAllText((Join-Path $replayHandoffs 'replay-end.md'),
            "---`nsession_id: replay-end`nproject: $replayProject`nstatus: ready`n---`n# Handoff - replay`n`n## Next step`n- replay the wiring`n",
            (New-Object System.Text.UTF8Encoding($false)))

        $cases = @(
            @{ event = 'SessionEnd'; payload = @{ session_id = 'replay-end'; cwd = $replayProject; hook_event_name = 'SessionEnd'; reason = 'clear' } },
            @{ event = 'SessionStart'; payload = @{ session_id = 'replay-start'; cwd = $replayProject; hook_event_name = 'SessionStart'; source = 'clear' } },
            @{ event = 'UserPromptSubmit'; payload = @{ session_id = 'replay-route'; cwd = $replayProject; hook_event_name = 'UserPromptSubmit'; prompt = 'refactor the auth module, then fix the failing test suite'; transcript_path = '' } },
            @{ event = 'PostToolUse'; payload = @{ session_id = 'replay-post'; cwd = $replayProject; hook_event_name = 'PostToolUse'; tool_name = 'Edit'; tool_input = @{ file_path = (Join-Path $replayProject 'a.ts') } } },
            @{ event = 'PostToolUseFailure'; payload = @{ session_id = 'replay-post-fail'; cwd = $replayProject; hook_event_name = 'PostToolUseFailure'; tool_name = 'Bash'; tool_input = @{ command = 'npm test' } } },
            @{ event = 'Stop'; payload = @{ session_id = 'replay-stop'; cwd = $replayProject; hook_event_name = 'Stop'; stop_hook_active = $false; transcript_path = '' } },
            @{ event = 'PreCompact'; payload = @{ session_id = 'replay-compact'; cwd = $replayProject; hook_event_name = 'PreCompact'; trigger = 'auto'; transcript_path = '' } }
        )

        foreach ($c in $cases) {
            $name = "replay $($c.event)"
            # Not $json: PowerShell is case-insensitive, and this script's -Json
            # parameter is a [switch], so assigning a string to it fails.
            $payloadJson = $c['payload'] | ConvertTo-Json -Depth 8 -Compress
            $r = Invoke-RegisteredHook $replaySource $c.event $payloadJson $replayRoot $pluginRoot
            if (-not $r['ran']) {
                Add-Check $name $false ([string]$r['detail'])
                continue
            }
            Add-Check "$name exits 0" ([int]$r['code'] -eq 0) ("exit {0} {1}" -f $r['code'], ([string]$r['err']).Trim())

            $text = ([string]$r['text']).Trim()
            $valid = $true
            $why = ''
            if ($text) {
                try { $null = $text | ConvertFrom-Json } catch {
                    $valid = $false
                    $why = 'not JSON: ' + $text.Substring(0, [Math]::Min(100, $text.Length))
                }
            }
            Add-Check "$name emits empty or JSON" $valid $why
            if ($c.event -eq 'SessionStart') {
                Add-Check 'replay SessionStart re-seeds the brief' ($text -match 'additionalContext') $text
            }
        }

        Remove-Item -Recurse -Force $replayRoot -ErrorAction SilentlyContinue
    }
}

# ---------- config ----------
if (Test-Path -LiteralPath $script:TunerConfig) {
    $issue = Get-TunerConfigIssue
    Add-Check 'tuner.config.json parses' ([string]::IsNullOrEmpty($issue)) $issue
}

$cfg = Get-TunerConfig
$routine = [int64]$cfg['routineTokens']
$deep = [int64]$cfg['deepTokens']
Add-Check 'routineTokens < deepTokens' ($routine -lt $deep) "$routine / $deep"

if ($settings -and $settings.autoCompactWindow) {
    Add-Check 'deepTokens < autoCompactWindow' ($deep -lt [int64]$settings.autoCompactWindow) "$deep / $($settings.autoCompactWindow)"
}

$modeDetail = if ($cfg.ContainsKey('modeInvalid')) { "unknown '$($cfg['modeInvalid'])', running assist. Known: off, monitor, assist, guard" } else { [string]$cfg['mode'] }
Add-Check 'mode is a known value' (-not $cfg.ContainsKey('modeInvalid')) $modeDetail

# What can actually interrupt a session, since that takes two settings together.
$interrupts = New-Object System.Collections.ArrayList
foreach ($k in @('hardWrap', 'blockManualCompact')) {
    $v = $cfg[$k]
    if (-not ($v -is [bool])) {
        Add-Note "$k must be true or false" "it is '$v', which counts as off"
    } elseif ($v -and [string]$cfg['mode'] -ne 'off' -and [string]$cfg['mode'] -ne 'guard') {
        Add-Note "$k has no effect in mode $($cfg['mode'])" 'interruptions need "mode": "guard"'
    }
}
if (Test-Interruption $cfg 'hardWrap') { [void]$interrupts.Add('one Stop prompt at the ceiling') }
if (Test-Interruption $cfg 'blockManualCompact') { [void]$interrupts.Add('one manual /compact block') }
$interruptText = if ($interrupts.Count -gt 0) { $interrupts -join ', ' } else { 'none' }
Add-Check "interruptions: $interruptText (mode $($cfg['mode']))" $true
if ([string]$cfg['mode'] -eq 'guard' -and $interrupts.Count -eq 0) {
    Add-Note 'guard mode has nothing configured' 'set "hardWrap": true and/or "blockManualCompact": true'
}
$profileDetail = if ($cfg.ContainsKey('profileInvalid')) { "unknown '$($cfg['profileInvalid'])', running dev" } else { [string]$cfg['profile'] }
Add-Check 'profile is a known value' (-not $cfg.ContainsKey('profileInvalid')) $profileDetail

# POSIX hooks name pwsh explicitly, so a missing pwsh is the most likely reason
# nothing fires on macOS or Linux.
if (-not $script:OnWindows) {
    Add-Check 'pwsh on PATH' ([bool](Get-Command pwsh -ErrorAction SilentlyContinue)) 'hooks run with pwsh'
}

# ---------- skills ----------
# The installer puts the hook-free claude-skill in advisory installs and the
# profile switch in hooked ones, so expect whichever matches the wiring found.
$modeSkill = if ($hookCount -eq 0) { 'claude-skill' } else { 'profile' }
foreach ($s in @('opus-tuner', 'gear-low', 'gear-medium', 'gear-xhigh', 'gear-max', 'wrap', $modeSkill)) {
    $md = Join-Path (Join-Path $skillsDir $s) 'SKILL.md'
    $ok = Test-Path -LiteralPath $md
    $detail = if ($ok) { '' } else { "missing $md" }
    Add-Check "skill $s installed" $ok $detail
    if ($ok) {
        $head = Get-Content -LiteralPath $md -TotalCount 5 -Encoding UTF8
        $nameLine = @($head | Where-Object { $_ -match '^name:\s*' }) | Select-Object -First 1
        $declared = if ($nameLine) { ($nameLine -replace '^name:\s*', '').Trim() } else { '' }
        Add-Check "skill $s declares its name" ($declared -eq $s) "name: '$declared'"
    }
}

# ---------- scripts parse ----------
$scripts = @(Get-ChildItem -LiteralPath (Join-Path (Join-Path $skillsDir 'opus-tuner') 'scripts') -Filter '*.ps1' -ErrorAction SilentlyContinue)
if ($scripts.Count -eq 0) {
    Add-Check 'scripts present' $false 'no .ps1 files found'
} else {
    $bad = New-Object System.Collections.ArrayList
    foreach ($f in $scripts) {
        $errs = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$errs)
        if ($errs) { [void]$bad.Add("$($f.Name): $($errs[0].Message)") }
    }
    Add-Check "all $($scripts.Count) scripts parse" ($bad.Count -eq 0) ($bad -join '; ')
}

# ---------- state is writable ----------
if ($advisory) {
    $why = if ($SkillsOnly) { 'skills-only: hooks not checked' } else { 'advisory install: no hooks, no state written' }
    Add-Skip 'state directory is writable' $why
} else {
    try {
        if (-not (Test-Path -LiteralPath $script:TunerState)) {
            New-Item -ItemType Directory -Force -Path $script:TunerState | Out-Null
        }
        $probe = Join-Path $script:TunerState ('.doctor-probe-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        [System.IO.File]::WriteAllText($probe, 'ok', (New-Object System.Text.UTF8Encoding($false)))
        Remove-Item -LiteralPath $probe -Force
        Add-Check 'state directory is writable' $true
    } catch {
        Add-Check 'state directory is writable' $false $_.Exception.Message
    }
}

# ---------- report ----------
$skipped = @($checks | Where-Object { $_.PSObject.Properties['skipped'] -and $_.skipped }).Count

if ($Json) {
    Write-HookJson @{ ok = ($fail -eq 0); failed = $fail; version = $script:TunerVersion; advisory = $advisory; skipped = $skipped; checks = @($checks) }
    if ($fail -eq 0) { exit 0 } else { exit 1 }
}

Write-Host "opus-tuner $script:TunerVersion" -ForegroundColor Cyan

$section = ''
foreach ($c in $checks) {
    $group = switch -Regex ($c.check) {
        '^replay' { 'replay'; break }
        '^(settings|plugin|installer|Git Bash|UserPromptSubmit|PostToolUse|PostToolUseFailure|Stop|SessionStart|SessionEnd|PreCompact|PreToolUse|status|model|Opus)' { 'wiring'; break }
        '^(routineTokens|deepTokens|mode|profile|tuner|interruptions|hardWrap|blockManualCompact|guard mode)' { 'configuration'; break }
        '^skill' { 'skills'; break }
        '^all ' { 'scripts'; break }
        default { 'runtime' }
    }
    if ($group -ne $section) {
        $section = $group
        ''
        Write-Host $group -ForegroundColor Yellow
    }
    if ($c.PSObject.Properties['skipped'] -and $c.skipped) {
        Write-Host ("  skip  {0}  {1}" -f $c.check, $c.detail) -ForegroundColor DarkGray
    } elseif ($c.PSObject.Properties['note'] -and $c.note) {
        Write-Host ("  note  {0}  {1}" -f $c.check, $c.detail) -ForegroundColor Yellow
    } elseif ($c.ok) {
        Write-Host ("  ok    {0}" -f $c.check) -ForegroundColor Green
    } else {
        Write-Host ("  FAIL  {0}  {1}" -f $c.check, $c.detail) -ForegroundColor Red
    }
}

''
if ($fail -eq 0) {
    $passed = $checks.Count - $skipped - @($checks | Where-Object { $_.PSObject.Properties['note'] -and $_.note }).Count
    $suffix = if ($skipped -gt 0) { ", $skipped skipped" } else { '' }
    Write-Host "healthy: $passed checks passed$suffix" -ForegroundColor Green
    if ($hookCount -eq 0) {
        Write-Host ''
        Write-Host 'advisory install: no opus-tuner hooks are registered, so the ceilings,' -ForegroundColor Yellow
        Write-Host 'the /compact refusal and the handoff nudges are off by design. The skills' -ForegroundColor Yellow
        Write-Host 'still work. Run install.ps1 -Force to add the hooks.'
    }
    Write-Host ''
    exit 0
}
Write-Host "$fail of $($checks.Count) checks failed" -ForegroundColor Red
Write-Host 'Re-run install.ps1 -Force to repair the wiring; see docs/troubleshooting.md.'
Write-Host ''
exit 1
