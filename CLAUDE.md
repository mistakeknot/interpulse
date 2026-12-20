# Interpulse

Session context monitoring — dual-threshold pressure tracking with context window awareness, debounce, and auto-checkpointing.

## Hooks

- `hooks/context-monitor.sh` (PostToolUse) checks transcript usage and usable context remaining. Repeated warnings start five calls apart and back off to 80 calls. Escalation bypasses debounce. Red writes a checkpoint. Absolute handoff notes fire independently.
- `hooks/coordinator-handoff.sh` (Stop) — nudges bb coordinator/worker threads to hand off once REAL transcript context crosses an absolute token threshold (default 100000, not a percentage of the model's window). Coordinators (bb-marked, or holding non-archived children) get a blocking `{"decision":"block",...}` naming the `bb handoff coordinator enable --self --rotate-at N` command (N = max(threshold, 2x seed)); workers get an advisory `systemMessage`. Fires once per 25k-token band past the threshold.

PostToolUse sends model-visible guidance through `hookSpecificOutput.additionalContext`. Stop displays `systemMessage` advisories to the operator. When `T3CODE_THREAD_ID` is set, it takes precedence over `BB_THREAD_ID`. T3 gets checkpoint and optional rotation advice without a BB lookup or block.

## State

- Session state: `/tmp/interpulse-${SESSION_ID}.json` — call count, pressure score, estimated tokens, heavy call count.
- Debounce state: `/tmp/interpulse-debounce-${SESSION_ID}.json` — calls since last warning, last severity level.
- Band files live under `INTERPULSE_COORD_STATE_DIR` (default `~/.interpulse/coordinator-handoff`). PostToolUse uses `${SESSION_ID}.absband`. Stop uses separate `.band` and `.t3.band` files and clears both below the threshold.

## Skill

- `/interpulse:pressure` — Show current session pressure dashboard.

## Dual-Threshold Model

Level = max(pressure_level, context_level) — either metric can trigger warnings.

**Activity score fallback**
- Each tool call adds 1.0 (or 1.5 for Read/Grep/Task/WebFetch/WebSearch)
- Pressure decays 0.5 per 10 minutes of inactivity
- Scores above 60, 90 and 120 correspond to yellow, orange and red respectively.

The latest positive transcript token count alone sets the pressure band. Only when unavailable, take the higher band from the activity score and estimated tokens (cumulative tool output characters divided by four).

With `CLAUDE_CODE_AUTO_COMPACT_WINDOW` set to a decimal count of at least 10,000 tokens and at most 17 significant digits, yellow, orange and red start at 60%, 75% and 88% respectively, rounded up (96k, 120k and 140.8k at 160k). An unset or invalid window uses strictly greater than 150k, 180k and 200k respectively.

**Context thresholds (ground truth, normalized for 16.5% autocompact buffer):**
- Usable context below 35%, 20% and 10% triggers yellow, orange and red respectively.
- Uses the pressure band alone when `context_window` is absent. Both hooks skip subagent payloads with a nonempty `agent_id`.

## Absolute Real-Context Threshold

A large context window can delay percentage-based warnings. `_ip_transcript_tokens` (in `lib/interpulse-lib.sh`) measures the real transcript context the same way for both hooks — the last main-chain assistant record's `input_tokens + cache_creation_input_tokens + cache_read_input_tokens` — and both hooks compare that to the same fixed absolute threshold, `INTERPULSE_COORD_CONTEXT_TOKENS` (default 100000, the `INTERPULSE_COORD_CONTEXT_DEFAULT` constant in `lib/interpulse-lib.sh`), banded every 25k tokens (counted from zero, so 100k, 125k, 150k, …). `context-monitor.sh` reports it without blocking. `coordinator-handoff.sh` uses it for T3 advisories and BB handoff decisions.
