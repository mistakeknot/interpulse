---
name: pressure
description: Deprecated compatibility shim redirecting to interstat:aleph-cost (pressure mode) — session context pressure dashboard.
---

# Interpulse Pressure (Compatibility Shim)

> **Deprecated:** `interpulse:pressure` has been consolidated into **`interstat:aleph-cost`** (`pressure` mode). Load and follow `interstat:aleph-cost` instead. Interpulse hooks remain active in this plugin.

## Minimal Inline Fallback

Read `/tmp/interpulse-${SESSION_ID}.json`. If absent, report no interpulse data. Compare `pressure` with the score limits of >60 (yellow), >90 (orange) and >120 (red). Report the higher severity across score and token bands.

Use the latest positive transcript token count, falling back to the cumulative tool output estimate (characters divided by four). With `CLAUDE_CODE_AUTO_COMPACT_WINDOW` set to a decimal count of at least 10,000 tokens and at most 17 significant digits, yellow, orange and red start at 60%, 75% and 88% respectively, rounded up (96k, 120k and 140.8k at 160k). An unset or invalid window uses strictly greater than 150k, 180k and 200k respectively. Look for `real_context_tokens` in the current session’s interband pressure payload. Label `est_tokens` from session state as an estimate when using it.

PostToolUse sends model-visible guidance through `hookSpecificOutput.additionalContext`. Stop displays `systemMessage` advisories to the operator. When `T3CODE_THREAD_ID` is set, it takes precedence over `BB_THREAD_ID`. T3 gets checkpoint and optional rotation advice without a BB lookup or block. In BB sessions the Stop hook can block coordinators and advises workers.
