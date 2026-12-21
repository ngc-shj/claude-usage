#!/usr/bin/env bats

setup() {
  REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
  SCRIPT="$REPO_ROOT/bin/claude-usage-poll.sh"
  TEST_HOME="$BATS_TEST_TMPDIR/home"
  STUB_BIN="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$TEST_HOME/.claude/state" "$STUB_BIN"

  cat > "$TEST_HOME/.claude/.credentials.json" <<'JSON'
{"claudeAiOauth":{"accessToken":"fake-oauth-token"}}
JSON
  chmod 600 "$TEST_HOME/.claude/.credentials.json"

  cat > "$STUB_BIN/curl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CURL_STUB_ARGS"
config="$(cat)"
printf '%s\n' "$config" > "$CURL_STUB_CONFIG"

header_file=""
body_file=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dump-header) header_file="$2"; shift 2 ;;
    --output) body_file="$2"; shift 2 ;;
    *) shift ;;
  esac
done

printf '%s' "${CURL_STUB_HEADERS:-}" > "$header_file"
printf '%s' "${CURL_STUB_BODY:-}" > "$body_file"
printf '%s' "${CURL_STUB_STATUS:-200}"
exit "${CURL_STUB_RC:-0}"
SH
  chmod +x "$STUB_BIN/curl"

  # A stand-in for macOS's security: the real login keychain is never read.
  cat > "$STUB_BIN/security" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$SECURITY_STUB_ARGS"
[ -n "${SECURITY_STUB_OUT:-}" ] || exit 44
printf '%s\n' "$SECURITY_STUB_OUT"
SH
  chmod +x "$STUB_BIN/security"
  export CLAUDE_USAGE_SECURITY="$STUB_BIN/security"
  export SECURITY_STUB_ARGS="$BATS_TEST_TMPDIR/security-args"
  unset SECURITY_STUB_OUT CLAUDE_USAGE_KEYCHAIN_SERVICE

  export HOME="$TEST_HOME"
  export PATH="$STUB_BIN:$PATH"
  export CLAUDE_USAGE_LOG="$BATS_TEST_TMPDIR/usage-log.jsonl"
  export CLAUDE_USAGE_CREDENTIALS="$TEST_HOME/.claude/.credentials.json"
  export CLAUDE_USAGE_STATUSLINE="$REPO_ROOT/bin/statusline-usage.sh"
  export CLAUDE_USAGE_BACKOFF_FILE="$TEST_HOME/.claude/state/not-before"
  export CLAUDE_USAGE_POLL_LOCK="$TEST_HOME/.claude/state/poll.lock"
  export CLAUDE_USAGE_API_URL="https://api.example.test/api/oauth/usage"
  export CURL_STUB_ARGS="$BATS_TEST_TMPDIR/curl-args"
  export CURL_STUB_CONFIG="$BATS_TEST_TMPDIR/curl-config"
  export CURL_STUB_STATUS=200
  export CURL_STUB_HEADERS=$'HTTP/1.1 200 OK\r\n\r\n'
  export CURL_STUB_BODY='{
    "five_hour":{"utilization":12.5,"resets_at":"2026-08-08T21:00:00.997589+00:00"},
    "seven_day":{"utilization":34,"resets_at":"2026-08-15T10:59:59.997613+00:00"}
  }'
  unset CURL_STUB_RC
}

mode_of() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }

# Offsets are seconds from now; the credentials file stores milliseconds.
credentials_expiring_in() {
  local now
  now="$(date +%s)"
  cat > "$CLAUDE_USAGE_CREDENTIALS" <<JSON
{"claudeAiOauth":{"accessToken":"fake-oauth-token",
                  "expiresAt":$(( (now + $1) * 1000 )),
                  "refreshTokenExpiresAt":$(( (now + $2) * 1000 ))}}
JSON
}

@test "poller converts the internal API response and records both windows" {
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ -z "$output" ]

  run jq -e '
    .five_hour.used_percentage == 12.5
    and .five_hour.resets_at == ("2026-08-08T21:00:00Z" | fromdateiso8601)
    and .seven_day.used_percentage == 34
    and .seven_day.resets_at == ("2026-08-15T10:59:59Z" | fromdateiso8601)
  ' "$CLAUDE_USAGE_LOG"
  [ "$status" -eq 0 ]
  [ "$(mode_of "$CLAUDE_USAGE_LOG")" = 600 ]
}

@test "OAuth token is passed on curl stdin, not argv or diagnostic output" {
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$(cat "$CURL_STUB_CONFIG")" == *"Authorization: Bearer fake-oauth-token"* ]] || false
  [[ "$(cat "$CURL_STUB_ARGS")" != *"fake-oauth-token"* ]] || false
  [[ "$output" != *"fake-oauth-token"* ]] || false
  ! grep -q 'fake-oauth-token' "$CLAUDE_USAGE_LOG"
}

@test "unchanged API readings are polled but not appended twice" {
  bash "$SCRIPT"
  bash "$SCRIPT"

  [ "$(wc -l < "$CLAUDE_USAGE_LOG" | tr -d ' ')" = 1 ]
  [ "$(wc -l < "$CURL_STUB_ARGS" | tr -d ' ')" = 2 ]
}

@test "an out-of-range utilization fails closed" {
  export CURL_STUB_BODY='{"five_hour":{"utilization":101,"resets_at":"2026-08-08T21:00:00Z"}}'
  run bash "$SCRIPT"

  [ "$status" -ne 0 ]
  [[ "$output" == *"unexpected usage response schema"* ]] || false
  [ ! -e "$CLAUDE_USAGE_LOG" ]
}

@test "an unknown response schema is not written" {
  export CURL_STUB_BODY='{"five_hour":{"used_percentage":12.5,"resets_at":1786222800}}'
  run bash "$SCRIPT"

  [ "$status" -ne 0 ]
  [[ "$output" == *"no recognised rate-limit fields"* ]] || false
  [ ! -e "$CLAUDE_USAGE_LOG" ]
}

# The endpoint nulls a window whenever it does not currently exist -- five of
# the six seven_day_* siblings are null on a healthy response. An idle stretch
# is not a fault, and must not park the timer in a failed state for hours.
@test "windows the endpoint reports as absent record nothing and do not fail" {
  export CURL_STUB_BODY='{"five_hour":null,"seven_day":null,"limits":[]}'
  run bash "$SCRIPT"

  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$CLAUDE_USAGE_LOG" ]
}

@test "a response carrying no rate-limit fields at all is reported" {
  export CURL_STUB_BODY='{"spend":{"percent":0}}'
  run bash "$SCRIPT"

  [ "$status" -ne 0 ]
  [[ "$output" == *"no recognised rate-limit fields"* ]] || false
  [ ! -e "$CLAUDE_USAGE_LOG" ]
}

# A window whose key survives but whose fields were renamed is a schema change,
# not an idle period. Told apart by the field names, not by the values.
@test "a window object missing the fields we read is not mistaken for an idle one" {
  export CURL_STUB_BODY='{"five_hour":{"percent":12.5,"resets_at":"2026-08-08T21:00:00Z"},"seven_day":null}'
  run bash "$SCRIPT"

  [ "$status" -ne 0 ]
  [[ "$output" == *"no recognised rate-limit fields"* ]] || false
  [ ! -e "$CLAUDE_USAGE_LOG" ]
}

@test "a renamed top-level window key falls back to the limits array" {
  export CURL_STUB_BODY='{
    "session_window":{"utilization":12.5,"resets_at":"2026-08-08T21:00:00Z"},
    "limits":[
      {"kind":"session","percent":12.5,"resets_at":"2026-08-08T21:00:00.997589+00:00"},
      {"kind":"weekly_all","percent":34,"resets_at":"2026-08-15T10:59:59.997613+00:00"},
      {"kind":"weekly_scoped","percent":0,"resets_at":null}
    ]}'
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]

  run jq -e '
    .five_hour.used_percentage == 12.5
    and .five_hour.resets_at == ("2026-08-08T21:00:00Z" | fromdateiso8601)
    and .seven_day.used_percentage == 34
    and .seven_day.resets_at == ("2026-08-15T10:59:59Z" | fromdateiso8601)
  ' "$CLAUDE_USAGE_LOG"
  [ "$status" -eq 0 ]
}

# A present-but-null key is the endpoint answering "no window", and that answer
# is believed. Reading limits[] anyway would resurrect a window it just denied.
@test "the limits array does not override a window the endpoint nulled" {
  export CURL_STUB_BODY='{
    "five_hour":null,
    "seven_day":null,
    "limits":[{"kind":"session","percent":12.5,"resets_at":"2026-08-08T21:00:00Z"}]}'
  run bash "$SCRIPT"

  [ "$status" -eq 0 ]
  [ ! -e "$CLAUDE_USAGE_LOG" ]
}

@test "authentication failures are visible without leaking the token" {
  export CURL_STUB_STATUS=401
  export CURL_STUB_HEADERS=$'HTTP/1.1 401 Unauthorized\r\n\r\n'
  export CURL_STUB_BODY='{"error":"unauthorized"}'
  run bash "$SCRIPT"

  [ "$status" -ne 0 ]
  [[ "$output" == *"OAuth authentication failed"* ]] || false
  [[ "$output" != *"fake-oauth-token"* ]] || false
  [ ! -e "$CLAUDE_USAGE_LOG" ]
}

@test "a token expiring later is polled as usual" {
  credentials_expiring_in 3600 604800
  run bash "$SCRIPT"

  [ "$status" -eq 0 ]
  [ -s "$CURL_STUB_ARGS" ]
  [ -s "$CLAUDE_USAGE_LOG" ]
}

# The 401 this avoids is indistinguishable from a real authentication failure at
# the endpoint, so the window has to be recognised before the request goes out.
@test "a token expired inside the refresh window is skipped without a request" {
  credentials_expiring_in -1800 604800
  run bash "$SCRIPT"

  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$CURL_STUB_ARGS" ]
  [ ! -e "$CLAUDE_USAGE_LOG" ]
}

@test "a token nothing refreshes is reported once the window closes" {
  credentials_expiring_in -7200 604800
  run bash "$SCRIPT"

  [ "$status" -ne 0 ]
  [[ "$output" == *"nothing has refreshed it"* ]] || false
  [ ! -e "$CURL_STUB_ARGS" ]
  [ ! -e "$CLAUDE_USAGE_LOG" ]
}

# Inside the grace window, so this passes only if the refresh token is checked
# before the quiet skip.
@test "an expired refresh token is reported without waiting out the window" {
  credentials_expiring_in -60 -60
  run bash "$SCRIPT"

  [ "$status" -ne 0 ]
  [[ "$output" == *"refresh token expired"* ]] || false
  [ ! -e "$CURL_STUB_ARGS" ]
  [ ! -e "$CLAUDE_USAGE_LOG" ]
}

@test "HTTP 429 enforces a five-minute minimum backoff" {
  export CURL_STUB_STATUS=429
  export CURL_STUB_HEADERS=$'HTTP/1.1 429 Too Many Requests\r\nRetry-After: 120\r\n\r\n'
  export CURL_STUB_BODY='{}'
  before="$(date +%s)"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"backing off for 300s"* ]] || false
  not_before="$(cat "$CLAUDE_USAGE_BACKOFF_FILE")"
  [ "$not_before" -ge "$((before + 300))" ]

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$CURL_STUB_ARGS" | tr -d ' ')" = 1 ]
  [ ! -e "$CLAUDE_USAGE_LOG" ]
}

# The floor test above cannot see whether Retry-After was parsed at all: 120 and
# an unparsed header both come out as 300. Only a value ABOVE the floor can tell
# them apart, which is why the header parse went unnoticed while it was broken.
@test "HTTP 429 honours a server backoff longer than the floor" {
  export CURL_STUB_STATUS=429
  export CURL_STUB_HEADERS=$'HTTP/1.1 429 Too Many Requests\r\nRetry-After: 900\r\n\r\n'
  export CURL_STUB_BODY='{}'
  before="$(date +%s)"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"backing off for 900s"* ]] || false
  not_before="$(cat "$CLAUDE_USAGE_BACKOFF_FILE")"
  [ "$not_before" -ge "$((before + 900))" ]
}

@test "HTTP 429 with a header the parse cannot read falls back to the floor" {
  export CURL_STUB_STATUS=429
  export CURL_STUB_HEADERS=$'HTTP/1.1 429 Too Many Requests\r\nRetry-After: Wed, 21 Oct 2026 07:28:00 GMT\r\n\r\n'
  export CURL_STUB_BODY='{}'
  before="$(date +%s)"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"backing off for 300s"* ]] || false
  not_before="$(cat "$CLAUDE_USAGE_BACKOFF_FILE")"
  [ "$not_before" -ge "$((before + 300))" ]
}

@test "transport failure writes no API body or usage record" {
  export CURL_STUB_RC=28
  export CURL_STUB_BODY='{"access_token":"must-not-be-printed"}'
  run bash "$SCRIPT"

  [ "$status" -ne 0 ]
  [[ "$output" == *"request failed"* ]] || false
  [[ "$output" != *"must-not-be-printed"* ]] || false
  [ ! -e "$CLAUDE_USAGE_LOG" ]
}

@test "without the credentials file the token is read from the login keychain" {
  rm "$CLAUDE_USAGE_CREDENTIALS"
  export SECURITY_STUB_OUT='{"claudeAiOauth":{"accessToken":"keychain-oauth-token"}}'
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(cat "$SECURITY_STUB_ARGS")" = "find-generic-password -s Claude Code-credentials -w" ]
  grep -q 'Authorization: Bearer keychain-oauth-token' "$CURL_STUB_CONFIG" || false
  ! grep -q 'keychain-oauth-token' "$CURL_STUB_ARGS" || false
  jq -e '.seven_day.used_percentage == 34' "$CLAUDE_USAGE_LOG"
}

@test "the credentials file comes before the keychain" {
  export SECURITY_STUB_OUT='{"claudeAiOauth":{"accessToken":"keychain-oauth-token"}}'
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -e "$SECURITY_STUB_ARGS" ]
  grep -q 'Authorization: Bearer fake-oauth-token' "$CURL_STUB_CONFIG"
}

@test "with neither the file nor the keychain item it fails without a request" {
  rm "$CLAUDE_USAGE_CREDENTIALS"
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"nor in the login keychain as Claude Code-credentials"* ]] || false
  [ ! -e "$CURL_STUB_ARGS" ]
}

@test "an empty security command keeps the keychain out of it" {
  rm "$CLAUDE_USAGE_CREDENTIALS"
  export SECURITY_STUB_OUT='{"claudeAiOauth":{"accessToken":"keychain-oauth-token"}}'
  CLAUDE_USAGE_SECURITY="" run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [ ! -e "$SECURITY_STUB_ARGS" ]
  [ ! -e "$CURL_STUB_ARGS" ]
}

@test "an expired token read from the keychain is waited out like the file's" {
  rm "$CLAUDE_USAGE_CREDENTIALS"
  now="$(date +%s)"
  export SECURITY_STUB_OUT="{\"claudeAiOauth\":{\"accessToken\":\"k\",\"expiresAt\":$(( (now - 60) * 1000 )),\"refreshTokenExpiresAt\":$(( (now + 3600) * 1000 ))}}"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -e "$CURL_STUB_ARGS" ]
}
