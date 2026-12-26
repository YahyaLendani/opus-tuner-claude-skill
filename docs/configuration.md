# Configuration

All settings are optional. The defaults live in
`skills/opus-tuner/scripts/_common.ps1`; a JSON file overrides them key by key.

```
~/.claude/tuner.config.json
```

If `CLAUDE_CONFIG_DIR` is set, the file is read from `$CLAUDE_CONFIG_DIR` instead.

## Full example

```json
{
  "mode": "assist",
  "routineTokens": 150000,
  "deepTokens": 250000,
  "graceTokens": 25000,
  "nudgeAt": 0.7,
  "coldMinTokens": 100000,
  "maxTurnsPerSession": 2,
  "minCtxForDownshift": 100000,
  "downshiftRequiresBulk": true,
  "hardWrap": false,
  "blockManualCompact": false,
  "logDecisions": true,
  "deepPatterns": "refactor|architect|root cause|race condition|deadlock|migrat|redesign|flaky|intermittent|memory leak|concurren|thread-safe|vulnerab|rewrite|overhaul|regression",
  "weakDeepPatterns": "why does|why is|why did|investigate|prove|optimi[sz]|performance",
  "bigOutputTokens": 6000,
  "bigOutputWarnings": 3,
  "weeklyDigest": true,
  "autoTune": true,
  "pricingFile": "",
  "mechanicalPatterns": "rename|format|lint|prettier|eslint|typo|bump|commit|git status|run tests|run the tests|npm test|chmod|move file|copy file|list files|add header|add license",
  "bulkPatterns": "\\ball\\b|every|across|each file|multiple files|whole repo|whole project|codebase|batch|bulk|throughout"
}
```

A malformed file is ignored in favour of the defaults rather than breaking the
session.

## Mode

| Value | Behaviour |
|---|---|
| `off` | Every hook exits immediately, including handoff loading. |
| `monitor` | Shows context and usage to you. Adds nothing to the model's context, changes no tier or gear, loads no handoff. |
| `assist` (default) | Monitor, plus tier and gear routing, notes to the model, and handoff preparation and loading. Never interrupts. |
| `guard` | Assist, plus only the interruptions you turn on below. |

`advise` and `enforce` are the old names from before 0.7, and still work: `advise`
acts as `assist`, and `enforce` acts as `guard` with both interruption keys on unless
you set them. An unknown mode acts as `assist`, and a note at session start says so.

## What can interrupt a session

By default, nothing: `hardWrap` and `blockManualCompact` both default to `false`. In
guard mode these can, each only when you turn it on:

| Event | When it blocks | Turn it on | How to turn it off |
|---|---|---|---|
| `Stop` | Once per ceiling crossing, when the context is at the tier ceiling and past the grace band. | `"hardWrap": true` | `"hardWrap": false`, or leave guard mode |
| `PreCompact`, manual `/compact` only | The first one per session. Running it again proceeds. | `"blockManualCompact": true` | `"blockManualCompact": false`, or leave guard mode |
| `PreToolUse`, `Read` only | Each `Read` at the ceiling with no `limit`, or above 400 lines. | Install with `-Enforce` | Re-run the installer without it after leaving guard mode, or leave guard mode |

These never block, in any mode:

- Automatic compaction. If it fires to recover from a context-limit error, blocking
  it would surface that error and fail the request.
- `/clear`. No hook can stop it, and no hook or skill runs it. It is always your
  command.
- Anything else: prompts, tool calls other than the `Read` above, session start.

The `Stop` block is a one-time handoff prompt, not a context limit. It refuses one
stop and hands the model a reason: if work remains, prepare and verify a handoff and
ask you to run `/clear`; if the work is done, say so. The next stop is allowed, and
nothing limits the context between stops.

The `PreCompact` block gives you the choice of a handoff first. Every compaction is
recorded in the decision log either way (`compact-manual`, `compact-auto`,
`compact-blocked`). A refused `/compact` is logged as `compact-blocked` **instead of**
`compact-manual`, so a refusal never inflates the count.

Keys must be a JSON `true` or `false`. A string such as `"true"` counts as off, and
`doctor.ps1` flags it. `doctor.ps1` also reports which interruptions are active, and
notes a key that has no effect outside guard mode.

The `Read` guard costs one extra blocking PowerShell invocation per `Read`, so it
takes both the mode and a separate registration:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File install.ps1 -Force -Enforce
```

### Upgrading from before 0.7

Both interruptions used to be on by default. The installer keeps what you chose and
explains what changed:

- `enforce` becomes `guard` with both keys written out, unless you had set one.
- A config that set a key to `true` moves to `guard`, since that is now the only mode
  where it works. A key you never set stays off, and the installer says how to keep
  it.
- A config that chose neither gets the new default, and the installer says how to
  have the old behaviour back:
  `"mode": "guard", "hardWrap": true, "blockManualCompact": true`.
- `off`, `monitor`, `assist` and `guard` are never rewritten.

The original is saved next to it as `tuner.config.json.bak-<time>`.

## Ceilings

| Key | Default | What it controls |
|---|---|---|
| `routineTokens` | 150000 | the ceiling for an ordinary session |
| `deepTokens` | 250000 | the ceiling after an escalation |
| `graceTokens` | 25000 | how far past routine a session may run before it is asked to wrap |

`deepTokens` should stay below Claude Code's `autoCompactWindow` (300000 in the
installed settings). Otherwise auto-compaction fires before the ceiling is reached,
and the ceiling notes never appear.

**How to choose.** Look at `audit.ps1 -Recent 20` and find your median `PeakCtxK`.
If most sessions peak below 120k, the routine ceiling is not binding and you can
leave it. If sessions routinely run at 300k+, lower `routineTokens` first; it is
the one that fires most often. Raise `deepTokens` only if legitimate deep work is
being interrupted.

**The grace band is not a second ceiling.** Between `routineTokens` and
`routineTokens + graceTokens`, the tier steps up to deep instead of showing a
ceiling note. That prevents a note on a nearly-finished task at the line. Beyond the
band, the ceiling applies.

## Gear routing

| Key | Default | Effect |
|---|---|---|
| `minCtxForDownshift` | 100000 | below this context, a gear-down never fires |
| `downshiftRequiresBulk` | true | below 200k, the prompt must also look bulk for a downshift |
| `maxTurnsPerSession` | 2 | how many turns may use `gear-max` |

A gear change costs one extra request that re-reads the whole context, so a
downshift only pays when the context is already large and the turn is genuinely
mechanical. Raising `minCtxForDownshift` makes the router quieter; lowering it
makes it spend more requests on cheap turns.

## Profiles

| Key | Default | Effect |
|---|---|---|
| `profile` | `dev` | the active profile: `dev` or `creative` |
| `profiles` | — | per-profile overrides, e.g. `{ "creative": { "routineTokens": 180000 } }` |
| `downshift` | `true` | `false` stops the router from ever picking `gear-low` |

Switch with `/profile` in Claude Code (no argument swaps, `/profile creative` or
`/profile dev` sets one, `/profile show` prints the active one), or run
`scripts/profile.ps1` directly. The switch edits the `"profile"` key and leaves
the rest of the file as it was. It persists across sessions and takes effect on
the next hook run, so the very next prompt is routed under the new profile.

| | dev | creative |
|---|---|---|
| `gear-low` downshift | on | off: its "no plan, no preamble" is wrong for prose |
| `gear-max` turns | 2 | 0: extra thinking buys little for prose |
| Deep tier vocabulary | code (`refactor`, `root cause`, ...) | long-form (`outline`, `chapter`, `story arc`, ...) |
| Added to the context | nothing | one note, ~100 tokens, at session start |

The profile is applied **after** the top-level keys, so switching always changes
behaviour even if you also set, say, `maxTurnsPerSession` at the top level. To
change what a profile does, override it under `profiles`.

The creative note is the only standing instruction a profile adds. `/profile
show` prints it verbatim, so you can check it against your own system prompt.
It is added at `startup`, `clear` and `compact`, not on `resume` or `fork`,
which already carry it. A misspelt profile name falls back to `dev` and is
reported at session start and by `doctor.ps1`.

## Classification vocabulary

`deepPatterns`, `weakDeepPatterns`, `mechanicalPatterns` and `bulkPatterns` are
.NET regular expressions, matched case-insensitively against the prompt. An
empty string means "no words", not "match everything".

- `deepPatterns` escalates the tier and picks `gear-xhigh` (or `gear-max` after
  two consecutive failures).
- `weakDeepPatterns` are words that also turn up in ordinary questions ("why
  is", "performance"). They count as deep only alongside a second signal: a
  failure already in this session, 3+ files edited, plan mode, or a prompt of
  400+ characters. The deep tier never drops back, so an everyday question that
  escalates would carry the 250k ceiling for the rest of the session.
- `mechanicalPatterns` can downshift to `gear-low`, subject to the context rules
  above.
- `bulkPatterns` marks breadth ("all", "every", "codebase").

Add vocabulary for your own domain — "terraform", "schema migration", "flaky
e2e" — rather than editing the scripts. Keep the lists short: every alternative
is matched on every prompt, and a false positive costs a tier for the rest of the
session.

## Small automatic behaviours

| Key | Default | Effect |
|---|---|---|
| `bigOutputTokens` | 6000 | a single tool result at least this large (estimated at 4 characters per token) gets a one-line note on how to bound the next one; `0` turns it off |
| `bigOutputWarnings` | 3 | most notes per session, so a session that needs big outputs is not nagged |
| `weeklyDigest` | `true` | once every 7 days, the first fresh session start shows one line: gear switches and what they re-read, escalations, Stop prompts, compactions |
| `autoTune` | `true` | switch the low gear off for 14 days when it keeps causing failures (below) |
| `pricingFile` | `""` | another pricing table for `audit.ps1`, in the format of `references/pricing.json`. Empty uses the bundled one. A path that does not work gives no cost figure rather than different prices ([measuring.md](measuring.md)) |

The output note covers `Bash`, `PowerShell`, `Read`, `Grep`, `Glob`, `WebFetch`
and MCP tools. Edit results are skipped: they echo the original file, which the
model never sees. The hook runs async, so Claude Code passes the note to the
model on its next request; nothing waits for it.

The weekly line is a `systemMessage`: you see it, the model does not, so it
costs no tokens. It reads only the decision log. Gear-switch cost is the logged
context size times the Opus cache-read rate, because each switch re-reads the
context once; `weekly.ps1` has the full report.

**Automatic tuning, one direction only.** Every low-gear turn is logged as
`low-ok` or `low-failed` (a tool failure during it). On a fresh start or
`/clear`, if at least 5 such turns in the last 14 days were logged and 40% or more
failed, the router stops choosing `gear-low` for 14 days, and you are told once,
at zero tokens. A failure during a low-gear turn is a sign of rework, and
falling back to the default gear keeps the model at full strength. It never
lowers a ceiling or picks a weaker gear on its own. The override lives in
`state/tuner/autotune.json`; delete it to undo early, or set `"autoTune": false`.

## Decision log

| Key | Default | Effect |
|---|---|---|
| `logDecisions` | `true` | append one row per decision to `state/tuner/decisions.csv` |

The log rotates at 1 MB and keeps one previous file. `stats.ps1` summarises it.
Disable it if you do not want the file; nothing else reads it.

## Environment overrides

| Variable | Effect |
|---|---|
| `CLAUDE_CONFIG_DIR` | relocates the whole `~/.claude` tree, including config and state |
| `OPUS_TUNER_CONFIG` | points at a different config file |
| `OPUS_TUNER_STATE` | points at a different state directory |

The last two exist for the test suites and for experiments. They are not needed
in normal use.

## Diagnosing

```powershell
# Windows
powershell -NoProfile -File "$env:USERPROFILE\.claude\skills\opus-tuner\scripts\doctor.ps1"
```

```sh
# macOS / Linux
pwsh -NoProfile -File "$HOME/.claude/skills/opus-tuner/scripts/doctor.ps1"
```

Checks that the hooks are registered and their scripts exist, that the config
parses, that `routineTokens < deepTokens < autoCompactWindow`, that the seven skills for its mode
skills are installed with matching `name:` frontmatter, that every script parses,
that the state directory is writable, and — on POSIX — that `pwsh` is on `PATH`.
Exit code 0 means healthy; `-Json` gives the same result as machine-readable
output, including `version`, `advisory` and `skipped`. `-Root <dir>` checks a
different config dir.

Add `-Replay` to execute each registered command exactly as written, in a
throwaway config dir: every event, exit 0, and empty-or-valid-JSON output. It adds
about 3 seconds and catches what registration alone cannot — a quoting error in
the command string, a shell that cannot start the interpreter, or a hook that
writes non-JSON to stdout.

In `-NoHooks` (advisory) mode there is no `settings.json` to inspect, so the six
wiring checks are reported as `skip` and the doctor exits 0: the skills, config
and scripts are still validated, and nothing is written to the state directory.
The same happens automatically whenever `settings.json` registers no opus-tuner
hooks, which is what a vendored skills-only copy looks like. A *partial* wiring
still fails — some events registered and others missing is a broken install, not
a deliberate one. `-SkillsOnly` forces the advisory view when hooks do exist but
you only want to check the skills. `-Json` reports `advisory` and `skipped`
alongside `ok` and `failed`.

## Optional: trimming skill descriptions

Claude Code sends every installed skill's description to the model on every
turn. If you do not rely on auto-invoking a skill, you can reduce it to its name
in `~/.claude/settings.json`:

```json
"skillOverrides": {
  "some-skill": "name-only"
}
```

This saves roughly 20–100 tokens per turn per skill. Do **not** do this to skills
you expect the model to discover on its own — it removes the text that explains
when to use them. The gears and `/wrap` are safe candidates because the hook and
`CLAUDE.md` name them explicitly, but the bundle leaves the choice to you and
does not modify this key during install.

## An expired prompt cache

Each request normally reads the conversation from Claude Code's prompt cache. The cache
lasts an hour on a subscription within its included usage, and five minutes on an API key
or beyond that usage. The first request after it expires writes the whole conversation
again, at 25 to 40 times the read price on Opus 5.6.

| Key | Default | Meaning |
|---|---|---|
| `coldMinTokens` | 100000 | The conversation size from which the notes below appear |

- **Resuming:** a note gives the size and, when Claude Code reports it, the estimated
  price. It does not suggest `/wrap`, because running it is the request that pays.
- **Status line:** `cache to 14:30` while the cache is warm, then `cache expired`. Only
  with the installer's status line, and only when Claude Code sends the data.

Claude Code can also compact a long conversation you leave idle. That is its own feature,
with its own `idleCompaction` setting.

## Model and effort

Model choice is not a tuner setting; it belongs in `settings.json`:

```json
"model": "opus",
"modelSettings": { "claude-opus-5-6": { "effortLevel": "high" } }
```

Levels are saved per model. A top-level `effortLevel` in your user settings is ignored
for Opus 5.5 and newer, and those start at `medium` when nothing is saved for them, so a
new model does not inherit the level you chose for the last one. Anthropic suggests
starting Opus 5.6 at `medium` and testing from there, because a level does not mean the
same amount of thinking as on 5.5. Opus 5.6 needs Claude Code 2.1.354 or later. See
[the technical reference](../skills/opus-tuner/README.md#model-and-effort).

`doctor.ps1` validates the `effortLevel` of every entry under `modelSettings`, whatever
the model is called. It also adds a note when levels are saved but none is for the model
your newest conversation used.

`low`, `medium`, `high` and `xhigh` are the persisted values. `max` is a one-turn
routing choice; written to `settings.json` it is reported as invalid.
