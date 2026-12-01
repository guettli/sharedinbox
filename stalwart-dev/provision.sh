#!/usr/bin/env bash
# Provisions a fresh Stalwart 1.x store for local development and tests.
#
# Stalwart >= 0.16 has no TOML configuration: everything except the datastore
# (config.json) lives in the database as JMAP objects. This script starts the
# server once with a temporary recovery admin, creates what the old
# config.toml declared, and stops it again. It runs at image build time
# (stalwart-dev/Dockerfile), so a container serves the finished setup from its
# first answer on port 8080 — the test scripts wait on that port.
#
# The JMAP session URLs (apiUrl, …) are not a setting in 1.x: the server
# builds them from the STALWART_PUBLIC_URL environment variable at runtime, so
# the image sets that (see stalwart-dev/Dockerfile), not this script.
#
# Dev only: plain-text logins, no TLS, no rate limits, no IP bans, and 66
# accounts (alice@, bob@, alice1..32@, bob1..32@example.com) with the password
# "secret".
set -euo pipefail

CONFIG=/etc/stalwart/config.json
URL=http://127.0.0.1:8080
ADMIN=provision:provision-only

STALWART_RECOVERY_ADMIN="$ADMIN" stalwart --config "$CONFIG" &
PID=$!
trap 'kill "$PID" 2>/dev/null || true' EXIT

for _ in $(seq 1 60); do
    curl -s -o /dev/null "$URL/.well-known/jmap" && break
    sleep 0.5
done

# One JMAP request; fails on any method error or not-created/updated/destroyed
# entry, so a setting that silently stopped applying breaks the image build.
jmap() {
    local body response
    body="{\"using\":[\"urn:ietf:params:jmap:core\",\"urn:stalwart:jmap\"],\"methodCalls\":$1}"
    response="$(printf '%s' "$body" | curl -sS --fail-with-body -u "$ADMIN" \
        -H 'Content-Type: application/json' --data-binary @- "$URL/jmap")"
    case "$response" in
    *'"error"'* | *'"notCreated"'* | *'"notUpdated"'* | *'"notDestroyed"'*)
        echo "provision: JMAP call failed: ${1:0:600}" >&2
        echo "${response:0:2000}" >&2
        exit 1
        ;;
    esac
    printf '%s' "$response"
}

# The ids of a /query response.
ids() { grep -o '"ids":\[[^]]*\]' | grep -o '"[A-Za-z0-9]*"' | tr -d '"' | grep -v '^ids$' || true; }

# Weak passwords ("secret"). Plain-text IMAP/SMTP AUTH on the TLS-less dev
# ports. No rate limits or IP bans: the sync and fuzz tests burst far past the
# defaults (they surfaced as HTTP 429 under 0.14), and a ban would take down
# every later test.
#
# Header indexing ("headers" in indexEmailFields) is off by default in 1.x.
# Without it IMAP `SEARCH HEADER Message-ID …` and JMAP `header` filters match
# nothing but From/To/Cc/Bcc/Subject, and the app finds mail it appended by
# Message-ID or its own X- headers, so production needs it as well.
jmap '[
  ["x:Authentication/set",{"update":{"singleton":{
    "minPasswordLength":1,"minPasswordStrength":"zero"}}},"a"],
  ["x:Imap/set",{"update":{"singleton":{
    "allowPlainTextAuth":true,"rateLimit":null,"maxConcurrentConnections":null}}},"i"],
  ["x:Http/set",{"update":{"singleton":{
    "rateLimitAuthenticated":null,"rateLimitAnonymous":null}}},"h"],
  ["x:Security/set",{"update":{"singleton":{
    "authBanRate":null,"abuseBanRate":null,"loiterBanRate":null,
    "scanBanRate":null}}},"s"],
  ["x:MtaStageAuth/set",{"update":{"singleton":{
    "saslMechanisms":{"match":{},"else":"[plain, login]"}}}},"m"],
  ["x:Search/set",{"update":{"singleton":{"indexEmailFields/headers":true}}},"se"],
  ["x:Domain/set",{"create":{"example":{"name":"example.com"}}},"d"],
  ["x:SystemSettings/set",{"update":{"singleton":{
    "defaultHostname":"mail.example.com","defaultDomainId":"#example"}}},"ss"]
]' >/dev/null
# Registry writes only take effect once the settings are reloaded; the
# account passwords below are checked against the new policy.
jmap '[["x:Action/set",{"create":{"r":{"@type":"ReloadSettings"}}},"r"]]' >/dev/null

DOMAIN_ID="$(jmap '[["x:Domain/query",{"filter":{"name":"example.com"}},"q"]]' | ids)"
[ -n "$DOMAIN_ID" ] || {
    echo "provision: example.com domain not found" >&2
    exit 1
}

accounts=""
for name in alice bob $(for i in $(seq 1 32); do echo "alice$i bob$i"; done); do
    accounts+="${accounts:+,}\"$name\":{\"@type\":\"User\",\"name\":\"$name\","
    accounts+="\"domainId\":\"$DOMAIN_ID\","
    accounts+="\"credentials\":{\"0\":{\"@type\":\"Password\",\"secret\":\"secret\"}}}"
done
jmap "[[\"x:Account/set\",{\"create\":{$accounts}},\"c\"]]" >/dev/null

# Listeners: the dev ports, all without TLS. Drop every default listener but
# http (8080) and sieve (4190): the standard mail ports are not exposed and
# binding them only adds noise. Destroyed first, in their own call: a default
# listener holds the name a new one wants ("imap", "smtp").
listener_id() {
    jmap '[["x:NetworkListener/query",{"filter":{"name":"'"$1"'"}},"q"]]' | ids
}
HTTP_ID="$(listener_id http)"
SIEVE_ID="$(listener_id sieve)"
[ -n "$HTTP_ID" ] && [ -n "$SIEVE_ID" ] || {
    echo "provision: default http/sieve listener not found" >&2
    exit 1
}
destroy=""
for id in $(jmap '[["x:NetworkListener/query",{},"q"]]' | ids); do
    if [ "$id" = "$HTTP_ID" ] || [ "$id" = "$SIEVE_ID" ]; then continue; fi
    destroy+="${destroy:+,}\"$id\""
done
jmap '[["x:NetworkListener/set",{"destroy":['"$destroy"']},"d"]]' >/dev/null
jmap '[["x:NetworkListener/set",{
  "update":{
    "'"$HTTP_ID"'":{"useTls":false},
    "'"$SIEVE_ID"'":{"useTls":false}},
  "create":{
    "imap":{"name":"imap","protocol":"imap","bind":{"[::]:1430":true},
            "useTls":false,"implicitTls":false},
    "smtp":{"name":"smtp","protocol":"smtp","bind":{"[::]:1025":true},
            "useTls":false,"implicitTls":false}}},"l"]]' >/dev/null

kill "$PID"
wait "$PID" 2>/dev/null || true
trap - EXIT
echo "provision: done (66 accounts)" >&2
