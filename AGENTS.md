# interpulse — Development Guide

## Canonical References
1. [`PHILOSOPHY.md`](./PHILOSOPHY.md) — direction for ideation and planning decisions.
2. `CLAUDE.md` — implementation details, architecture, testing, and release workflow.

> Cross-AI documentation for interpulse. Works with Claude Code, Codex CLI, and other AI coding tools.

## Quick Reference

| Item | Value |
|------|-------|
| Repo | `https://github.com/mistakeknot/interpulse` |
| Namespace | `interpulse:` |
| Manifest | `.claude-plugin/plugin.json` |
| Components | 1 skill, 0 commands, 0 agents, 2 hooks (PostToolUse, Stop), 2 scripts |
| License | MIT |

### Release workflow
```bash
scripts/bump-version.sh <version>   # bump, commit, push, publish
```

## Overview

**interpulse** is a session context pressure monitor with dual-threshold awareness — combines heuristic pressure tracking (tool calls + time decay + token estimation) with real context window remaining percentage from Claude Code. Debounces warnings to avoid spam, with severity escalation bypass.

**Problem:** Claude Code sessions accumulate context silently. By the time you notice degradation, you've lost important context to compaction. No early warning system.

**Solution** — PostToolUse takes the higher of the transcript pressure band and the usable context warning level. If transcript usage is unavailable, estimated tokens and weighted tool activity determine pressure. The hook normalizes Claude Code's `context_window.remaining_percentage` for the 16.5% autocompact buffer. Debounce starts at 5 calls and doubles on persistent warnings up to 80 calls, with severity escalation bypassing debounce.

A third, independent signal tracks REAL transcript context against a fixed ABSOLUTE token threshold (default 100000, the `INTERPULSE_COORD_CONTEXT_DEFAULT` constant in `lib/interpulse-lib.sh`), because a large window can delay percentage-based warnings. `hooks/context-monitor.sh` reports crossings of that absolute threshold (once per 25k-token band) alongside its existing heuristic bands. A Stop hook, `hooks/coordinator-handoff.sh`, uses the same absolute threshold and the same measurement function to decide whether to advise a T3 thread or BB worker, or block a BB coordinator.

**Plugin Type:** Claude Code skill + hook plugin
**Current Version:** 0.1.15

## Architecture

```
interpulse/
├── .claude-plugin/
│   └── plugin.json               # 1 skill
├── skills/
│   └── pressure/SKILL.md         # Pressure dashboard
├── hooks/
│   ├── hooks.json                # PostToolUse + Stop registration
│   ├── context-monitor.sh        # Pressure tracker with warn/checkpoint logic + absolute real-context reporting
│   └── coordinator-handoff.sh    # Stop hook: T3 and BB handoff guidance at an absolute token threshold
├── lib/
│   └── interpulse-lib.sh         # Shared state management + transcript token measurement
├── scripts/
│   ├── bump-version.sh
│   └── validate-gitleaks-waivers.sh
├── tests/
│   ├── pyproject.toml
│   ├── structural/
│   ├── shell/                    # bats tests for the hooks (coordinator-handoff, context-monitor abs extension)
│   └── fixtures/coordinator-handoff/
├── CLAUDE.md
├── AGENTS.md                     # This file
├── PHILOSOPHY.md
├── README.md
└── LICENSE
```

## Dual-Threshold Model

Level = max(pressure_level, context_level) — either metric can trigger warnings.

### Pressure and token thresholds

| Parameter | Value |
|-----------|-------|
| Standard tool call | +1.0 pressure |
| Heavy tool calls (Read, Grep, Task, WebFetch, WebSearch) | +1.5 pressure |
| Idle decay | -0.5 per 10 minutes |
| Token estimate | cumulative tool output length / 4 |

The latest positive transcript token count alone sets the pressure band, even after compaction. Only when the transcript provides no positive count does the monitor use the higher band from estimated tokens and the activity score.

Set `CLAUDE_CODE_AUTO_COMPACT_WINDOW` to a decimal token count of at least 10,000 with up to 17 significant digits. Round each percentage up to a whole token. An unset or invalid window uses the fixed limits below.

| Band | Fallback score | Window used | At 160k | Fixed fallback |
|------|----------------|-------------|---------|----------------|
| Yellow | > 60 | ≥ 60% | 96k | > 150k |
| Orange | > 90 | ≥ 75% | 120k | > 180k |
| Red | > 120 | ≥ 88% | 140.8k | > 200k |

Usable context remaining can independently raise the warning level. The session stays green when neither signal reaches yellow.

### Context Thresholds (ground truth)

Reads `context_window.remaining_percentage` from PostToolUse stdin JSON and normalizes for Claude Code's 16.5% autocompact buffer. Falls back to pressure-only when absent.

| Zone | Usable Remaining | Example Raw % | Action |
|------|-----------------|---------------|--------|
| Green | ≥ 35% | > 46% | Normal |
| Yellow | < 35% | <= 46% | Warning |
| Orange | < 20% | <= 33% | Strong warning |
| Red | < 10% | <= 25% | Auto-checkpoint |

### Debounce

- Initially 5 tool calls minimum between repeated warnings at the same level
- Severity escalation (e.g., yellow→orange, orange→red) bypasses debounce and fires immediately
- Debounce state stored at `/tmp/interpulse-debounce-${SESSION_ID}.json`

Both hooks ignore payloads with a nonempty `agent_id` so subagents cannot consume a parent session's warnings or handoff notices. A named main agent can have `agent_type` alone.

PostToolUse sends model-visible guidance through `hookSpecificOutput.additionalContext`. Stop displays `systemMessage` advisories to the operator. When `T3CODE_THREAD_ID` is set, it takes precedence over `BB_THREAD_ID`. T3 gets checkpoint and optional rotation advice without a BB lookup or block.

### Absolute Real-Context Threshold (independent of the two signals above)

`hooks/context-monitor.sh` (PostToolUse) and `hooks/coordinator-handoff.sh` (Stop) both measure the REAL transcript context via `lib/interpulse-lib.sh`'s `_ip_transcript_tokens` — the last main-chain assistant record's `input_tokens + cache_creation_input_tokens + cache_read_input_tokens` — and compare it against a fixed **absolute** token count (`INTERPULSE_COORD_CONTEXT_TOKENS`, default 100000 from `INTERPULSE_COORD_CONTEXT_DEFAULT` in `lib/interpulse-lib.sh`), never a percentage of the window. This is deliberate: on a 1M-token model, 150k real tokens is only ~15% used and never trips the percentage-based bands above.

- `context-monitor.sh` reports a crossing once per 25k-token band as `additionalContext`, independent of (and in addition to) its heuristic pressure/context-window level — it can fire while the heuristic level is still green.
- `coordinator-handoff.sh` (Stop) makes this a `{"decision":"block", ...}` for a bb **coordinator** thread (marked via `bb handoff coordinator status --self --json`, or has non-archived children), and an advisory `systemMessage` for a **worker** thread. Blocking re-fires once per 25k-token band past the threshold (counted from zero, so 100k, 125k, 150k, …), not on every Stop. A coordinator with rotation enabled at any rotate-at of at least 2x its seed is trusted whatever the value (even above the threshold) and stays silent until context is 25k past it; a rotate-at below 2x the seed, or rotation disabled or missing, is still advised.
- A coordinator's directive is only ever `bb handoff coordinator enable --self --rotate-at N`, with N = max(threshold, 2x the marking's `seedTokens`): bb declines to rotate below 2x the seed ("threshold-below-seed") and otherwise rotates on idle. The hook never advises `--replace` or a model, and stays silent on the vizier thread (title starts "Masaq' | vizier"). A coordinator already enabled at a valid N is silent for the first 25k-token band, then gets a non-blocking note.
- State (the per-session band file) is written only after a full determination completes for that Stop — never before or during a bb lookup that outcome depends on — so a transient bb failure never freezes a band as "checked" for the rest of its 25k tokens. See the header comment in `hooks/coordinator-handoff.sh` for the full rationale.

## Session State

Ephemeral file at `/tmp/interpulse-${SESSION_ID}.json`:
```json
{"calls": 0, "last_call_ts": 0, "pressure": 0.0, "heavy_calls": 0, "est_tokens": 0}
```

Resets each session by design — pressure tracking is session-scoped.

## Interband Payload

Written to `~/.interband/interpulse/pressure/${SESSION_ID}.json` for statusline and other consumers:
```json
{"level": "yellow", "pressure": 65.5, "est_tokens": 155000, "ts": 1741318800, "context_usable": 30, "context_raw": 41.5}
```

`context_usable` and `context_raw` are only present when `context_window.remaining_percentage` is available. The `level` field uses the pre-debounce severity so consumers always see the raw signal.

## Component Conventions

### Shared Library
`lib/interpulse-lib.sh` provides:
- `_ip_session_id`, `_ip_state_file`, `_ip_read_state`, `_ip_write_state` — session state management
- `_ip_context_remaining` — extract `context_window.remaining_percentage` from hook stdin JSON
- `_ip_normalize_usable_context` — normalize raw % to usable % (accounting for 16.5% buffer)
- `_ip_context_level` — map usable remaining % to severity level
- `_ip_max_level` — return the higher severity of two levels
- `_ip_transcript_path` — extract `transcript_path` from hook stdin JSON
- `_ip_transcript_tokens` — real transcript context tokens + model, from a bounded tail read; shared by both hooks so they always agree on the same absolute number
- `_ip_absolute_band` — 25k-token band index above a fixed threshold (empty when below it)

Guards against double-loading. Sourced by both hooks and skill scripts.

### Hooks
- `hooks/context-monitor.sh` — PostToolUse hook, fires on `Edit|Write|Bash|Task|NotebookEdit|MultiEdit`. Timeout: 5s.
- `hooks/coordinator-handoff.sh` — Stop hook. Timeout: 10s.

Both registered in `hooks/hooks.json` (separate from plugin.json).

## Integration Points

| Tool | Relationship |
|------|-------------|
| intercheck | interpulse extracted from intercheck; intercheck now focuses on code quality |
| interspect | interspect monitors routing quality; interpulse monitors context pressure (complementary) |

## Testing

```bash
cd tests && uv run pytest -q     # structural tests
bats tests/shell/*.bats          # hook behavior tests (coordinator-handoff, context-monitor abs extension)
```

## Known Constraints

- Pressure thresholds are heuristic. Actual compaction also depends on message structure.
- Context thresholds use ground truth when available, but `context_window.remaining_percentage` may be absent in subagents or older Claude Code versions
- Session state is ephemeral (`/tmp/`) — no cross-session pressure history
- Extracted from intercheck; context monitoring is orthogonal to code quality
