#!/usr/bin/env bash
# Offline regression checks. All service and authentication operations are mocked.
set -Eeuo pipefail
TEST_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
source "$TEST_ROOT/socks5.sh"
TEST_STAGE=$(mktemp -d)
trap 'rm -rf -- "$TEST_STAGE"' EXIT
STATE_FILE="$TEST_STAGE/state.json"
CONFIG_FILE="$TEST_STAGE/config.json"
UNIT_FILE="$TEST_STAGE/unit"
CONFIG_GROUP=$(id -gn)
BASE=$TEST_STAGE
assert_json() {
    jq -e "$1" > /dev/null || { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
}
reject() {
    if normalize_state "$1" > /dev/null 2>&1; then
        printf 'FAIL: accepted invalid state\n' >&2; exit 1
    fi
}
save_form() { printf '%s\n' "$FORM_STATE" > "$STATE_FILE"; }
form_new
save_form
normalize_state "$STATE_FILE" | assert_json '.schema==3 and (keys==["inbound","outbound","schema"])'
if inbound_installed || outbound_installed; then exit 1; fi
# Legacy empty configuration supplied in the bug report.
jq -n '{schema:2,role:"B",inbound_enabled:false,listen:"::",port:null,
    username:"",password:"",whitelist:[],mode:"direct",domains:[],upstream:null}' > "$STATE_FILE"
normalize_state "$STATE_FILE" | assert_json '.schema==3 and .inbound.listen=="::" and .inbound.enabled==false and .outbound.upstream==null and (has("role")|not)'
render_config "$STATE_FILE" | assert_json '.inbounds==[] and .routing.rules==[]'
# Migrate old roles with every routing mode, preserving runtime output.
for schema in 1 2; do
    for role in A B; do
        for mode in direct domain global; do
            jq -n --argjson schema "$schema" --arg role "$role" --arg mode "$mode" '
                {schema:$schema,role:$role,inbound_enabled:true,listen:"::",port:21080,
                 username:"client",password:"secret",whitelist:["192.0.2.15/24"],mode:$mode,
                 domains:(if $mode=="domain" then ["Example.COM"] else [] end),
                 upstream:(if $mode=="direct" then null else
                    {host:"proxy.example.com",port:1080,username:"remote",password:"remote-secret"} end)} |
                 if $schema==1 then del(.inbound_enabled) else . end' > "$STATE_FILE"
            FORM_STATE=$(normalize_state "$STATE_FILE")
            inbound_installed
            assert_json '.schema==3 and .inbound.whitelist==["192.0.2.0/24"]' <<< "$FORM_STATE"
            expected=$(render_config "$STATE_FILE" | jq -cS .)
            save_form
            actual=$(render_config "$STATE_FILE" | jq -cS .)
            [[ $expected == "$actual" ]]
        done
    done
done
# Inbound-only and independent form edits, including escaped credentials.
form_new
form_json inbound.enabled true
form_json inbound.port 21080
form_set inbound.username 'client"$user'
form_set inbound.password 'secret\"$word'
save_form
inbound_installed
if outbound_installed; then exit 1; fi
render_config "$STATE_FILE" | assert_json '.inbounds[0].settings.accounts[0]=={user:"client\"$user",pass:"secret\\\"$word"} and .routing.rules[0].outboundTag=="direct"'
inbound=$(jq -cS '.inbound' <<< "$FORM_STATE")
ask_mode 1 <<< $'1\nproxy.example.com\n1080\nremote\nremote-secret\nExample.COM full:api.example.com' > /dev/null
[[ $(jq -cS '.inbound' <<< "$FORM_STATE") == "$inbound" ]]
save_form
outbound_installed
render_config "$STATE_FILE" | assert_json '.routing.rules[0].domain==["domain:example.com","full:api.example.com"] and .routing.rules[0].outboundTag=="upstream" and .routing.rules[1].outboundTag=="direct"'
# Exercise actual component removal forms while capturing their submissions.
require_runtime() { :; }
submit_form() { save_form; }
outbound=$(jq -cS '.outbound' <<< "$FORM_STATE")
remove_inbound <<< y > /dev/null
[[ $(jq -cS '.outbound' "$STATE_FILE") == "$outbound" ]]
if inbound_installed; then exit 1; fi
outbound_installed
render_config "$STATE_FILE" | assert_json '.inbounds==[] and .routing.rules==[] and (.outbounds|any(.tag=="upstream"))'
form_json inbound.enabled true
form_json inbound.port 21080
form_set inbound.username client
form_set inbound.password secret
form_json inbound.whitelist '["192.0.2.0/24"]'
save_form
inbound=$(jq -cS '.inbound' <<< "$FORM_STATE")
remove_outbound <<< y > /dev/null
[[ $(jq -cS '.inbound' "$STATE_FILE") == "$inbound" ]]
render_config "$STATE_FILE" | assert_json '.routing.rules[0].source==["192.0.2.0/24"] and .routing.rules[0].outboundTag=="direct" and .routing.rules[1].outboundTag=="blocked"'
# Global forwarding and switching back to direct preserve the inbound component.
ask_mode 1 <<< $'3\nproxy.example.com\n1080\nremote\nremote-secret' > /dev/null
save_form
render_config "$STATE_FILE" | assert_json '.routing.rules[0].outboundTag=="upstream" and .routing.rules[1].outboundTag=="blocked"'
ask_mode <<< 2 > /dev/null
[[ $(jq -cS '.inbound' <<< "$FORM_STATE") == "$inbound" ]]
save_form
assert_json '.outbound=={mode:"direct",domains:[],upstream:null}' < "$STATE_FILE"
# Reject incomplete, malformed, unknown-version and mixed-schema states.
for filter in '.schema=4' '.role="A"' 'del(.inbound)' '.inbound.enabled="false"' \
    '.inbound.port=0' '.inbound.password=""' '.outbound.mode="unknown"' \
    '.outbound.mode="global"' '.outbound={mode:"domain",domains:[],upstream:null}' \
    '.inbound.listen="bad"' '.inbound.whitelist=["bad/99"]'; do
    jq "$filter" "$STATE_FILE" > "$TEST_STAGE/invalid.json"
    reject "$TEST_STAGE/invalid.json"
done
# Apply state through the transaction code, without touching systemd or network.
service_ctl() { printf '%s\n' "$*" >> "$TEST_STAGE/service.log"; [[ $1 != is-enabled ]]; }
service_active() { return 1; }
reset_failed_service() { :; }
wait_started() { :; }
port_free() { :; }
verify_upstream() { printf 'probe\n' >> "$TEST_STAGE/probe.log"; }
XRAY=/bin/true
cp "$STATE_FILE" "$TEST_STAGE/input.json"
apply_state "$TEST_STAGE/input.json" > /dev/null
assert_json '.schema==3 and (has("role")|not)' < "$STATE_FILE"
rg -q '^restart ' "$TEST_STAGE/service.log"
# A legacy active port must still be recognized, avoiding a false port conflict.
jq '{schema:2,role:"B",inbound_enabled:.inbound.enabled,listen:.inbound.listen,port:.inbound.port,
    username:.inbound.username,password:.inbound.password,whitelist:.inbound.whitelist,
    mode:.outbound.mode,domains:.outbound.domains,upstream:.outbound.upstream}' "$STATE_FILE" > "$TEST_STAGE/legacy.json"
cp "$TEST_STAGE/legacy.json" "$STATE_FILE"
service_active() { return 0; }
port_free() { return 1; }
apply_state "$STATE_FILE" > /dev/null
assert_json '.schema==3' < "$STATE_FILE"
# Outbound-only saves independently, probes when requested, disables the service.
form_new
form_set outbound.mode global
form_json outbound.upstream '{"host":"proxy.example.com","port":1080,"username":"remote","password":"secret"}'
printf '%s\n' "$FORM_STATE" > "$TEST_STAGE/input.json"
apply_state "$TEST_STAGE/input.json" 1 > /dev/null
assert_json '.inbound.enabled==false and .outbound.mode=="global"' < "$STATE_FILE"
rg -q '^disable ' "$TEST_STAGE/service.log"
rg -q '^stop ' "$TEST_STAGE/service.log"
[[ -s $TEST_STAGE/probe.log ]]
# A failed candidate restart restores all previous files and state.
cp "$STATE_FILE" "$TEST_STAGE/before-state"
cp "$CONFIG_FILE" "$TEST_STAGE/before-config"
cp "$UNIT_FILE" "$TEST_STAGE/before-unit"
form_json inbound.enabled true
form_json inbound.port 21080
form_set inbound.username client
form_set inbound.password secret
printf '%s\n' "$FORM_STATE" > "$TEST_STAGE/input.json"
port_free() { :; }
service_active() { return 1; }
service_ctl() { [[ $1 != restart && $1 != is-enabled ]]; }
if apply_state "$TEST_STAGE/input.json" > /dev/null 2>&1; then exit 1; fi
cmp "$STATE_FILE" "$TEST_STAGE/before-state"
cmp "$CONFIG_FILE" "$TEST_STAGE/before-config"
cmp "$UNIT_FILE" "$TEST_STAGE/before-unit"
printf 'PASS: migration, rendering, validation, forms, component removal, transactions and rollback\n'
