#!/usr/bin/env bats

@test "Claude and Kimi plugin versions match" {
    root="$BATS_TEST_DIRNAME/../.."
    claude="$(jq -er '.version' "$root/.claude-plugin/plugin.json")"
    kimi="$(jq -er '.version' "$root/kimi.plugin.json")"
    [ -n "$claude" ]
    [ "$kimi" = "$claude" ]
}
