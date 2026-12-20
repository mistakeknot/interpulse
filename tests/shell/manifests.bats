#!/usr/bin/env bats

@test "Claude and Kimi plugin versions match" {
    root="$BATS_TEST_DIRNAME/../.."
    claude="$(jq -er '.version' "$root/.claude-plugin/plugin.json")"
    kimi="$(jq -er '.version' "$root/kimi.plugin.json")"
    [ "$claude" = "0.1.15" ]
    [ "$kimi" = "$claude" ]
}
