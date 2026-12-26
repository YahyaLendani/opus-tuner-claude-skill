---
name: statusline
description: Turn the opus-tuner status line on or off, or show whether it is set. Run by the user, never automatically.
argument-hint: "[on|off|show]"
disable-model-invocation: true
---

# Status line

Run this with the user's argument exactly as given. No argument means `on`.

```
# Windows
powershell -NoProfile -ExecutionPolicy Bypass -File "${CLAUDE_SKILL_DIR}/../opus-tuner/scripts/set-statusline.ps1" $ARGUMENTS

# macOS / Linux
pwsh -NoProfile -File "${CLAUDE_SKILL_DIR}/../opus-tuner/scripts/set-statusline.ps1" $ARGUMENTS
```

Then tell the user what it printed, in a sentence or two. If it refused, say why and
stop: do not edit `settings.json` yourself or add `replace` unless the user asks for it.
