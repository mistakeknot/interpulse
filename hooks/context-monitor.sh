#!/usr/bin/env bash
# Context monitor — tracks session pressure via tool call count, time decay,
# heavy call weighting, cumulative token estimation, AND real context window
# remaining_percentage (when available from Claude Code).
#
# Dual-threshold: level = max(pressure_level, context_level)
#   Pressure thresholds use measured transcript tokens when available.
#   Otherwise use the higher band from estimated tokens and activity score.
#     Yellow : tokens >= 60% of compact window (legacy > 150k), fallback score > 60
#     Orange : tokens >= 75% of compact window (legacy > 180k), fallback score > 90
#     Red    : tokens >= 88% of compact window (legacy > 200k), fallback score > 120
#   Context thresholds (ground truth, normalized for 16.5% autocompact buffer):
#     Green  : usable >= 35%
#     Yellow : usable < 35%
#     Orange : usable < 20%
#     Red    : usable < 10%
#
# Repeated warnings start 5 calls apart and back off to 80 by doubling the gap.
# Escalation fires immediately. Absolute notices fire once per 25k-token band.
#
# ABSOLUTE real-context tracking (added alongside the two heuristic signals
# above, neither of which it replaces): both percentage-based thresholds
# scale with the model's context WINDOW SIZE, so on a 1M-token model a
# genuinely large coordinator burn (e.g. 150k real tokens) is still only
# ~15% used and never reaches even Yellow. hooks/coordinator-handoff.sh (the
# Stop hook) makes its blocking/advisory decision on a fixed ABSOLUTE token
# count instead (default INTERPULSE_COORD_CONTEXT_DEFAULT in lib/interpulse-lib.sh, overridable
# with INTERPULSE_COORD_CONTEXT_TOKENS). This
# monitor now ALSO measures that same absolute number from the transcript
# (via lib/interpulse-lib.sh's _ip_transcript_tokens, the identical function
# the Stop hook uses, so both mechanisms agree on the same figure) and
# reports it once per 25k-token band past the threshold -- as an
# additionalContext note, same as the existing heuristic warnings, never a
# block (PostToolUse has no coordinator/worker distinction to make; that
# decision belongs to the Stop hook). Reported independently of the
# pressure/context bands above: a session can be RED on tokens 1 & 2 while
# still green here (small window, low absolute count) or green above while
# past the absolute threshold here (huge window, six-figure real count).
set -uo pipefail
trap 'exit 0' ERR

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
source "$SCRIPT_DIR/lib/interpulse-lib.sh"

INPUT=$(cat)
# Subagents share the parent's session and transcript. Named main agents
# can also have agent_type, but only subagents have a nonempty agent_id.
jq -e '(.agent_id // "") != ""' <<<"$INPUT" >/dev/null 2>&1 && exit 0
SID=$(_ip_session_id "$INPUT")
[[ -z "$SID" ]] && exit 0

TOOL=$(echo "$INPUT" | jq -r '.tool_name // empty' 2>/dev/null)
OUTPUT_LEN=$(echo "$INPUT" | jq -r '
  .tool_response // .tool_output // ""
  | if type == "string" then length else (tojson | length) end' 2>/dev/null || echo 0)

# --- Absolute real-context measure (same function, same threshold, as the
#     Stop hook) ---
TRANSCRIPT_PATH=$(_ip_transcript_path "$INPUT")
REAL_RESULT="$(_ip_transcript_tokens "$TRANSCRIPT_PATH")"
REAL_TOKENS="${REAL_RESULT%% *}"
[[ "$REAL_TOKENS" =~ ^[0-9]+$ ]] || REAL_TOKENS=0
ABS_THRESHOLD="$(_ip_coord_threshold)" || ABS_THRESHOLD="$INTERPULSE_COORD_CONTEXT_DEFAULT"
ABS_BAND="$(_ip_absolute_band "$REAL_TOKENS" "$ABS_THRESHOLD")"
ABS_CROSSED=false
[[ -n "$ABS_BAND" ]] && ABS_CROSSED=true

# Band-throttle state dir: the same per-user directory the Stop hook uses
# (INTERPULSE_COORD_STATE_DIR, default ~/.interpulse/coordinator-handoff),
# NOT a predictable /tmp path (P3: a world-writable /tmp/interpulse-absband-
# $SID path can be pre-created as a symlink by another user on a shared
# host, redirecting this write). Created 0700; a symlink there is refused
# rather than followed. If the dir can't be made usable, the band-throttle
# optimization is skipped entirely for this call (ABS_BAND_FILE unset) --
# mirroring the Stop hook's STATE_WRITABLE=false pattern -- rather than
# falling back to /tmp, which would silently reintroduce the same issue.
_ipm_state_dir="${INTERPULSE_COORD_STATE_DIR:-$HOME/.interpulse/coordinator-handoff}"
ABS_BAND_FILE=""
if [[ -L "$_ipm_state_dir" ]]; then
  : # refuse a symlinked state dir; ABS_BAND_FILE stays unset
elif mkdir -p -m 0700 "$_ipm_state_dir" 2>/dev/null; then
  SAFE_ABS_SID="$(printf '%s' "$SID" | tr '/:' '__')"
  ABS_BAND_FILE="$_ipm_state_dir/${SAFE_ABS_SID}.absband"
fi

# Report at most once per 25k-token band past the threshold, same as the
# Stop hook's band throttle, so this doesn't re-warn on every single tool
# call once past the threshold.
ABS_NOTE=""
if [[ "$ABS_CROSSED" == true ]]; then
  PREV_ABS_BAND=""
  if [[ -f "$ABS_BAND_FILE" ]]; then
    # P2-3: never let a failing `cat` (unreadable file) reach the
    # script-wide ERR trap as the tail of an `&&` list -- that would
    # silence this note permanently instead of just once.
    PREV_ABS_BAND="$(cat "$ABS_BAND_FILE" 2>/dev/null)" || PREV_ABS_BAND=""
  fi
  if [[ "$PREV_ABS_BAND" != "$ABS_BAND" ]]; then
    if [[ -n "$ABS_BAND_FILE" ]]; then
      # Grouped so 2>/dev/null actually covers a failure to OPEN
      # "$ABS_BAND_FILE" for writing (e.g. a foreign-owned/unreadable band
      # file left over from a prior run): `cmd > "$f" 2>/dev/null` alone
      # applies redirects left-to-right, so a failed `> "$f"` open prints
      # its "Permission denied" straight to the real stderr before
      # `2>/dev/null` ever takes effect.
      { printf '%s' "$ABS_BAND" > "$ABS_BAND_FILE"; } 2>/dev/null || true
    fi
    ABS_NOTE="Real transcript context is ~${REAL_TOKENS} tokens, past the absolute handoff threshold of ${ABS_THRESHOLD} (independent of context-window percentage)."
    if [[ -n "${T3CODE_THREAD_ID:-}" ]]; then
      ABS_NOTE+=" $INTERPULSE_T3_GUIDANCE"
    else
      ABS_NOTE+=" Coordinator threads: run bb handoff coordinator enable --self --rotate-at N, with N at least ${ABS_THRESHOLD} and at least 2x the seedTokens shown by bb handoff coordinator status --self --json (bb declines a lower value); bb then rotates the thread on idle."
    fi
  fi
elif [[ -n "$ABS_BAND_FILE" ]]; then
  # P2-2: below threshold -- clear any stale band marker so climbing back
  # into the same band number later (e.g. after a /compact drop) isn't
  # suppressed by a band already marked "handled" before the drop.
  rm -f "$ABS_BAND_FILE" 2>/dev/null || true
fi

SF=$(_ip_state_file "$SID")
STATE=$(_ip_read_state "$SF")

NOW=$(date +%s)
LAST_TS=$(echo "$STATE" | jq -r '.last_call_ts // 0')
CALLS=$(echo "$STATE" | jq -r '.calls // 0')
PRESSURE=$(echo "$STATE" | jq -r '.pressure // 0')
HEAVY=$(echo "$STATE" | jq -r '.heavy_calls // 0')
EST_TOKENS=$(echo "$STATE" | jq -r '.est_tokens // 0')

# Time decay: 0.5 pressure points per 10 minutes of inactivity
DECAY=0
if [[ "$LAST_TS" -gt 0 ]]; then
  ELAPSED=$((NOW - LAST_TS))
  DECAY=$(awk "BEGIN{printf \"%.2f\", $ELAPSED / 600.0 * 0.5}" 2>/dev/null || echo "0")
fi

# Call weight: heavy tools consume more context
WEIGHT="1.0"
case "$TOOL" in
  Read|Grep|Task|WebFetch|WebSearch) WEIGHT="1.5"; HEAVY=$((HEAVY + 1)) ;;
esac

# Token estimate from tool output (1 token ~ 4 chars)
NEW_TOKENS=$((OUTPUT_LEN / 4))
EST_TOKENS=$((EST_TOKENS + NEW_TOKENS))

# Pressure update: decay old pressure, add new call weight
PRESSURE=$(awk "BEGIN{v=$PRESSURE - $DECAY; if(v<0)v=0; printf \"%.2f\", v + $WEIGHT}" 2>/dev/null || echo "$PRESSURE")
CALLS=$((CALLS + 1))

# Write updated state
NEW_STATE=$(jq -n \
  --argjson calls "$CALLS" \
  --argjson ts "$NOW" \
  --argjson pressure "$PRESSURE" \
  --argjson heavy "$HEAVY" \
  --argjson tokens "$EST_TOKENS" \
  '{calls:$calls, last_call_ts:$ts, pressure:$pressure, heavy_calls:$heavy, est_tokens:$tokens}')
_ip_write_state "$SF" "$NEW_STATE"

# First token in each band. Preserve strict > comparisons on legacy limits.
# Require at least 10,000 tokens. Limit to 17 significant decimal digits so
# multiplying by 88 fits signed 64-bit arithmetic. Round fractional tokens up.
YELLOW_AT=150001
ORANGE_AT=180001
RED_AT=200001
if [[ "${CLAUDE_CODE_AUTO_COMPACT_WINDOW:-}" =~ ^0*([1-9][0-9]{4,16})$ ]]; then
  WINDOW=$((10#${BASH_REMATCH[1]}))
  YELLOW_AT=$(( (WINDOW * 60 + 99) / 100 ))
  ORANGE_AT=$(( (WINDOW * 75 + 99) / 100 ))
  RED_AT=$(( (WINDOW * 88 + 99) / 100 ))
fi

# Both tool output and activity can stay high across compactions.
BAND_TOKENS=$EST_TOKENS
(( REAL_TOKENS > 0 )) && BAND_TOKENS=$REAL_TOKENS

PRESSURE_LEVEL=""
if (( BAND_TOKENS >= RED_AT )); then
  PRESSURE_LEVEL="red"
elif (( BAND_TOKENS >= ORANGE_AT )); then
  PRESSURE_LEVEL="orange"
elif (( BAND_TOKENS >= YELLOW_AT )); then
  PRESSURE_LEVEL="yellow"
fi
if (( REAL_TOKENS == 0 )); then
  SCORE_LEVEL=$(awk -v score="$PRESSURE" 'BEGIN {
    if (score > 120) print "red"
    else if (score > 90) print "orange"
    else if (score > 60) print "yellow"
  }')
  PRESSURE_LEVEL=$(_ip_max_level "$PRESSURE_LEVEL" "$SCORE_LEVEL")
fi

# Determine context-window threshold level (ground truth when available)
CONTEXT_REMAINING=$(_ip_context_remaining "$INPUT")
CONTEXT_USABLE=""
CONTEXT_LEVEL=""
if [[ -n "$CONTEXT_REMAINING" ]]; then
  CONTEXT_USABLE=$(_ip_normalize_usable_context "$CONTEXT_REMAINING")
  CONTEXT_LEVEL=$(_ip_context_level "$CONTEXT_USABLE")
fi

# Dual-threshold: take the higher severity
LEVEL=$(_ip_max_level "${PRESSURE_LEVEL:-}" "${CONTEXT_LEVEL:-}")

# Debounce: exponential backoff while a level PERSISTS; escalation bypasses.
#
# PERFORMANCE (fixed 2026-07-31, context-budget audit):
#   This was a flat 5-call debounce, which meant a session that reached a level
#   re-warned every 5 tool calls for the rest of its life. Measured across the
#   80 most recent transcripts: 4,362 emissions costing 222,765 est. tokens,
#   and 89% of them were RED (3,883 emissions / 205,062 est. tok) — not the
#   yellow steady state you would expect.
#
#   That is a feedback loop: each "context is nearly exhausted" warning
#   consumes the very context it is warning about, which raises pressure,
#   which triggers the next warning. The monitor was one of the largest
#   context consumers on the box, worst exactly when context was scarcest.
#
#   Repetition does not add information. If three RED warnings did not change
#   behaviour, the 776th will not either. So the gap now DOUBLES each time the
#   same level repeats — 5, 10, 20, 40, capped at 80 — while any escalation
#   (yellow→orange→red) still fires immediately at full urgency. First warnings
#   stay as loud as before; only the dead tail is removed.
DEBOUNCE_FILE="/tmp/interpulse-debounce-${SID}.json"
DEBOUNCE_CALLS=5
DEBOUNCE_GRACE=2   # warnings at a level that keep the original 5-call cadence
DEBOUNCE_MAX=80
if [[ -n "$LEVEL" ]]; then
  _ip_db_counter=0
  _ip_db_last_level=""
  _ip_db_warns=0
  if [[ -f "$DEBOUNCE_FILE" ]]; then
    _ip_db_counter=$(jq -r '.calls_since_warn // 0' "$DEBOUNCE_FILE" 2>/dev/null || echo 0)
    _ip_db_last_level=$(jq -r '.last_level // empty' "$DEBOUNCE_FILE" 2>/dev/null)
    _ip_db_warns=$(jq -r '.warns_at_level // 0' "$DEBOUNCE_FILE" 2>/dev/null || echo 0)
  fi
  _ip_db_counter=$((_ip_db_counter + 1))

  # Check for severity escalation (e.g., yellow→orange or orange→red)
  _ip_escalated=false
  if [[ -n "$_ip_db_last_level" && "$LEVEL" != "$_ip_db_last_level" ]]; then
    _ip_cur_num=0; _ip_last_num=0
    case "$LEVEL" in yellow) _ip_cur_num=1;; orange) _ip_cur_num=2;; red) _ip_cur_num=3;; esac
    case "$_ip_db_last_level" in yellow) _ip_last_num=1;; orange) _ip_last_num=2;; red) _ip_last_num=3;; esac
    [[ $_ip_cur_num -gt $_ip_last_num ]] && _ip_escalated=true
  fi

  # Escalation resets the backoff; a persisting level doubles the gap each warning.
  if [[ "$_ip_escalated" == "true" ]]; then
    _ip_db_warns=0
  fi
  # The first DEBOUNCE_GRACE warnings at a level keep the original 5-call
  # cadence — an operator acting on a RED warning should not have to wait
  # longer for the reminder than they used to. Only after that does the gap
  # start doubling, which is where the dead tail lives.
  _ip_db_shift=0
  if [[ "$_ip_db_warns" -gt "$DEBOUNCE_GRACE" ]]; then
    _ip_db_shift=$(( _ip_db_warns - DEBOUNCE_GRACE ))
    [[ "$_ip_db_shift" -gt 4 ]] && _ip_db_shift=4
  fi
  _ip_db_required=$(( DEBOUNCE_CALLS << _ip_db_shift ))
  [[ "$_ip_db_required" -gt "$DEBOUNCE_MAX" ]] && _ip_db_required="$DEBOUNCE_MAX"

  # Suppress warning if within the (backed-off) debounce window and not escalating
  if [[ "$_ip_db_counter" -lt "$_ip_db_required" && "$_ip_escalated" == "false" && -n "$_ip_db_last_level" ]]; then
    jq -n -c --argjson c "$_ip_db_counter" --arg l "${_ip_db_last_level}" \
      --argjson w "$_ip_db_warns" \
      '{calls_since_warn:$c, last_level:$l, warns_at_level:$w}' > "$DEBOUNCE_FILE" 2>/dev/null || true
    LEVEL=""  # suppress this warning
  else
    # Reset debounce counter — warning will fire, and the next gap gets longer
    jq -n -c --arg l "$LEVEL" --argjson w "$((_ip_db_warns + 1))" \
      '{calls_since_warn:0, last_level:$l, warns_at_level:$w}' > "$DEBOUNCE_FILE" 2>/dev/null || true
  fi
elif [[ -f "$DEBOUNCE_FILE" ]]; then
  # Below all thresholds — increment counter, keep tracking, and let the backoff
  # decay so a level re-entered after a calm stretch warns promptly again.
  _ip_db_counter=$(jq -r '.calls_since_warn // 0' "$DEBOUNCE_FILE" 2>/dev/null || echo 0)
  _ip_db_warns=$(jq -r '.warns_at_level // 0' "$DEBOUNCE_FILE" 2>/dev/null || echo 0)
  [[ "$_ip_db_warns" -gt 0 ]] && _ip_db_warns=$((_ip_db_warns - 1))
  jq -n -c --argjson c "$((_ip_db_counter + 1))" --arg l "$(jq -r '.last_level // empty' "$DEBOUNCE_FILE" 2>/dev/null)" \
    --argjson w "$_ip_db_warns" \
    '{calls_since_warn:$c, last_level:$l, warns_at_level:$w}' > "$DEBOUNCE_FILE" 2>/dev/null || true
fi

# Write pressure level to interband for statusline and other consumers
_ipm_ib_lib=""
_ipm_hooks_dir="$(cd "$(dirname "$0")" && pwd)"
_ipm_repo_root="$(git -C "$_ipm_hooks_dir" rev-parse --show-toplevel 2>/dev/null || true)"
for _ipm_ib_candidate in \
    "${INTERBAND_LIB:-}" \
    "${_ipm_hooks_dir}/../../../infra/interband/lib/interband.sh" \
    "${_ipm_hooks_dir}/../../../interband/lib/interband.sh" \
    "${_ipm_repo_root}/../interband/lib/interband.sh" \
    "${HOME}/.local/share/interband/lib/interband.sh"; do
  [[ -n "$_ipm_ib_candidate" && -f "$_ipm_ib_candidate" ]] && _ipm_ib_lib="$_ipm_ib_candidate" && break
done

if [[ -n "$_ipm_ib_lib" ]]; then
  source "$_ipm_ib_lib" || true

  _ipm_ib_ctx_args=()
  if [[ -n "${CONTEXT_USABLE:-}" ]]; then
    _ipm_ib_ctx_args+=(--argjson context_usable "$CONTEXT_USABLE")
  fi
  if [[ -n "${CONTEXT_REMAINING:-}" ]]; then
    _ipm_ib_ctx_args+=(--argjson context_raw "$CONTEXT_REMAINING")
  fi
  # Use the pre-debounce level for interband (consumers want raw severity, not debounced)
  _ipm_ib_raw_level=$(_ip_max_level "${PRESSURE_LEVEL:-}" "${CONTEXT_LEVEL:-}")
  _ipm_ib_payload=$(jq -n -c \
    --arg level "${_ipm_ib_raw_level:-green}" \
    --argjson pressure "$PRESSURE" \
    --argjson est_tokens "$EST_TOKENS" \
    --argjson ts "$NOW" \
    --argjson real_context_tokens "$REAL_TOKENS" \
    --argjson real_context_threshold "$ABS_THRESHOLD" \
    --argjson real_context_threshold_crossed "$([[ "$ABS_CROSSED" == true ]] && echo true || echo false)" \
    "${_ipm_ib_ctx_args[@]}" \
    '{level:$level, pressure:$pressure, est_tokens:$est_tokens, ts:$ts, real_context_tokens:$real_context_tokens, real_context_threshold:$real_context_threshold, real_context_threshold_crossed:$real_context_threshold_crossed} + (if $ARGS.named | has("context_usable") then {context_usable:$ARGS.named.context_usable} else {} end) + (if $ARGS.named | has("context_raw") then {context_raw:$ARGS.named.context_raw} else {} end)')
  _ipm_ib_file=$(interband_path "interpulse" "pressure" "$SID" 2>/dev/null) || _ipm_ib_file=""
  if [[ -n "$_ipm_ib_file" ]]; then
    interband_write "$_ipm_ib_file" "interpulse" "context_pressure" "$SID" "$_ipm_ib_payload" 2>/dev/null || true
    interband_prune_channel "interpulse" "pressure" 2>/dev/null || true
  fi
fi

# Claude Code delivers PostToolUse guidance to the model in hookSpecificOutput.
emit_context() {
  jq -n --arg msg "$1" '{hookSpecificOutput:{hookEventName:"PostToolUse",additionalContext:$msg}}'
}

# Only emit output when a threshold is crossed
case "$LEVEL" in
  red)
    CHECKPOINT="/tmp/interpulse-checkpoint-${SID}.md"
    {
      echo "# Session Checkpoint (auto-generated)"
      echo "Session: $SID"
      echo "Pressure: $PRESSURE | Context tokens: ~${BAND_TOKENS}"
      [[ -n "${CONTEXT_USABLE:-}" ]] && echo "Context window: ${CONTEXT_USABLE}% usable remaining (raw: ${CONTEXT_REMAINING}%)"
      echo "Tool calls: $CALLS ($HEAVY heavy)"
      echo "Time: $(date -Iseconds)"
    } > "$CHECKPOINT"
    _ipm_ctx_detail=""
    [[ -n "${CONTEXT_USABLE:-}" ]] && _ipm_ctx_detail=", context: ${CONTEXT_USABLE}% usable remaining"
    _ipm_abs_suffix=""
    [[ -n "$ABS_NOTE" ]] && _ipm_abs_suffix=" ${ABS_NOTE}"
    emit_context "Context is near exhaustion (pressure: $PRESSURE, ~${BAND_TOKENS} tokens${_ipm_ctx_detail}). Checkpoint written to $CHECKPOINT. Commit your work and wrap up NOW.${_ipm_abs_suffix}"
    ;;
  orange)
    # Smart checkpoint: signal intermem via interband at orange pressure
    _ipm_checkpoint_msg=""
    _ipm_last_checkpoint="/tmp/interpulse-intermem-checkpoint-${SID}"
    _ipm_cp_lock="/tmp/interpulse-cp-lock-${SID}"
    if [[ ! -f "$_ipm_last_checkpoint" || $(( NOW - $(stat -c %Y "$_ipm_last_checkpoint" 2>/dev/null || stat -f %m "$_ipm_last_checkpoint" 2>/dev/null || echo 0) )) -gt 900 ]]; then
      if mkdir "$_ipm_cp_lock" 2>/dev/null; then
        touch "$_ipm_last_checkpoint" 2>/dev/null || true
        rmdir "$_ipm_cp_lock" 2>/dev/null || true
        if [[ -n "${_ipm_ib_lib:-}" ]]; then
          _ipm_cp_payload=$(jq -n -c --argjson ts "$NOW" '{"trigger":"orange_pressure","ts":$ts}')
          _ipm_cp_file=$(interband_path "interpulse" "checkpoint" "$SID" 2>/dev/null) || _ipm_cp_file=""
          if [[ -n "$_ipm_cp_file" ]]; then
            interband_write "$_ipm_cp_file" "interpulse" "checkpoint_needed" "$SID" "$_ipm_cp_payload" 2>/dev/null || true
            interband_prune_channel "interpulse" "checkpoint" 2>/dev/null || true
            _ipm_checkpoint_msg=" Consider synthesizing session memory before continuing."
          fi
        fi
      fi
    fi
    _ipm_ctx_detail=""
    [[ -n "${CONTEXT_USABLE:-}" ]] && _ipm_ctx_detail=", context: ${CONTEXT_USABLE}% usable remaining"
    _ipm_abs_suffix=""
    [[ -n "$ABS_NOTE" ]] && _ipm_abs_suffix=" ${ABS_NOTE}"
    emit_context "Context pressure is high (pressure: $PRESSURE, ~${BAND_TOKENS} tokens${_ipm_ctx_detail}). Finish current work and commit. Avoid launching new subagents.${_ipm_checkpoint_msg}${_ipm_abs_suffix}"
    ;;
  yellow)
    _ipm_ctx_detail=""
    [[ -n "${CONTEXT_USABLE:-}" ]] && _ipm_ctx_detail=", context: ${CONTEXT_USABLE}% usable remaining"
    _ipm_abs_suffix=""
    [[ -n "$ABS_NOTE" ]] && _ipm_abs_suffix=" ${ABS_NOTE}"
    emit_context "Context pressure is moderate (pressure: $PRESSURE, ~${BAND_TOKENS} tokens${_ipm_ctx_detail}). Consider wrapping up current task before starting new ones.${_ipm_abs_suffix}"
    ;;
esac

# Heuristic level is green (or was suppressed by debounce), but the real
# transcript context has crossed the absolute handoff threshold in a NEW
# band this call -- report it on its own rather than staying silent just
# because the percentage-based signal hasn't caught up yet (the whole point
# of tracking this separately: it fires on a 1M-context session where the
# percentage signal may never fire at all).
if [[ -z "$LEVEL" && -n "$ABS_NOTE" ]]; then
  emit_context "$ABS_NOTE"
fi
