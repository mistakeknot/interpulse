---
name: pressure
description: Deprecated compatibility shim redirecting to interstat:aleph-cost (pressure mode) — session context pressure dashboard.
---

# Interpulse Pressure (Compatibility Shim)

> **Deprecated:** `interpulse:pressure` has been consolidated into **`interstat:aleph-cost`** (`pressure` mode). Load and follow `interstat:aleph-cost` instead. Interpulse hooks remain active in this plugin.

## Minimal Inline Fallback

Use the latest positive transcript count (`real_context_tokens` in the session’s interband pressure payload) alone to determine the pressure band.

Only if no positive measurement is available, read `/tmp/interpulse-${SESSION_ID}.json`. If absent, report no interpulse data. Take the higher band from `est_tokens` (label it as an estimate) and the activity score `pressure` (>60 yellow, >90 orange, >120 red).

With `CLAUDE_CODE_AUTO_COMPACT_WINDOW` set to a decimal count of at least 10,000 tokens and at most 17 significant digits, yellow, orange and red start at 60%, 75% and 88% respectively, rounded up (96k, 120k and 140.8k at 160k). An unset or invalid window uses strictly greater than 150k, 180k and 200k respectively.

PostToolUse sends model-visible guidance through `hookSpecificOutput.additionalContext`. Stop displays `systemMessage` advisories to the operator. When `T3CODE_THREAD_ID` is set, it takes precedence over `BB_THREAD_ID`. T3 gets checkpoint and optional rotation advice without a BB lookup or block. In BB sessions the Stop hook can block coordinators and advises workers.
