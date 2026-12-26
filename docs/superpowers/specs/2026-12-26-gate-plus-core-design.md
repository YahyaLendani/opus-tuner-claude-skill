# Gate plus core: design for 0.9.0

Status: built on 2026-12-26, not released. Differences from the text below:

- `coldPause` was left out. The docs give no reliable way to tell a person's prompt from
  a subagent report or a scheduled task, and refusing one of those would lose it.
- The doctor reports a missing effort level but does not check idle compaction, whose
  conditions could not be confirmed word for word.
- The work is one branch of separate commits, not one pull request per step.
- Windows has not been timed.

## Intent

Make opus-tuner do less work per event, put its rules in one place where they can be
tested as a table, and make it right for Opus 5.6. The owner asked to optimise the
skill and see a new architecture before the Opus 5.6 update is built.

## Goals

1. Most tool events finish without starting PowerShell.
2. One function makes every tier, gear and interruption decision.
3. Coming back to a conversation whose prompt cache has expired is visible, with its
   cost, before the user pays for it wherever Claude Code allows that.
4. Opus 5.6, Sonnet 5.6, Fable 5.2 and Mythos 5.2 are priced, and effort advice starts
   from the level the session really has.

## Non-goals

- Replacing Claude Code's own idle compaction, or writing handoffs in the background.
- Changing the 150k and 250k limits or the routing words. No benchmark supports a new
  number yet.
- A second implementation in another language, or shipping binaries.

## Would count as failure

- An existing setting behaves differently without a changelog entry.
- A tool event that needed handling is skipped.
- Claude is interrupted by something the user did not turn on.
- The docs claim a saving that has not been measured.

## What was learned

From a replay of one real session (246 requests, mostly Opus 5.5), on Linux:

| Finding | Number |
|---|---|
| Tool events the prototype could finish without PowerShell | 182 of 231 (79%) |
| Events it skipped that the shipped hook would have acted on | 0 |
| Time for the bash check | 1.9 ms median |
| Two rebuilds of an expired cache | about a fifth of the session's API-equivalent cost |

This is one session, and the second rebuild also followed a model change. Windows was
not measured. The tool hook is asynchronous, so skipping it saves background work and
does not make Claude answer sooner.

From the Claude Code docs, read on 2026-12-26:

- **Idle compaction already exists** (2.1.290 or later, on by default). It compacts a
  conversation left idle for about an hour, at 200k tokens or more, when the session
  runs on the user's machine, the machine stays awake and the cache lasts one hour.
  `CLAUDE_CODE_IDLE_COMPACT_MIN_TOKENS` lowers the 200k, to 100k at the least. These
  conditions came from a summary of the settings page: confirm them before documenting.
- On resume, `SessionStart` receives `context_tokens`, `prompt_cache_likely_expired`
  and `estimated_cache_write_usd`.
- The status line receives `prompt_cache` with `warm`, `ttl` and `expires_at`.
- `UserPromptSubmit` receives no cache field. It can reject a prompt; the user is then
  shown the reason and the prompt text.
- The cache lasts one hour on a subscription within plan usage, and five minutes on an
  API key or past the plan limit.
- Every hook receives the session's `effort` and `model`.

So the automatic checkpoint discussed earlier is dropped: it would mostly repeat what
Claude Code does. `/wrap` after the cache expires does not help either, because
running it pays for the rebuild first.

## Approaches considered

| Approach | Trade-off |
|---|---|
| **Gate plus core (chosen by the owner)** | Removes the duplicated rules and most process starts. Touches the main hooks, so it needs parity tests |
| Smaller patch: only the expired-cache notes | Quick and low risk. The rules stay split between two hooks |
| Rewrite in a compiled language | Probably fastest. Needs binaries built, shipped and trusted on three systems |

## Architecture

```text
tool event -> hooks/run.sh (gate) -> nothing to do: exit
                    |
                    v
any event  -> hook script: gather facts -> Get-TunerDecision -> hook script: save, print
```

### Gate

In `hooks/run.sh`, for `post-tool` only. It may exit early when all of these hold:

- the event is `PostToolUse`, not a failure;
- the payload is shorter than the note threshold;
- the tool is `Read`, `Grep`, `Glob`, `WebFetch` or an MCP tool, or it is `Bash` or
  `PowerShell` and no failure is pending for the session.

Anything it cannot parse goes to PowerShell. Rules for the builder:

- Read at most threshold + 1 bytes with `head -c`, not `read`, which is slow on large
  pipes. When PowerShell is needed, pass it those bytes followed by the rest of stdin.
- `session-start.ps1` writes the threshold in bytes (`bigOutputTokens` x 4) to one small
  file in the state directory. If the file is missing, never skip. `0` means the note is
  off, so size alone never needs PowerShell.
- `post-tool.ps1` creates `<sid>.pending` on a failure and deletes it when the counter
  clears. Only its existence matters. It joins the existing housekeeping.
- It must run in bash 3.2 (macOS) and Git Bash.

Only plugin installs get the gate in 0.9.0. The installer's hooks call PowerShell
directly and keep working as they do now.

### Core

A new `scripts/_policy.ps1` with `Get-TunerDecision -Facts <hashtable> -Config <hashtable>`.
It reads no files, clock or environment, and writes nothing.

- **Facts:** event, mode, context tokens, tier, one-time flags, failures, files edited,
  plan mode, prompt text, session effort, `gear-max` uses, stop-hook-active, and for an
  expired cache: expired or not, tokens, and the estimate when Claude Code supplies one.
- **Decision:** state changes, a note for Claude, a message for the user, a block reason,
  and log rows.

`route.ps1`, `stop.ps1`, `pre-compact.ps1`, `pre-tool.ps1` and the resume part of
`session-start.ps1` become adapters: gather facts, call the core inside `Update-State`,
then print. State files, locking, handoffs and fail-open behaviour do not change.

### Expired cache

| Where | Behaviour | Mode |
|---|---|---|
| Status line | Time left on the cache; `cache expired` once it passes. Hidden when Claude Code sends no `prompt_cache` | all but off |
| Resuming | The existing note adds that the cache has expired and Claude Code's own estimate, and stops suggesting `/wrap` in that case | monitor, assist, guard |
| First prompt after a long break in an open session | Rejected once per break, showing the size and the choices: send it again to carry on, or `/clear` to start fresh. Says so if a verified handoff is waiting | guard, and only with `"coldPause": true` |
| `doctor.ps1` | Reports whether idle compaction is turned off, and names the setting | n/a |

For the third row the hook works out expiry from the last main-thread usage record: its
time, and whether its cache writes were one-hour or five-minute. With no cache write to
tell from, it assumes one hour. It applies from `coldMinTokens` (default 100000).

`UserPromptSubmit` also fires for subagent reports and scheduled tasks, and rejecting
one would lose it. The builder must find a reliable way to recognise those. If there is
none, leave `coldPause` out of 0.9.0 and say so.

### Opus 5.6

- Add the four models to `pricing.json` from the official pricing page, and extend
  `usage-test.ps1`. The pinned test table does not change.
- The router compares with the session's real effort. It suggests `gear-low` only when
  the session is above `low`, and `gear-xhigh` only when it is below `xhigh`. If Claude
  Code sends no effort, it assumes `high`, as today.
- `SKILL.md` stops saying the default is `high`. The docs explain that Opus 5.6 starts at
  `medium` unless a level is saved for it.
- `doctor.ps1` warns, without failing, when levels are saved for other models but not for
  the one last used.
- `gear-low` asks for one short line on what it will do, in place of "No plan, no
  preamble": Opus 5.6 follows such rules more literally than 5.5.
- Docs state that Opus 5.6 needs Claude Code 2.1.354 or later.

## Order of work

Each step is a separate pull request that leaves `main` releasable.

1. Opus 5.6 data, wording and doctor warning.
2. Record what today's hooks do for a table of cases, as a fixture. No behaviour change.
3. Core, with the adapters moved over one at a time against that fixture.
4. Gate.
5. Status line, resume note, and `coldPause` if it is safe.
6. Release 0.9.0.

## Testing

- **Core:** table tests that call the function directly.
- **Parity:** the step 2 fixture gives the same output, state and log rows after step 3.
  The effort change is the only allowed difference, and is listed case by case.
- **Gate:** every skipped case is also run through `post-tool.ps1`, which must do
  nothing. Include payloads over 1 MB, odd spacing, non-ASCII text, a pending failure, a
  changed threshold and a missing threshold file.
- All existing suites pass on Windows PowerShell 5.1, and on `pwsh` on Ubuntu and macOS.
- Time the tool hook on Windows with and without the gate before the docs quote a number.

## Left to the builder

Names of internal helpers, the fixture format, and the exact message wording, as long as
messages stay to one or two sentences.
