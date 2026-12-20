#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
# PostToolUse pressure bands and independent absolute handoff guidance.

setup() {
    HOOK="$BATS_TEST_DIRNAME/../../hooks/context-monitor.sh"
    FIXTURES="$BATS_TEST_DIRNAME/../fixtures/coordinator-handoff"
    SID="cm-abs-$$-$RANDOM"
    unset CLAUDE_CODE_AUTO_COMPACT_WINDOW T3CODE_THREAD_ID BB_THREAD_ID
    unset INTERPULSE_COORD_CONTEXT_TOKENS
    export HOME="$BATS_TEST_TMPDIR"

    # Band-throttle state now lives under INTERPULSE_COORD_STATE_DIR (P2-3
    # hardening: a predictable /tmp path is symlink-attackable on a shared
    # host), the same directory hooks/coordinator-handoff.sh uses. Point it
    # at a private per-test dir rather than the real default
    # ~/.interpulse/coordinator-handoff.
    STATE_DIR="$(mktemp -d)"
    export INTERPULSE_COORD_STATE_DIR="$STATE_DIR"

    STATE_FILE="/tmp/interpulse-${SID}.json"
    DEBOUNCE_FILE="/tmp/interpulse-debounce-${SID}.json"
    ABS_BAND_FILE="$STATE_DIR/${SID}.absband"
    CHECKPOINT_FILE="/tmp/interpulse-checkpoint-${SID}.md"
    rm -f "$STATE_FILE" "$DEBOUNCE_FILE" "$ABS_BAND_FILE" "$CHECKPOINT_FILE"
}

teardown() {
    rm -f "$STATE_FILE" "$DEBOUNCE_FILE" "$CHECKPOINT_FILE" \
        "/tmp/interpulse-intermem-checkpoint-${SID}"
    rm -rf "$STATE_DIR"
}

hook_input() {  # $1 = transcript path (or empty), $2 = tool_response length filler
    local transcript_arg=()
    [[ -n "${1:-}" ]] && transcript_arg=(--arg t "$1")
    jq -n "${transcript_arg[@]}" --arg sid "$SID" --arg out "${2:-x}" \
        '{session_id: $sid, tool_name: "Bash", hook_event_name: "PostToolUse", tool_response: $out} + (if $ARGS.named | has("t") then {transcript_path: $ARGS.named.t} else {} end)'
}

# Same as hook_input but reads a large tool_response from a file (--rawfile),
# avoiding an ARG_MAX failure from a very long --arg value.
hook_input_big_output() {  # $1 = transcript path, $2 = tool_response file
    jq -n --arg t "$1" --arg sid "$SID" --rawfile out "$2" \
        '{session_id: $sid, tool_name: "Bash", hook_event_name: "PostToolUse", tool_response: $out, transcript_path: $t}'
}

model_context() {
    jq -er 'select(has("additionalContext") | not)
        | .hookSpecificOutput
        | select(.hookEventName == "PostToolUse")
        | .additionalContext | strings' <<<"$output"
}

@test "context-monitor: object and array tool_response use serialized length before legacy tool_output" {
    for response in '{"stdout":"abcdefgh"}' '["abcdefgh",123]'; do
        input="$(hook_input | jq --argjson r "$response" '.tool_response=$r | .tool_output="xxxx"')"
        rm -f "$STATE_FILE"
        run bash "$HOOK" <<< "$input"
        [ "$status" -eq 0 ]
        [ "$(jq -r .est_tokens "$STATE_FILE")" -eq "$(( ${#response} / 4 ))" ]
    done
}

@test "context-monitor: legacy tool_output is used when tool_response is absent" {
    run bash "$HOOK" <<< "$(hook_input | jq 'del(.tool_response) | .tool_output="abcdefgh"')"
    [ "$status" -eq 0 ]
    [ "$(jq -r .est_tokens "$STATE_FILE")" -eq 2 ]
}

@test "context-monitor: real tokens select and label all three 160k bands" {
    export CLAUDE_CODE_AUTO_COMPACT_WINDOW=160000
    for pair in "105k-sonnet:pressure is moderate" "130k-opus:pressure is high" "160k-sonnet:near exhaustion"; do
        fixture="${pair%%:*}"
        run bash "$HOOK" <<< "$(hook_input "$FIXTURES/$fixture.jsonl" "abcd")"
        [ "$status" -eq 0 ]
        msg="$(model_context)"
        [[ "$msg" == *"${pair#*:}"*"~${fixture%%k*}000 tokens)"*"Real transcript context"* ]]
    done
    [ -f "$CHECKPOINT_FILE" ]
}

@test "context-monitor: post-compaction 20k measurement overrides a stale 150k estimate" {
    export CLAUDE_CODE_AUTO_COMPACT_WINDOW=160000
    echo '{"est_tokens":150000}' > "$STATE_FILE"
    echo '{"type":"assistant","message":{"usage":{"input_tokens":20000}}}' > "$STATE_DIR/compact.jsonl"
    run bash "$HOOK" <<< "$(hook_input "$STATE_DIR/compact.jsonl" "abcd")"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ ! -e "$CHECKPOINT_FILE" ]
}

@test "context-monitor: activity scores warn only when transcript usage is unavailable" {
    export CLAUDE_CODE_AUTO_COMPACT_WINDOW=160000
    echo '{"type":"assistant","message":{"usage":{"input_tokens":20000}}}' > "$STATE_DIR/compact.jsonl"
    for pair in "125:near exhaustion" "95:pressure is high" "65:pressure is moderate"; do
        rm -f "$DEBOUNCE_FILE" "$CHECKPOINT_FILE"
        printf '{"pressure":%d}\n' "${pair%%:*}" > "$STATE_FILE"
        run bash "$HOOK" <<< "$(hook_input "$STATE_DIR/compact.jsonl")"
        [ "$status" -eq 0 ]
        [ -z "$output" ]
        [ ! -e "$CHECKPOINT_FILE" ]
        [ ! -e "$DEBOUNCE_FILE" ]

        run bash "$HOOK" <<< "$(hook_input "$STATE_DIR/missing.jsonl")"
        [ "$status" -eq 0 ]
        [[ "$(model_context)" == *"${pair#*:}"* ]]
    done
}

@test "context-monitor: subagent calls leave new and existing parent notices untouched" {
    export T3CODE_THREAD_ID=t3-test CLAUDE_CODE_AUTO_COMPACT_WINDOW=160000
    parent="$(hook_input "$FIXTURES/105k-sonnet.jsonl")"
    child="$(jq '. + {agent_id:"child", agent_type:"general-purpose"}' <<< "$parent")"
    run bash "$HOOK" <<< "$child"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ ! -e "$STATE_FILE" ]
    [ ! -e "$DEBOUNCE_FILE" ]
    [ ! -e "$ABS_BAND_FILE" ]

    run bash "$HOOK" <<< "$parent"
    [ "$status" -eq 0 ]
    [[ "$(model_context)" == *"pressure is moderate"*"freshContext=true"* ]]
    files=("$STATE_FILE" "$DEBOUNCE_FILE" "$ABS_BAND_FILE")
    before="$(cksum "${files[@]}")"
    run bash "$HOOK" <<< "$(hook_input "$FIXTURES/160k-sonnet.jsonl" | jq '.agent_id="child"')"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ "$(cksum "${files[@]}")" = "$before" ]
    [ ! -e "$CHECKPOINT_FILE" ]
}

@test "context-monitor: a named main agent still receives notices without an agent ID" {
    run bash "$HOOK" <<< "$(hook_input "$FIXTURES/105k-sonnet.jsonl" | jq '.agent_type="sample"')"
    [ "$status" -eq 0 ]
    [[ "$(model_context)" == *"Real transcript context"* ]]
}

@test "context-monitor: leading-zero absolute thresholds are decimal" {
    export INTERPULSE_COORD_CONTEXT_TOKENS=0130000
    run bash "$HOOK" <<< "$(hook_input "$FIXTURES/105k-sonnet.jsonl")"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    export INTERPULSE_COORD_CONTEXT_TOKENS=080000
    run bash "$HOOK" <<< "$(hook_input "$FIXTURES/95k-sonnet.jsonl")"
    [ "$status" -eq 0 ]
    [[ "$(model_context)" == *"threshold of 80000 "* ]]
}

# Seed cumulative estimates so a small tool call can exercise exact boundaries.
check_estimate() {
    printf '{"est_tokens":%d}\n' "$(($1 - 1))" > "$STATE_FILE"
    rm -f "$DEBOUNCE_FILE"
    run bash "$HOOK" <<< "$(hook_input "" "abcd")"
    [ "$status" -eq 0 ]
    [ "$(jq -r '.est_tokens' "$STATE_FILE")" = "$1" ]
    if [[ "$2" == green ]]; then
        [ -z "$output" ]
    else
        [[ "$(model_context)" == *"$2"* ]]
    fi
}

@test "context-monitor: 160k window warns at 60%, 75% and 88%" {
    export CLAUDE_CODE_AUTO_COMPACT_WINDOW=160000
    check_estimate 95999 green
    check_estimate 96000 "pressure is moderate"
    check_estimate 119999 "pressure is moderate"
    check_estimate 120000 "pressure is high"
    check_estimate 140799 "pressure is high"
    [ ! -e "$CHECKPOINT_FILE" ]
    check_estimate 140800 "near exhaustion"
    [ -f "$CHECKPOINT_FILE" ]
}

@test "context-monitor: bands scale with other decimal windows and round up" {
    export CLAUDE_CODE_AUTO_COMPACT_WINDOW=080001
    check_estimate 48000 green
    check_estimate 48001 "pressure is moderate"
    check_estimate 60001 "pressure is high"
    check_estimate 70401 "near exhaustion"
}

@test "context-monitor: unset window keeps strict legacy boundaries" {
    check_estimate 150000 green
    check_estimate 150001 "pressure is moderate"
    check_estimate 180000 "pressure is moderate"
    check_estimate 180001 "pressure is high"
    check_estimate 200000 "pressure is high"
    check_estimate 200001 "near exhaustion"
}

@test "context-monitor: empty, invalid, tiny and oversized windows use legacy bands" {
    for window in '' 0 9999 -1 160k 160000.0 100000000000000000 99999999999999999999999; do
        export CLAUDE_CODE_AUTO_COMPACT_WINDOW="$window"
        check_estimate 140800 green
        check_estimate 180001 "pressure is high"
        check_estimate 200001 "near exhaustion"
    done
}

@test "context-monitor: T3 guidance respects the independent real-token override" {
    export T3CODE_THREAD_ID=t3-test CLAUDE_CODE_AUTO_COMPACT_WINDOW=160000
    export INTERPULSE_COORD_CONTEXT_TOKENS=125000
    run bash "$HOOK" <<< "$(hook_input "$FIXTURES/105k-sonnet.jsonl")"
    [ "$status" -eq 0 ]
    msg="$(model_context)"
    [[ "$msg" == *"pressure is moderate"* ]]
    [[ "$msg" != *"t3_thread_send"* ]]
    run bash "$HOOK" <<< "$(hook_input "$FIXTURES/130k-opus.jsonl")"
    [ "$status" -eq 0 ]
    msg="$(model_context)"
    [[ "$msg" == *125000*checkpoint*"the coordinating thread"*'t3_thread_send(threadId='*'message='*'mode="queue", freshContext=true)'* ]]
    [[ "$msg" != *"bb handoff"* ]]
}

@test "context-monitor: T3 wins over an inherited BB ID even without band storage" {
    export T3CODE_THREAD_ID=t3-test BB_THREAD_ID=thr_test
    export INTERPULSE_COORD_STATE_DIR="$STATE_DIR/file"
    touch "$INTERPULSE_COORD_STATE_DIR"
    run bash "$HOOK" <<< "$(hook_input "$FIXTURES/105k-sonnet.jsonl")"
    [ "$status" -eq 0 ]
    [[ "$output" == *"freshContext=true"* ]]
    [[ "$output" != *"bb handoff"* ]]
}

@test "context-monitor: BB guidance keeps the seed floor and idle rotation" {
    export BB_THREAD_ID=thr_test CLAUDE_CODE_AUTO_COMPACT_WINDOW=160000
    run bash "$HOOK" <<< "$(hook_input "$FIXTURES/105k-sonnet.jsonl")"
    [ "$status" -eq 0 ]
    [[ "$output" == *"bb handoff coordinator enable --self --rotate-at N, with N at least 100000 and at least 2x the seedTokens"* ]]
    [[ "$output" == *"bb then rotates the thread on idle."* ]]
}

@test "context-monitor abs: no transcript_path leaves existing green behavior untouched" {
    run bash "$HOOK" <<< "$(hook_input "" "small")"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "context-monitor abs: real tokens below the absolute threshold produce no abs note" {
    run bash "$HOOK" <<< "$(hook_input "$FIXTURES/60k.jsonl" "small")"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "context-monitor abs: real tokens above the absolute threshold report even though heuristic pressure is green" {
    run bash "$HOOK" <<< "$(hook_input "$FIXTURES/130k-opus.jsonl" "small")"
    [ "$status" -eq 0 ]
    [ -n "$output" ]
    msg="$(model_context)"
    [[ "$msg" == *"130000"* ]]
    [[ "$msg" == *"100000"* ]]
}

@test "context-monitor abs: a second call in the same band is silent (band-gated, not per-call)" {
    run bash "$HOOK" <<< "$(hook_input "$FIXTURES/130k-opus.jsonl" "small")"
    [ "$status" -eq 0 ]
    [ -n "$output" ]

    run bash "$HOOK" <<< "$(hook_input "$FIXTURES/130k-opus.jsonl" "small")"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "context-monitor abs: crossing into a new 25k band reports again" {
    run bash "$HOOK" <<< "$(hook_input "$FIXTURES/105k-sonnet.jsonl" "small")"
    [ "$status" -eq 0 ]
    [ -n "$output" ]

    run bash "$HOOK" <<< "$(hook_input "$FIXTURES/160k-sonnet.jsonl" "small")"
    [ "$status" -eq 0 ]
    [ -n "$output" ]
    msg="$(model_context)"
    [[ "$msg" == *"160000"* ]]
}

@test "context-monitor abs: interband payload (when interband is present) carries real_context_tokens" {
    # No interband lib on PATH in this sandbox -- assert the hook doesn't
    # blow up trying, and still emits its own note independent of interband.
    run bash "$HOOK" <<< "$(hook_input "$FIXTURES/130k-opus.jsonl" "small")"
    [ "$status" -eq 0 ]
    [ -n "$output" ]
}

@test "context-monitor: large string tool_response triggers estimated red without a transcript" {
    big_output_file="$(mktemp)"
    head -c 900000 /dev/zero | tr '\0' 'a' > "$big_output_file"
    run bash "$HOOK" <<< "$(hook_input_big_output "" "$big_output_file")"
    rm -f "$big_output_file"
    [ "$status" -eq 0 ]
    [ -n "$output" ]
    msg="$(model_context)"
    [[ "$msg" == *"near exhaustion"* ]]
    [[ "$msg" == *"Checkpoint written to"* ]]
    [[ "$msg" == *"~225000 tokens"* ]]
    [ -f "$CHECKPOINT_FILE" ]
}

@test "context-monitor abs: dropping below threshold clears the band so climbing back reports again (P2-2)" {
    # Mirrors the Stop hook's band-reentry fix: a stale band marker must not
    # suppress a later re-crossing of the same band number after a /compact
    # (or similar) drop below the absolute threshold.
    run bash "$HOOK" <<< "$(hook_input "$FIXTURES/130k-opus.jsonl" "small")"
    [ "$status" -eq 0 ]
    [ -n "$output" ]
    [ -f "$ABS_BAND_FILE" ]

    run bash "$HOOK" <<< "$(hook_input "$FIXTURES/60k.jsonl" "small")"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ ! -f "$ABS_BAND_FILE" ]

    run bash "$HOOK" <<< "$(hook_input "$FIXTURES/130k-opus.jsonl" "small")"
    [ "$status" -eq 0 ]
    [ -n "$output" ]
    msg="$(model_context)"
    [[ "$msg" == *"130000"* ]]
}

@test "context-monitor abs: an unreadable band file still reaches a determination (P2-3)" {
    if [[ "$(id -u)" -eq 0 ]]; then
        skip "running as root: chmod 000 does not block reads"
    fi
    run bash "$HOOK" <<< "$(hook_input "$FIXTURES/130k-opus.jsonl" "small")"
    [ "$status" -eq 0 ]
    [ -n "$output" ]
    [ -f "$ABS_BAND_FILE" ]
    chmod 000 "$ABS_BAND_FILE"

    run bash "$HOOK" <<< "$(hook_input "$FIXTURES/160k-sonnet.jsonl" "small")"
    [ "$status" -eq 0 ]
    [ -n "$output" ]
    msg="$(model_context)"
    [[ "$msg" == *"160000"* ]]

    chmod 600 "$ABS_BAND_FILE"
}
