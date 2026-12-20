# interpulse

Session context monitoring for Claude Code, Codex, and Kimi Code.

## What this does

interpulse monitors tool activity, transcript tokens and usable context remaining. Heavy calls add more pressure, and the score decays during idle time.

At Red, it auto-checkpoints context by writing a session summary, so you can recover gracefully instead of hitting a hard wall.

The pressure model is deliberately conservative: it's better to warn early and be wrong than to warn late and lose context.

The handoff threshold is independent of window size. It defaults to 100,000 real transcript tokens. Set `INTERPULSE_COORD_CONTEXT_TOKENS` to override it.

PostToolUse sends model-visible guidance through `hookSpecificOutput.additionalContext`. Stop displays `systemMessage` advisories to the operator. When `T3CODE_THREAD_ID` is set, it takes precedence over `BB_THREAD_ID`. T3 gets checkpoint and optional rotation advice without a BB lookup or block. For BB sessions, a Stop hook uses that same absolute threshold to nudge coordinator threads to hand off (blocking) and worker threads to consider one (advisory).

## Installation

First, add the [interagency marketplace](https://github.com/mistakeknot/interagency-marketplace) (one-time setup):

```bash
/plugin marketplace add mistakeknot/interagency-marketplace
```

Then install the plugin:

```bash
/plugin install interpulse
```

## Usage

Check session pressure:

```
/interpulse:pressure
```

Or ask naturally:

```
"how much context have I used?"
"am I close to the limit?"
```

Warnings appear automatically as hooks fire — no manual checking needed for the alert thresholds.

## Pressure model

| Signal | Weight |
|--------|--------|
| Standard tool call | +1.0 |
| Heavy tool call (Read, Grep, Task, WebFetch, WebSearch) | +1.5 |
| Idle decay | -0.5 per 10 minutes |
| Token estimate | Cumulative tool output length / 4 |

The latest positive transcript token count alone sets the pressure band, even after compaction. Only when the transcript provides no positive count does the monitor use the higher band from estimated tokens and the activity score.

Set `CLAUDE_CODE_AUTO_COMPACT_WINDOW` to a decimal token count of at least 10,000 with up to 17 significant digits. Round each percentage up to a whole token. An unset or invalid window uses the fixed limits below.

| Band | Fallback score | Window used | At 160k | Fixed fallback |
|------|----------------|-------------|---------|----------------|
| Yellow | > 60 | ≥ 60% | 96k | > 150k |
| Orange | > 90 | ≥ 75% | 120k | > 180k |
| Red | > 120 | ≥ 88% | 140.8k | > 200k |

Usable context remaining can independently raise the warning level. The session stays green when neither signal reaches yellow.

## Architecture

```
hooks/
  hooks.json              PostToolUse + Stop hook registration
  context-monitor.sh      Pressure tracker — scores, warns, checkpoints; also reports absolute real-context crossings
  coordinator-handoff.sh  Stop hook — T3 and BB handoff guidance at the absolute token threshold
lib/
  interpulse-lib.sh       Shared functions
skills/
  pressure/SKILL.md       Pressure dashboard skill
```

Session state lives at `/tmp/interpulse-${SESSION_ID}.json` — ephemeral by design, since pressure resets each session.

## Ecosystem

interpulse was extracted from [intercheck](https://github.com/mistakeknot/intercheck), which now focuses exclusively on code quality (syntax validation + auto-formatting). The context monitoring concern is orthogonal to code quality, so they're better as separate installs.
