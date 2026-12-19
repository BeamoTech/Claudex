#!/usr/bin/env bash
# Regressions for the 2026-12 helper audit: credential bridge locking and
# validation, the auth watcher, usage-limit, and the status line fallback.
# Every case runs even when an earlier one fails, so one run reports all
# regressions; the script exits nonzero when any case failed.
set -uo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/claudex-helper-audit.XXXXXX")
cleanup_tmp() {
  local pid
  for pid in $(jobs -pr); do kill -TERM "$pid" 2>/dev/null || true; done
  rm -rf "$tmp"
}
trap cleanup_tmp EXIT

failures=0
pass() { printf 'ok   %s\n' "$1"; }
failed() { printf 'FAIL %s: %s\n' "$1" "$2" >&2; failures=$(( failures + 1 )); }

# Print what a failing identity case saw, so a platform specific failure in CI
# can be diagnosed from the log. Test tokens and accounts are fixtures.
dump_identity_state() {
  local name="$1" token="${2:-}"
  {
    printf -- '--- %s diagnostics (bash %s, %s)\n' "$name" "$BASH_VERSION" "$(jq --version 2>&1)"
    [[ -z "$token" ]] || printf 'token payload: %s\n' "$(printf '%s' "$token" | cut -d. -f2)"
    [[ ! -r "$tmp/$name/err" ]] || printf 'stderr: %s\n' "$(<"$tmp/$name/err")"
    ls -la "$CLAUDEX_CODEX_AUTH_DIR" "$CLAUDEX_CONFIG_DIR" 2>&1
    jq -c 'del(.access_token, .refresh_token)' "$CLAUDEX_CODEX_AUTH_DIR/codex-claudex-managed.json" 2>&1
  } >&2
}

wait_file() {
  local path="$1" deadline=$(( SECONDS + 20 ))
  while [[ ! -e "$path" ]]; do
    (( SECONDS < deadline )) || return 1
    sleep 0.02
  done
}

b64url() { printf '%s' "$1" | base64 | tr -d '\n=' | tr '+/' '-_'; }
id_token_for() {
  # Unsigned test JWT carrying the ChatGPT account, user, and email claims.
  # Build the claims in a variable: bash 3.2 (the macOS /bin/bash) mis-parses
  # escaped quotes inside "$(...)", which brace expanded this JSON at its commas.
  local account="$1" user="$2" email="$3" claims
  claims=$(jq -cn --arg account "$account" --arg user "$user" --arg email "$email" \
    '{email: $email, "https://api.openai.com/auth": {chatgpt_account_id: $account, chatgpt_user_id: $user}}')
  printf '%s.%s.sig' "$(b64url '{"alg":"none"}')" "$(b64url "$claims")"
}

new_home() {
  local name="$1"
  export HOME="$tmp/$name/home"
  export CODEX_HOME="$HOME/.codex"
  export CLAUDEX_CONFIG_DIR="$HOME/.config/claudex"
  export CLAUDEX_CODEX_AUTH_DIR="$CLAUDEX_CONFIG_DIR/codex-accounts"
  mkdir -p "$CODEX_HOME" "$CLAUDEX_CODEX_AUTH_DIR" "$CLAUDEX_CONFIG_DIR/usage-cache"
}

mkdir -p "$tmp/bin"
export PATH="$tmp/bin:$PATH"
cat > "$tmp/bin/codex" <<'EOF'
#!/usr/bin/env bash
original_arguments="$*"
if [[ "${1:-}" == -c ]]; then shift 2; fi
if [[ "${1:-}" == login && "${2:-}" == status ]]; then
  [[ -z "${FAKE_CODEX_STATUS_LOG:-}" ]] || printf '%s\n' status >> "$FAKE_CODEX_STATUS_LOG"
  [[ "${FAKE_CODEX_LOGGED_OUT:-0}" != 1 ]] || exit 1
  exit 0
fi
if [[ "${1:-}" == logout ]]; then
  [[ -z "${FAKE_CODEX_LOGOUT_LOG:-}" ]] || printf '%s\n' logout >> "$FAKE_CODEX_LOGOUT_LOG"
  # Real Codex removes its file backed login.
  [[ "${FAKE_CODEX_LOGOUT_REMOVES_AUTH:-0}" != 1 ]] || rm -f "$CODEX_HOME/auth.json"
  exit 0
fi
if [[ "${1:-}" == app-server && -n "${FAKE_REFRESH_LOG:-}" ]]; then
  # Credential refresh: record the request, then act like Codex refreshing
  # its own login by replacing auth.json when FAKE_REFRESH_AUTH is set.
  printf 'argv:%s\n' "$original_arguments" >> "$FAKE_REFRESH_LOG"
  IFS= read -r _
  printf '%s\n' '{"id":1,"result":{}}'
  IFS= read -r _
  IFS= read -r request
  printf 'request:%s\n' "$request" >> "$FAKE_REFRESH_LOG"
  if [[ -n "${FAKE_REFRESH_AUTH:-}" ]] &&
      printf '%s' "$request" | jq -e '.method == "account/read" and .params.refreshToken == true' >/dev/null; then
    cp "$FAKE_REFRESH_AUTH" "$CODEX_HOME/auth.json"
  fi
  printf '%s\n' '{"id":2,"result":{"account":null,"requiresOpenaiAuth":true}}'
  while IFS= read -r _; do :; done
  exit 0
fi
if [[ "${1:-}" == app-server ]]; then
  IFS= read -r _
  printf '%s\n' '{"id":1,"result":{"ready":true}}'
  IFS= read -r _
  IFS= read -r _
  if [[ "${FAKE_APPSERVER_ERROR:-0}" == 1 ]]; then
    printf '%s\n' '{"id":2,"error":{"code":-32600,"message":"rate limits unavailable"}}'
  elif [[ -n "${FAKE_APPSERVER_RESPONSE:-}" ]]; then
    printf '{"id":2,"result":%s}\n' "$(<"$FAKE_APPSERVER_RESPONSE")"
  else
    printf '%s\n' '{"id":2,"result":{"rateLimits":{"planType":"plus","primary":{"usedPercent":25,"windowDurationMins":300}},"rateLimitsByLimitId":{}}}'
  fi
  # Stay alive like the real server until stdin closes.
  while IFS= read -r _; do :; done
  exit 0
fi
exit 2
EOF
chmod +x "$tmp/bin/codex"

write_auth() {
  printf '%s\n' "$1" > "$CODEX_HOME/auth.json"
}

# Unsigned test access token that expires the given number of seconds from
# now. The second argument makes the token distinct.
access_token_expiring_in() {
  # Build the claims in a variable, as id_token_for does: bash 3.2 brace
  # expands escaped JSON inside "$(...)" at its commas, which dropped exp.
  local expiry=$(( $(date +%s) + $1 )) claims
  claims=$(jq -cn --argjson exp "$expiry" --arg marker "$2" '{exp: $exp, marker: $marker}')
  printf '%s.%s.sig' "$(b64url '{"alg":"none"}')" "$(b64url "$claims")"
}

# A Codex auth.json whose access token expires the given number of seconds
# from now.
jwt_auth() {
  local id_token
  id_token=$(id_token_for workspace-1 user-1 one@example.com)
  printf '{"auth_mode":"chatgpt","tokens":{"id_token":"%s","access_token":"%s","refresh_token":"refresh-%s","account_id":"workspace-1"}}' \
    "$id_token" "$(access_token_expiring_in "$1" "$2")" "$2"
}

bridge_file() { printf '%s\n' "$CLAUDEX_CODEX_AUTH_DIR/codex-claudex-managed.json"; }
refresh_requests() { if [[ -r "$1" ]]; then grep -c '^request:' "$1" || true; else printf '%s\n' 0; fi; }

# 1. A contender must never restore the releasing owner's quarantine as a
# live lock. Before the fix the watcher's own release was restored by the
# contender, so the lock stayed held for the rest of the watcher's life.
case_lock_release_race() {
  local name=lock-release-race lock watcher contender status=0
  new_home "$name"
  lock="$CLAUDEX_CODEX_AUTH_DIR/.codex-session-sync.lock"
  write_auth '{"auth_mode":"chatgpt","tokens":{"access_token":"access","refresh_token":"refresh","account_id":"account"}}'
  CLAUDEX_TEST_MODE=1 CLAUDEX_TEST_LOCK_MATCH=.codex-session-sync.lock \
    CLAUDEX_TEST_LOCK_AFTER_RENAME_READY="$tmp/$name/released" \
    CLAUDEX_TEST_LOCK_AFTER_RENAME_CONTINUE="$tmp/$name/continue" \
    CLAUDEX_AUTH_WATCH_SECONDS=1 \
    "$root/codex-session" watch "$$" >/dev/null 2>&1 &
  watcher=$!
  wait_file "$tmp/$name/released" || { failed "$name" 'watcher never released its lock'; kill "$watcher"; return; }
  # A release that stalls between its rename and its cleanup for longer than
  # any grace period must still never be restored as the canonical lock.
  sleep 2.5
  CLAUDEX_TEST_MODE=1 CLAUDEX_TEST_SESSION_SYNC_LOCK_WAIT_READY_FILE="$tmp/$name/contending" \
    "$root/codex-session" sync >/dev/null 2>"$tmp/$name/contender.err" &
  contender=$!
  wait_file "$tmp/$name/contending" || true
  # Give the contender time to run barrier recovery while the release is
  # paused between its rename and its verification.
  sleep 0.6
  : > "$tmp/$name/continue"
  wait "$contender" || status=$?
  if (( status != 0 )); then
    failed "$name" "contender failed with $status: $(<"$tmp/$name/contender.err")"
  elif [[ -e "$lock" ]] || compgen -G "$lock.quarantine.*" >/dev/null; then
    failed "$name" 'lock or quarantine remained after both owners released'
  else
    pass "$name"
  fi
  kill -TERM "$watcher" 2>/dev/null; wait "$watcher" 2>/dev/null
}

# 4. Current Codex auth files may omit auth_mode and tokens.account_id. The
# account comes from the ID token claim; malformed or API key files still fail.
case_relaxed_auth_validation() {
  local name=relaxed-auth-validation token status empty_claim false_claim
  new_home "$name"
  token=$(id_token_for workspace-1 user-1 one@example.com)
  write_auth "{\"OPENAI_API_KEY\":null,\"last_refresh\":\"2026-12-01T00:00:00Z\",\"tokens\":{\"id_token\":\"$token\",\"access_token\":\"access\",\"refresh_token\":\"refresh\"}}"
  if ! "$root/codex-session" sync >/dev/null 2>"$tmp/$name/err"; then
    failed "$name" "valid auth without auth_mode/account_id rejected: $(<"$tmp/$name/err")"
    return
  fi
  if ! jq -e '.account_id == "workspace-1" and .email == "one@example.com"' \
      "$CLAUDEX_CODEX_AUTH_DIR/codex-claudex-managed.json" >/dev/null; then
    dump_identity_state "$name" "$token"
    failed "$name" 'account_id was not derived from the ID token'
    return
  fi
  empty_claim=$(id_token_for '' user-1 one@example.com)
  false_claim="$(b64url '{"alg":"none"}').$(b64url '{"https://api.openai.com/auth":{"chatgpt_account_id":false}}').sig"
  for malformed in \
    "{\"auth_mode\":\"chatgpt\",\"tokens\":{\"id_token\":\"$empty_claim\",\"access_token\":\"a\",\"refresh_token\":\"r\"}}" \
    "{\"auth_mode\":\"chatgpt\",\"tokens\":{\"id_token\":\"$false_claim\",\"access_token\":\"a\",\"refresh_token\":\"r\"}}" \
    '{"auth_mode":"apikey","OPENAI_API_KEY":"sk-test","tokens":{"access_token":"a","refresh_token":"r","account_id":"x"}}' \
    '{"OPENAI_API_KEY":"sk-test","tokens":{"access_token":"a","refresh_token":"r","account_id":"x"}}' \
    '{"auth_mode":"chatgpt","tokens":{"access_token":"","refresh_token":"r","account_id":"x"}}' \
    '{"auth_mode":"chatgpt","tokens":{"access_token":"a","refresh_token":"r","account_id":7}}' \
    '{"auth_mode":"chatgpt","tokens":{"access_token":"a","refresh_token":"r"}}' \
    '{"auth_mode":"chatgpt","tokens":{"access_token":"a","refresh_token":"r","account_id":""}}' \
    '{"auth_mode":"chatgpt","tokens":"broken"}' \
    'not json'; do
    write_auth "$malformed"
    status=0
    "$root/codex-session" sync >/dev/null 2>&1 || status=$?
    if (( status != 14 )); then
      failed "$name" "malformed auth accepted or misreported ($status): $malformed"
      return
    fi
  done
  pass "$name"
}

# 10. A different member of the same ChatGPT workspace keeps the same
# account_id; the user claim must still clear account scoped usage state.
case_same_workspace_member_switch() {
  local name=same-workspace-member-switch first second
  new_home "$name"
  first=$(id_token_for workspace-1 user-1 one@example.com)
  second=$(id_token_for workspace-1 user-2 two@example.com)
  write_auth "{\"auth_mode\":\"chatgpt\",\"tokens\":{\"id_token\":\"$first\",\"access_token\":\"access-1\",\"refresh_token\":\"refresh-1\",\"account_id\":\"workspace-1\"}}"
  "$root/codex-session" sync >/dev/null 2>&1 || { failed "$name" 'initial sync failed'; return; }
  mkdir -p "$CLAUDEX_CONFIG_DIR/usage-cache"
  printf '%s\n' 'Codex 5h 10% left' > "$CLAUDEX_CONFIG_DIR/usage-cache/summary"
  printf '%s\n' codex-claudex-managed.json > "$CLAUDEX_CONFIG_DIR/codex-usage-account"
  write_auth "{\"auth_mode\":\"chatgpt\",\"tokens\":{\"id_token\":\"$second\",\"access_token\":\"access-2\",\"refresh_token\":\"refresh-2\",\"account_id\":\"workspace-1\"}}"
  "$root/codex-session" sync >/dev/null 2>&1 || { failed "$name" 'second sync failed'; return; }
  if [[ -e "$CLAUDEX_CONFIG_DIR/usage-cache/summary" || -e "$CLAUDEX_CONFIG_DIR/codex-usage-account" ]]; then
    dump_identity_state "$name" "$second"
    failed "$name" 'cached usage or account selection survived a member switch'
    return
  fi
  # A token refresh for the same member must keep the cache.
  mkdir -p "$CLAUDEX_CONFIG_DIR/usage-cache"
  printf '%s\n' 'Codex 5h 10% left' > "$CLAUDEX_CONFIG_DIR/usage-cache/summary"
  write_auth "{\"auth_mode\":\"chatgpt\",\"tokens\":{\"id_token\":\"$second\",\"access_token\":\"access-3\",\"refresh_token\":\"refresh-3\",\"account_id\":\"workspace-1\"}}"
  "$root/codex-session" sync >/dev/null 2>&1 || { failed "$name" 'refresh sync failed'; return; }
  [[ -e "$CLAUDEX_CONFIG_DIR/usage-cache/summary" ]] || { failed "$name" 'a same member token refresh cleared usage state'; return; }
  pass "$name"
}

# 10b. Credentials of one account without a member identity cannot be told apart,
# so switching between two of them must still clear account scoped state.
case_unknown_identity_switch() {
  local name=unknown-identity-switch
  new_home "$name"
  write_auth '{"auth_mode":"chatgpt","tokens":{"access_token":"access-a","refresh_token":"refresh-a","account_id":"workspace-1"}}'
  "$root/codex-session" sync >/dev/null 2>&1 || { failed "$name" 'initial sync failed'; return; }
  mkdir -p "$CLAUDEX_CONFIG_DIR/usage-cache"
  printf '%s\n' 'Codex 5h 10% left' > "$CLAUDEX_CONFIG_DIR/usage-cache/summary"
  printf '%s\n' codex-claudex-managed.json > "$CLAUDEX_CONFIG_DIR/codex-usage-account"
  write_auth '{"auth_mode":"chatgpt","tokens":{"access_token":"access-b","refresh_token":"refresh-b","account_id":"workspace-1"}}'
  "$root/codex-session" sync >/dev/null 2>&1 || { failed "$name" 'second sync failed'; return; }
  if [[ -e "$CLAUDEX_CONFIG_DIR/usage-cache/summary" || -e "$CLAUDEX_CONFIG_DIR/codex-usage-account" ]]; then
    failed "$name" 'cached usage or account selection survived a switch between unidentified credentials'
    return
  fi
  pass "$name"
}

# 1b. A sync that published the credential must not fail because its lock
# could not be released; the next synchronization recovers that lock as stale.
case_release_failure_keeps_sync_status() {
  local name=release-failure-keeps-sync-status sync status=0
  if [[ "$(id -u)" == 0 ]]; then pass "$name (skipped as root: permissions cannot block the rename)"; return; fi
  new_home "$name"
  write_auth '{"auth_mode":"chatgpt","tokens":{"access_token":"access","refresh_token":"refresh","account_id":"account"}}'
  CLAUDEX_TEST_MODE=1 CLAUDEX_TEST_LOCK_MATCH=.codex-session-sync.lock \
    CLAUDEX_TEST_LOCK_BEFORE_RENAME_READY="$tmp/$name/releasing" \
    CLAUDEX_TEST_LOCK_BEFORE_RENAME_CONTINUE="$tmp/$name/continue" \
    "$root/codex-session" sync >/dev/null 2>"$tmp/$name/err" &
  sync=$!
  wait_file "$tmp/$name/releasing" || { failed "$name" 'sync never reached its lock release'; kill "$sync"; return; }
  chmod 500 "$CLAUDEX_CODEX_AUTH_DIR"
  : > "$tmp/$name/continue"
  wait "$sync" || status=$?
  chmod 700 "$CLAUDEX_CODEX_AUTH_DIR"
  if (( status != 0 )); then failed "$name" "sync exited $status after publishing: $(<"$tmp/$name/err")"
  elif ! jq -e '.access_token == "access"' "$CLAUDEX_CODEX_AUTH_DIR/codex-claudex-managed.json" >/dev/null 2>&1; then
    failed "$name" 'credential was not published'
  elif ! grep -F 'could not release the credential synchronization lock' "$tmp/$name/err" >/dev/null; then
    failed "$name" "release failure was not reported: $(<"$tmp/$name/err")"
  else pass "$name"; fi
}

# 5. An invalid auth.json must not be resynchronized on every poll.
case_watcher_invalid_backoff() {
  local name=watcher-invalid-backoff watcher count
  new_home "$name"
  write_auth '{"auth_mode":"chatgpt","tokens":{"access_token":"access","refresh_token":"refresh","account_id":"account"}}'
  CLAUDEX_AUTH_WATCH_SECONDS=1 CLAUDEX_AUTH_WATCH_READY_FILE="$tmp/$name/ready" \
    FAKE_CODEX_STATUS_LOG="$tmp/$name/status.log" \
    "$root/codex-session" watch "$$" >/dev/null 2>&1 &
  watcher=$!
  wait_file "$tmp/$name/ready" || { failed "$name" 'watcher never became ready'; kill "$watcher"; return; }
  : > "$tmp/$name/status.log"
  write_auth '{"auth_mode":"chatgpt","tokens":{"access_token":"","refresh_token":"refresh"}}'
  sleep 9
  kill -TERM "$watcher" 2>/dev/null; wait "$watcher" 2>/dev/null
  count=$(wc -l < "$tmp/$name/status.log" | tr -d ' ')
  if (( count > 3 )); then
    failed "$name" "invalid credentials were resynchronized $count times in 9 seconds"
  elif (( count < 1 )); then
    failed "$name" 'the invalid credential change was never synchronized'
  else
    pass "$name"
  fi
}

# 7. The app-server fallback returns once the response arrives instead of
# waiting for the watchdog sleep that inherited the command substitution pipe.
case_appserver_returns_promptly() {
  local name=appserver-returns-promptly started elapsed output
  new_home "$name"
  started=$(date +%s)
  output=$(CLAUDEX_USAGE_SOURCE=app-server CLAUDEX_USAGE_TIMEOUT_SECONDS=8 \
    "$root/usage-limit" --json 2>"$tmp/$name/err") || { failed "$name" "refresh failed: $(<"$tmp/$name/err")"; return; }
  elapsed=$(( $(date +%s) - started ))
  if ! printf '%s' "$output" | jq -e '.rate_limit.primary_window.used_percent == 25' >/dev/null; then
    failed "$name" 'app-server snapshot was not published'
  elif (( elapsed >= 5 )); then
    failed "$name" "app-server fallback took ${elapsed}s for an immediate response"
  else
    pass "$name"
  fi
}

# An app-server window without a positive duration cannot be labeled. It is
# dropped while the rest of the snapshot is kept, matching Windows.
case_appserver_window_without_duration() {
  local name=appserver-window-without-duration output
  new_home "$name"
  mkdir -p "$tmp/$name"
  printf '%s' '{"rateLimits":{"limitId":"codex","planType":"plus","primary":{"usedPercent":25,"windowDurationMins":300,"resetsAt":0},"secondary":{"usedPercent":40,"windowDurationMins":null,"resetsAt":0}},"rateLimitsByLimitId":{"spark":{"limitId":"spark","limitName":"Spark","primary":{"usedPercent":5}}}}' \
    > "$tmp/$name/appserver.json"
  output=$(FAKE_APPSERVER_RESPONSE="$tmp/$name/appserver.json" CLAUDEX_USAGE_SOURCE=app-server \
    "$root/usage-limit" 2>"$tmp/$name/err") || { failed "$name" "refresh failed: $(<"$tmp/$name/err")"; return; }
  if [[ "$output" != *'Codex 5-hour: 75% remaining (25% used)'* ]]; then
    failed "$name" "labeled window missing: $output"
  elif [[ "$output" == *'40% used'* ]]; then
    failed "$name" "a window without a duration was displayed: $output"
  else
    pass "$name"
  fi
}

# 1b. The usage refresh lock had the same release race as the credential
# lock: a contender restored the releasing refresher's quarantine as the
# canonical lock, which then outlived the refresher.
case_usage_refresh_lock_release_race() {
  local name=usage-refresh-lock-release-race lock a_pid b_pid a_status=0 b_status=0 restored=0
  new_home "$name"
  mkdir -p "$tmp/$name"
  lock="$CLAUDEX_CONFIG_DIR/usage-cache/refresh.lock"
  CLAUDEX_TEST_MODE=1 CLAUDEX_USAGE_SOURCE=app-server \
    CLAUDEX_TEST_REFRESH_LOCK_AFTER_RENAME_READY_FILE="$tmp/$name/released" \
    CLAUDEX_TEST_REFRESH_LOCK_AFTER_RENAME_CONTINUE_FILE="$tmp/$name/continue" \
    "$root/usage-limit" --refresh-cache >/dev/null 2>"$tmp/$name/a.err" &
  a_pid=$!
  wait_file "$tmp/$name/released" || { failed "$name" "refresher never released: $(<"$tmp/$name/a.err")"; kill "$a_pid"; return; }
  # A release that stalls between its rename and its cleanup for longer than
  # any grace period must still never be restored as the canonical lock.
  sleep 2.5
  CLAUDEX_TEST_MODE=1 CLAUDEX_USAGE_SOURCE=app-server \
    CLAUDEX_TEST_REFRESH_LOCK_CONTENDED_READY_FILE="$tmp/$name/contended" \
    "$root/usage-limit" --refresh-cache >/dev/null 2>"$tmp/$name/b.err" &
  b_pid=$!
  wait_file "$tmp/$name/contended" || true
  [[ ! -d "$lock" ]] || restored=1
  : > "$tmp/$name/continue"
  wait "$a_pid" || a_status=$?
  wait "$b_pid" || b_status=$?
  if (( restored )); then
    failed "$name" "contender restored the releasing owner's barrier as the canonical lock"
  elif (( a_status != 0 || b_status != 0 )); then
    failed "$name" "refresh failed (A $a_status, B $b_status): $(<"$tmp/$name/a.err") $(<"$tmp/$name/b.err")"
  elif [[ -e "$lock" ]] || compgen -G "$lock.quarantine.*" >/dev/null; then
    failed "$name" 'lock or quarantine remained after both refreshers exited'
  else
    pass "$name"
  fi
}

write_proxy_credential() {
  printf '%s\n' '{"type":"codex","access_token":"secret-usage-token","refresh_token":"r","account_id":"workspace-1","email":"one@example.com"}' \
    > "$CLAUDEX_CODEX_AUTH_DIR/codex-one.json"
}

# 8. A window without used_percent is unknown, never an invented 0% used.
case_missing_used_percent_is_unknown() {
  local name=missing-used-percent-unknown detail summary
  new_home "$name"
  write_proxy_credential
  cat > "$tmp/$name/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s' '{"plan_type":"plus","rate_limit":{"allowed":true,"limit_reached":false,"primary_window":{"used_percent":10,"limit_window_seconds":18000,"reset_at":0},"secondary_window":{"limit_window_seconds":604800,"reset_at":0}},"code_review_rate_limit":{"allowed":true,"limit_reached":false,"primary_window":null,"secondary_window":null}}'
EOF
  chmod +x "$tmp/$name/curl"
  detail=$(CLAUDEX_CURL_BIN="$tmp/$name/curl" CLAUDEX_USAGE_SOURCE=web \
    CLAUDEX_INSECURE_TEST_ALLOW_USAGE_URL=1 CLAUDEX_USAGE_URL=http://127.0.0.1:9/usage \
    "$root/usage-limit" 2>"$tmp/$name/err") || { failed "$name" "refresh failed: $(<"$tmp/$name/err")"; return; }
  summary=$(<"$CLAUDEX_CONFIG_DIR/usage-cache/summary")
  if [[ "$detail" != *'Codex 7-day: usage unknown'* || "$detail" == *'100% remaining (0% used)'* ]]; then
    failed "$name" "detail invented a percentage: $detail"
  elif [[ "$summary" != 'Codex 5h 90% left · 7d unknown' ]]; then
    failed "$name" "summary invented a percentage: $summary"
  elif ! jq -e '.rate_limit.secondary_window.used_percent == null' "$CLAUDEX_CONFIG_DIR/usage-cache/limits.json" >/dev/null; then
    failed "$name" 'cached snapshot stored an invented percentage'
  else
    pass "$name"
  fi
}

# Start a command as the leader of a new process group, like a terminal job,
# so the whole refresh can be signalled at once. macOS has no setsid binary.
run_in_new_session() {
  if command -v setsid >/dev/null 2>&1; then exec setsid "$@"; fi
  exec perl -MPOSIX -e 'POSIX::setsid() >= 0 or die "setsid failed: $!"; exec @ARGV or die "exec failed: $!"' "$@"
}

# 11. The curl config carries the bearer token; it is private while present
# and removed even when the refresh process group is interrupted.
case_curl_config_removed_on_interrupt() {
  local name=curl-config-removed group config mode
  new_home "$name"
  write_proxy_credential
  cat > "$tmp/$name/curl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$\$" > "$tmp/$name/curl.pid"
exec sleep 30
EOF
  chmod +x "$tmp/$name/curl"
  CLAUDEX_CURL_BIN="$tmp/$name/curl" CLAUDEX_USAGE_SOURCE=web CLAUDEX_USAGE_TIMEOUT_SECONDS=30 \
    CLAUDEX_INSECURE_TEST_ALLOW_USAGE_URL=1 CLAUDEX_USAGE_URL=http://127.0.0.1:9/usage \
    run_in_new_session "$root/usage-limit" --refresh-cache >/dev/null 2>&1 &
  group=$!
  wait_file "$tmp/$name/curl.pid" || { failed "$name" 'curl never started'; return; }
  config=$(find "$CLAUDEX_CONFIG_DIR/usage-cache" -maxdepth 1 -name '.curl.tmp.*' -print -quit)
  mode=$(stat -c '%a' "$config" 2>/dev/null || stat -f '%Lp' "$config" 2>/dev/null || true)
  kill -TERM -- "-$group" 2>/dev/null
  sleep 1
  kill -KILL -- "-$group" 2>/dev/null
  if [[ -z "$config" || "$mode" != 600 ]]; then
    failed "$name" "curl config was missing or not private (mode ${mode:-none})"
  elif compgen -G "$CLAUDEX_CONFIG_DIR/usage-cache/.curl.tmp.*" >/dev/null; then
    failed "$name" 'the bearer token curl config remained after an interrupted refresh'
  else
    pass "$name"
  fi
}

# 3. When used_percentage is unusable, the fallback uses the current request's
# context usage, never the cumulative session input total.
case_statusline_current_usage_fallback() {
  local name=statusline-current-usage output
  new_home "$name"
  output=$(printf '%s\n' '{"session_id":"fallback-session","model":{"id":"gpt-6.3-astra"},"context_window":{"used_percentage":0,"total_input_tokens":300000,"context_window_size":400000,"current_usage":{"input_tokens":1000,"output_tokens":500,"cache_creation_input_tokens":2000,"cache_read_input_tokens":37000}}}' |
    CLAUDE_CONFIG_DIR="$CLAUDEX_CONFIG_DIR" CLAUDEX_USAGE_DISPLAY=off CLAUDEX_STATUSLINE_COLUMNS=200 "$root/statusline")
  if [[ "$output" != *'10% context'* ]]; then
    failed "$name" "expected 10% from current usage: $output"
    return
  fi
  output=$(printf '%s\n' '{"session_id":"cumulative-only","model":{"id":"gpt-6.3-astra"},"context_window":{"used_percentage":0,"total_input_tokens":300000,"context_window_size":400000,"current_usage":null}}' |
    CLAUDE_CONFIG_DIR="$CLAUDEX_CONFIG_DIR" CLAUDEX_USAGE_DISPLAY=off CLAUDEX_STATUSLINE_COLUMNS=200 "$root/statusline")
  if [[ "$output" == *'% context'* ]]; then
    failed "$name" "cumulative input tokens produced a context value: $output"
    return
  fi
  pass "$name"
}

# Load one top level function from a shipped script without running the script.
load_function() {
  local file="$1" name="$2" body
  body=$(awk -v name="$name" '$0 ~ "^" name "\\(\\) \\{" { on = 1 } on { print } on && /^}/ { exit }' "$file")
  [[ -n "$body" ]] || return 1
  eval "$body"
}

case_lock_age_and_racy_reads() {
  local name=lock_age_and_racy_reads directory="$tmp/lock_age_and_racy_reads" age mtime output
  mkdir -p "$directory/cwd" "$directory/lock/generation" "$directory/legacy/owner"
  load_function "$root/claudex" lock_age_seconds \
    && load_function "$root/claudex" read_generation_nonce \
    && load_function "$root/claudex" read_legacy_lock_pid \
    && load_function "$root/statusline" statusline_file_mtime \
    || { failed "$name" 'could not load the helper functions'; return; }
  : > "$directory/old"
  touch -t 200001010000 "$directory/old"
  # GNU stat -f treats a BSD format operand as a path, so a file named '%m'
  # in the working directory must not turn every lock age into zero.
  : > "$directory/cwd/%m"
  age=$(cd "$directory/cwd" && lock_age_seconds "$directory/old")
  mtime=$(cd "$directory/cwd" && statusline_file_mtime "$directory/old")
  if [[ ! "$age" =~ ^[0-9]+$ ]] || (( age < 86400 )); then
    failed "$name" "lock age of an old file was '$age'"
  elif [[ ! "$mtime" =~ ^[0-9]+$ ]] || (( mtime > 946771200 )); then
    failed "$name" "status line mtime was '$mtime'"
  else
    local helper function value
    for helper in codex-session:lock_age_seconds self-update:lock_age_seconds \
      usage-limit:refresh_lock_age_seconds install.sh:install_lock_mtime; do
      function=${helper#*:}
      load_function "$root/${helper%%:*}" "$function" || { failed "$name" "could not load $helper"; return; }
      value=$(cd "$directory/cwd" && "$function" "$directory/old")
      if [[ "$function" == install_lock_mtime ]]; then
        [[ "$value" =~ ^[0-9]+$ ]] && (( value > 0 && value <= 946771200 )) && continue
      else
        [[ "$value" =~ ^[0-9]+$ ]] && (( value >= 86400 )) && continue
      fi
      failed "$name" "$helper returned '$value' for an old file"
      return
    done
    # A lock file that vanishes or changes type between the readable check and
    # the read must yield an empty value without writing to the terminal.
    output=$( { read_generation_nonce "$directory/lock"; read_legacy_lock_pid "$directory/legacy" || true; } 2>&1)
    if [[ -n "$output" ]]; then
      failed "$name" "racy lock reads printed: $output"
    else
      pass "$name"
    fi
  fi
}

# R1. The bridge never carries the Codex refresh token, so CLIProxyAPI never
# rotates it behind Codex. An older bridge that still has one is rewritten.
case_bridge_has_no_refresh_token() {
  local name=bridge-has-no-refresh-token
  new_home "$name"
  write_auth '{"auth_mode":"chatgpt","tokens":{"access_token":"access","refresh_token":"refresh-secret","account_id":"account"}}'
  "$root/codex-session" sync >/dev/null 2>"$tmp/$name/err" || { failed "$name" "sync failed: $(<"$tmp/$name/err")"; return; }
  if ! jq -e 'has("refresh_token") | not' "$(bridge_file)" >/dev/null; then
    failed "$name" 'the bridge was published with a refresh_token'
    return
  fi
  jq -c '. + {refresh_token: "refresh-secret"}' "$(bridge_file)" > "$tmp/$name/old-bridge.json"
  cp "$tmp/$name/old-bridge.json" "$(bridge_file)"
  "$root/codex-session" sync >/dev/null 2>"$tmp/$name/err" || { failed "$name" "second sync failed: $(<"$tmp/$name/err")"; return; }
  if ! jq -e '(has("refresh_token") | not) and .access_token == "access"' "$(bridge_file)" >/dev/null; then
    failed "$name" 'an older bridge with a refresh_token was not rewritten'
    return
  fi
  pass "$name"
}

# R2. A near expiry access token makes Codex refresh its own login exactly once
# through its app server; the refreshed auth.json is then synchronized.
case_near_expiry_refresh_through_codex() {
  local name=near-expiry-refresh-through-codex log status=0 fresh
  new_home "$name"
  log="$tmp/$name/refresh.log"
  write_auth "$(jwt_auth 3600 old)"
  jwt_auth 864000 new > "$tmp/$name/refreshed.json"
  fresh=$(jq -r '.tokens.access_token' "$tmp/$name/refreshed.json")
  FAKE_REFRESH_LOG="$log" FAKE_REFRESH_AUTH="$tmp/$name/refreshed.json" \
    "$root/codex-session" sync >/dev/null 2>"$tmp/$name/err" || status=$?
  if (( status != 0 )); then failed "$name" "sync failed with $status: $(<"$tmp/$name/err")"; return; fi
  if [[ "$(refresh_requests "$log")" != 1 ]]; then failed "$name" "expected one refresh request: $(cat "$log" 2>/dev/null)"; return; fi
  if ! grep '^request:' "$log" | sed 's/^request://' | jq -e '.method == "account/read" and .params.refreshToken == true' >/dev/null; then
    failed "$name" "the refresh request was not account/read with refreshToken: $(<"$log")"
    return
  fi
  if ! grep -F 'argv:-c cli_auth_credentials_store="file" app-server' "$log" >/dev/null || grep -F 'refresh-old' "$log" >/dev/null; then
    failed "$name" "unexpected app server arguments: $(grep '^argv:' "$log")"
    return
  fi
  if ! jq -e --arg fresh "$fresh" '.access_token == $fresh and (has("refresh_token") | not)' "$(bridge_file)" >/dev/null; then
    failed "$name" 'the refreshed Codex token was not synchronized'
    return
  fi
  FAKE_REFRESH_LOG="$log" FAKE_REFRESH_AUTH="$tmp/$name/refreshed.json" \
    "$root/codex-session" sync >/dev/null 2>&1 || { failed "$name" 'sync after refresh failed'; return; }
  if [[ "$(refresh_requests "$log")" != 1 ]]; then failed "$name" 'a fresh token was refreshed again'; return; fi
  pass "$name"
}

# R3. A refresh attempt that did not help is not retried within 30 minutes;
# a still valid token keeps working meanwhile.
case_recent_refresh_attempt_not_retried() {
  local name=recent-refresh-attempt-not-retried log status=0
  new_home "$name"
  log="$tmp/$name/refresh.log"
  write_auth "$(jwt_auth 3600 old)"
  printf '%s\n' "$(( $(date +%s) - 60 ))" > "$CLAUDEX_CONFIG_DIR/codex-token-refresh-attempt"
  FAKE_REFRESH_LOG="$log" "$root/codex-session" sync >/dev/null 2>"$tmp/$name/err" || status=$?
  if (( status != 0 )); then failed "$name" "sync failed with $status: $(<"$tmp/$name/err")"
  elif [[ "$(refresh_requests "$log")" != 0 ]]; then failed "$name" 'a recent failed refresh was retried'
  elif ! jq -e '.access_token | length > 0' "$(bridge_file)" >/dev/null 2>&1; then failed "$name" 'the valid token was not synchronized'
  else pass "$name"; fi
}

# R4. An expired token that Codex cannot refresh fails clearly and is never
# published; the failed attempt is not repeated at once.
case_expired_token_refresh_failure() {
  local name=expired-token-refresh-failure log status=0
  new_home "$name"
  log="$tmp/$name/refresh.log"
  write_auth "$(jwt_auth -60 old)"
  FAKE_REFRESH_LOG="$log" "$root/codex-session" sync >/dev/null 2>"$tmp/$name/err" || status=$?
  if (( status != 16 )); then failed "$name" "expected exit 16, got $status: $(<"$tmp/$name/err")"; return; fi
  if ! grep -F 'claudex --login' "$tmp/$name/err" >/dev/null; then failed "$name" "message lacks the repair command: $(<"$tmp/$name/err")"; return; fi
  if [[ -e "$(bridge_file)" ]]; then failed "$name" 'an expired credential was published'; return; fi
  if [[ "$(refresh_requests "$log")" != 1 ]]; then failed "$name" 'the expired token was not refreshed once'; return; fi
  status=0
  FAKE_REFRESH_LOG="$log" "$root/codex-session" sync >/dev/null 2>"$tmp/$name/err" || status=$?
  if (( status != 16 )) || [[ "$(refresh_requests "$log")" != 1 ]]; then
    failed "$name" "the failed refresh was retried at once or the failure changed ($status)"
    return
  fi
  pass "$name"
}

# R5. The session watcher refreshes a near expiry token during a long session,
# not only at launch.
case_watcher_refreshes_near_expiry() {
  local name=watcher-refreshes-near-expiry log watcher fresh deadline refreshed=0
  new_home "$name"
  log="$tmp/$name/refresh.log"
  write_auth "$(jwt_auth 3600 old)"
  jwt_auth 864000 new > "$tmp/$name/refreshed.json"
  fresh=$(jq -r '.tokens.access_token' "$tmp/$name/refreshed.json")
  # A recent attempt keeps the initial synchronization from refreshing.
  printf '%s\n' "$(date +%s)" > "$CLAUDEX_CONFIG_DIR/codex-token-refresh-attempt"
  CLAUDEX_TEST_MODE=1 CLAUDEX_TEST_TOKEN_CHECK_SECONDS=1 CLAUDEX_AUTH_WATCH_SECONDS=1 \
    CLAUDEX_AUTH_WATCH_READY_FILE="$tmp/$name/ready" \
    FAKE_REFRESH_LOG="$log" FAKE_REFRESH_AUTH="$tmp/$name/refreshed.json" \
    "$root/codex-session" watch "$$" >/dev/null 2>&1 &
  watcher=$!
  wait_file "$tmp/$name/ready" || { failed "$name" 'watcher never became ready'; kill "$watcher"; return; }
  if [[ "$(refresh_requests "$log")" != 0 ]]; then failed "$name" 'the initial sync ignored the recent attempt'; kill "$watcher"; return; fi
  rm -f "$CLAUDEX_CONFIG_DIR/codex-token-refresh-attempt"
  deadline=$(( SECONDS + 20 ))
  while (( SECONDS < deadline )); do
    if jq -e --arg fresh "$fresh" '.access_token == $fresh' "$(bridge_file)" >/dev/null 2>&1; then refreshed=1; break; fi
    sleep 0.2
  done
  kill -TERM "$watcher" 2>/dev/null; wait "$watcher" 2>/dev/null
  if (( ! refreshed )); then failed "$name" "the watcher did not refresh and synchronize: $(cat "$log" 2>/dev/null)"
  elif [[ "$(refresh_requests "$log")" != 1 ]]; then failed "$name" "expected one refresh request: $(<"$log")"
  else pass "$name"; fi
}

# R6. A missing file backed login points at `claudex --login`: a plain
# `codex login` may store the credentials in the OS keyring again.
case_logged_out_message() {
  local name=logged-out-message status=0
  new_home "$name"
  write_auth '{"auth_mode":"chatgpt","tokens":{"access_token":"access","refresh_token":"refresh","account_id":"account"}}'
  FAKE_CODEX_LOGGED_OUT=1 "$root/codex-session" sync >/dev/null 2>"$tmp/$name/err" || status=$?
  if (( status != 11 )); then failed "$name" "expected exit 11, got $status"
  elif ! grep -F 'claudex --login' "$tmp/$name/err" >/dev/null || ! grep -F 'keyring' "$tmp/$name/err" >/dev/null; then
    failed "$name" "message does not explain the file backed login: $(<"$tmp/$name/err")"
  elif grep -F 'Run `codex login`' "$tmp/$name/err" >/dev/null; then
    failed "$name" "message still recommends a plain codex login: $(<"$tmp/$name/err")"
  else pass "$name"; fi
}

# R7. Logout clears the bridge and account scoped state even when another
# synchronization holds the lock past the timeout.
case_logout_without_lock() {
  local name=logout-without-lock lock status=0
  new_home "$name"
  write_auth '{"auth_mode":"chatgpt","tokens":{"access_token":"access","refresh_token":"refresh","account_id":"account"}}'
  "$root/codex-session" sync >/dev/null 2>&1 || { failed "$name" 'initial sync failed'; return; }
  mkdir -p "$CLAUDEX_CONFIG_DIR/usage-cache"
  printf '%s\n' 'Codex 5h 10% left' > "$CLAUDEX_CONFIG_DIR/usage-cache/summary"
  printf '%s\n' codex-claudex-managed.json > "$CLAUDEX_CONFIG_DIR/codex-usage-account"
  lock="$CLAUDEX_CODEX_AUTH_DIR/.codex-session-sync.lock"
  mkdir "$lock"
  printf '%s\n' held > "$lock/generation"
  printf 'pid=%s\nidentity=\nnonce=held\n' "$$" > "$lock/owner"
  FAKE_CODEX_LOGOUT_LOG="$tmp/$name/logout.log" "$root/codex-session" logout >/dev/null 2>"$tmp/$name/err" || status=$?
  rm -rf "$lock"
  if (( status != 0 )); then failed "$name" "logout failed with $status: $(<"$tmp/$name/err")"
  elif [[ -e "$(bridge_file)" ]]; then failed "$name" 'the bridge survived logout'
  elif [[ -e "$CLAUDEX_CONFIG_DIR/usage-cache/summary" || -e "$CLAUDEX_CONFIG_DIR/codex-usage-account" ]]; then
    failed "$name" 'account scoped state survived logout'
  elif [[ "$(cat "$tmp/$name/logout.log" 2>/dev/null)" != logout ]]; then failed "$name" 'Codex logout was not run'
  else pass "$name"; fi
}

# R7b. A synchronization stalled after its source check, while a logout gives
# up waiting for the lock and clears the bridge without it, must not restore
# the logged out session when it resumes.
case_logout_during_stalled_sync() {
  local name=logout-during-stalled-sync sync_pid sync_status=0 logout_status=0
  new_home "$name"
  mkdir -p "$tmp/$name"
  write_auth '{"auth_mode":"chatgpt","tokens":{"access_token":"access","refresh_token":"refresh","account_id":"account"}}'
  CLAUDEX_TEST_MODE=1 \
    CLAUDEX_TEST_SESSION_PUBLISH_READY_FILE="$tmp/$name/publish-ready" \
    CLAUDEX_TEST_SESSION_PUBLISH_CONTINUE_FILE="$tmp/$name/publish-continue" \
    "$root/codex-session" sync >/dev/null 2>"$tmp/$name/sync-err" &
  sync_pid=$!
  if ! wait_file "$tmp/$name/publish-ready"; then
    : > "$tmp/$name/publish-continue"; wait "$sync_pid" 2>/dev/null
    failed "$name" 'the synchronization never reached publication'; return
  fi
  FAKE_CODEX_LOGOUT_REMOVES_AUTH=1 "$root/codex-session" logout >/dev/null 2>"$tmp/$name/logout-err" || logout_status=$?
  : > "$tmp/$name/publish-continue"
  wait "$sync_pid" || sync_status=$?
  if (( logout_status != 0 )); then failed "$name" "logout failed with $logout_status: $(<"$tmp/$name/logout-err")"
  elif [[ -e "$(bridge_file)" ]]; then failed "$name" 'the stalled synchronization restored the bridge after logout'
  elif (( sync_status != 11 )); then failed "$name" "the synchronization returned $sync_status: $(<"$tmp/$name/sync-err")"
  elif ! grep -F 'logged out during synchronization' "$tmp/$name/sync-err" >/dev/null; then
    failed "$name" "unexpected message: $(<"$tmp/$name/sync-err")"
  else pass "$name"; fi
}

# R7c. Codex refreshing the same login while a synchronization is paused
# before publishing must not withdraw the session or the account selection;
# the synchronization publishes the refreshed token instead.
case_refresh_during_stalled_sync() {
  local name=refresh-during-stalled-sync sync_pid sync_status=0 refreshed
  new_home "$name"
  mkdir -p "$tmp/$name"
  write_auth "$(jwt_auth 86400 before)"
  "$root/codex-session" sync >/dev/null 2>&1 || { failed "$name" 'initial sync failed'; return; }
  write_auth "$(jwt_auth 86400 middle)"
  printf '%s\n' codex-claudex-managed.json > "$CLAUDEX_CONFIG_DIR/codex-usage-account"
  CLAUDEX_TEST_MODE=1 \
    CLAUDEX_TEST_SESSION_PUBLISH_READY_FILE="$tmp/$name/publish-ready" \
    CLAUDEX_TEST_SESSION_PUBLISH_CONTINUE_FILE="$tmp/$name/publish-continue" \
    "$root/codex-session" sync >/dev/null 2>"$tmp/$name/sync-err" &
  sync_pid=$!
  if ! wait_file "$tmp/$name/publish-ready"; then
    : > "$tmp/$name/publish-continue"; wait "$sync_pid" 2>/dev/null
    failed "$name" 'the synchronization never reached publication'; return
  fi
  write_auth "$(jwt_auth 86400 after)"
  refreshed=$(jq -r '.tokens.access_token' "$CODEX_HOME/auth.json")
  : > "$tmp/$name/publish-continue"
  wait "$sync_pid" || sync_status=$?
  if (( sync_status != 0 )); then failed "$name" "the synchronization returned $sync_status: $(<"$tmp/$name/sync-err")"
  elif ! grep -F "$refreshed" "$(bridge_file)" >/dev/null 2>&1; then failed "$name" 'the refreshed token was not published'
  elif [[ ! -e "$CLAUDEX_CONFIG_DIR/codex-usage-account" ]]; then failed "$name" 'a same account refresh cleared the usage account selection'
  else pass "$name"; fi
}

# R8. A JSON-RPC error from the app server fails at once, as on Windows,
# instead of waiting for the full timeout.
case_appserver_error_fails_promptly() {
  local name=appserver-error-fails-promptly started elapsed status=0
  new_home "$name"
  mkdir -p "$tmp/$name"
  started=$(date +%s)
  FAKE_APPSERVER_ERROR=1 CLAUDEX_USAGE_SOURCE=app-server CLAUDEX_USAGE_TIMEOUT_SECONDS=8 \
    "$root/usage-limit" --json >/dev/null 2>"$tmp/$name/err" || status=$?
  elapsed=$(( $(date +%s) - started ))
  if (( status == 0 )); then failed "$name" 'an app server error was accepted'
  elif (( elapsed >= 5 )); then failed "$name" "an app server error took ${elapsed}s to fail"
  elif ! grep -F 'request 2 failed' "$tmp/$name/err" >/dev/null; then failed "$name" "unexpected message: $(<"$tmp/$name/err")"
  else pass "$name"; fi
}

# Write a fake curl that prints the given usage response.
write_fake_curl() {
  local name="$1"
  printf '%s' "$2" > "$tmp/$name/usage.json"
  printf '#!/usr/bin/env bash\ncat "%s"\n' "$tmp/$name/usage.json" > "$tmp/$name/curl"
  chmod +x "$tmp/$name/curl"
}

run_web_usage() {
  local name="$1"
  shift
  CLAUDEX_CURL_BIN="$tmp/$name/curl" CLAUDEX_USAGE_SOURCE=web \
    CLAUDEX_INSECURE_TEST_ALLOW_USAGE_URL=1 CLAUDEX_USAGE_URL=http://127.0.0.1:9/usage \
    "$root/usage-limit" "$@"
}

# R9. A reached per model limit keeps allowed false in the JSON output; jq's
# `//` used to turn it into true.
case_allowed_false_preserved() {
  local name=allowed-false-preserved output
  new_home "$name"
  mkdir -p "$tmp/$name"
  printf '%s' '{"rateLimits":{"limitId":"codex","planType":"plus","rateLimitReachedType":null,"primary":{"usedPercent":25,"windowDurationMins":300,"resetsAt":0}},"rateLimitsByLimitId":{"spark":{"limitId":"spark","limitName":"Spark","rateLimitReachedType":"rate_limit_reached","primary":{"usedPercent":100,"windowDurationMins":300,"resetsAt":0}}}}' \
    > "$tmp/$name/appserver.json"
  output=$(FAKE_APPSERVER_RESPONSE="$tmp/$name/appserver.json" CLAUDEX_USAGE_SOURCE=app-server \
    "$root/usage-limit" --json 2>"$tmp/$name/err") || { failed "$name" "refresh failed: $(<"$tmp/$name/err")"; return; }
  if ! printf '%s' "$output" | jq -e '
      .rate_limit.allowed == true and .rate_limit.limit_reached == false
      and .additional_rate_limits[0].rate_limit.allowed == false
      and .additional_rate_limits[0].rate_limit.limit_reached == true' >/dev/null; then
    failed "$name" "per model reached limit lost: $(printf '%s' "$output" | jq -c '[.rate_limit.allowed, .additional_rate_limits]')"
    return
  fi
  write_proxy_credential
  write_fake_curl "$name" '{"plan_type":"plus","rate_limit":{"allowed":false,"limit_reached":true,"primary_window":{"used_percent":100,"limit_window_seconds":18000,"reset_at":0}}}'
  output=$(run_web_usage "$name" --json 2>"$tmp/$name/err") || { failed "$name" "web refresh failed: $(<"$tmp/$name/err")"; return; }
  if ! printf '%s' "$output" | jq -e '.rate_limit.allowed == false and .rate_limit.limit_reached == true' >/dev/null; then
    failed "$name" "allowed false became $(printf '%s' "$output" | jq -c '.rate_limit.allowed')"
    return
  fi
  pass "$name"
}

# R10. CLIProxyAPI writes expired as an RFC3339 time; only a JSON true marks a
# credential expired (Windows treated any string as expired).
case_expired_time_string_is_usable() {
  local name=expired-time-string-usable output
  new_home "$name"
  mkdir -p "$tmp/$name"
  printf '%s\n' '{"type":"codex","access_token":"secret-usage-token","account_id":"workspace-1","email":"one@example.com","expired":"2026-12-25T00:00:00Z","disabled":false}' \
    > "$CLAUDEX_CODEX_AUTH_DIR/codex-one.json"
  output=$("$root/usage-limit" --accounts 2>"$tmp/$name/err") || { failed "$name" "listing failed: $(<"$tmp/$name/err")"; return; }
  if [[ "$output" != *'[*] 1. one@example.com'* || "$output" == *'(expired)'* ]]; then
    failed "$name" "an expiry time marked the account expired: $output"
  else pass "$name"; fi
}

# R11. The detail view names the plan instead of printing a raw value such as
# "Hc_consumption"; an unknown plan shows the neutral ChatGPT name.
case_plan_detail_names() {
  local name=plan-detail-names entry plan expected detail
  new_home "$name"
  mkdir -p "$tmp/$name"
  write_proxy_credential
  for entry in 'hc_consumption:Enterprise' 'prolite:Pro Lite' 'self_serve_business_usage_based:Business' 'quorum:ChatGPT'; do
    plan="${entry%%:*}"
    expected="${entry#*:}"
    write_fake_curl "$name" "{\"plan_type\":\"$plan\",\"rate_limit\":{\"allowed\":true,\"limit_reached\":false,\"primary_window\":{\"used_percent\":10,\"limit_window_seconds\":18000,\"reset_at\":0}}}"
    detail=$(run_web_usage "$name" 2>"$tmp/$name/err") || { failed "$name" "refresh failed for $plan: $(<"$tmp/$name/err")"; return; }
    if [[ "$detail" != *"Codex usage limits ($expected plan)"* ]]; then
      failed "$name" "plan $plan rendered as: ${detail%%$'\n'*}"
      return
    fi
  done
  pass "$name"
}

# Without /proc (macOS) the process identity is ps lstart output, which follows
# the caller's locale and time zone. Two sessions in different time zones must
# compute the same identity for one live lock owner.
case_identity_ignores_caller_locale() {
  local name=identity_ignores_caller_locale directory="$tmp/identity_ignores_caller_locale" first second body
  mkdir -p "$directory/bin"
  cat > "$directory/bin/ps" <<'FAKE_PS'
#!/bin/sh
printf '  Mon Dec 15 10:00:00 2026 %s %s\n' "${TZ:-local}" "${LC_ALL:-default}"
FAKE_PS
  chmod +x "$directory/bin/ps"
  for body in "codex-session process_identity" "usage-limit process_start_identity"; do
    set -- $body
    eval "$(awk -v name="$2" '$0 ~ "^" name "\\(\\) \\{" { on = 1 } on { print } on && /^}/ { exit }' "$root/$1" \
      | sed -e 's#/proc/#/nonexistent-proc/#g' -e 's#/bin/ps #ps #g')" \
      || { failed "$name" "could not load $2"; return; }
    unset CLAUDEX_TEST_PROCESS_IDENTITY CLAUDEX_TEST_REFRESH_PROCESS_IDENTITY
    first=$(PATH="$directory/bin:$PATH" TZ=Asia/Tokyo LC_ALL=POSIX "$2" "$$")
    second=$(PATH="$directory/bin:$PATH" TZ=America/New_York LC_ALL= "$2" "$$")
    if [[ -z "$first" || "$first" != "$second" ]]; then
      failed "$name" "$1 identity changed with the caller locale: '$first' vs '$second'"
      return
    fi
  done
  pass "$name"
}

# A bounded update step keeps its error output on both the timeout command
# path and the job control fallback used where no timeout command exists.
case_bounded_update_keeps_errors() {
  local name=bounded_update_keeps_errors directory="$tmp/bounded_update_keeps_errors" errors status mode
  mkdir -p "$directory"
  load_function "$root/self-update" run_bounded && load_function "$root/self-update" timeout_command \
    || { failed "$name" 'could not load run_bounded'; return; }
  for mode in timeout fallback; do
    if [[ "$mode" == fallback ]]; then timeout_command() { return 1; }; fi
    status=0
    errors=$(update_dir="$directory" kill_grace=1 run_bounded 20 bash -c 'printf "%s\n" "step failed: details" >&2; exit 3' 2>&1 >/dev/null) || status=$?
    if [[ "$status" != 3 || "$errors" != *'step failed: details'* ]]; then
      failed "$name" "$mode path returned $status with errors '$errors'"
      return
    fi
  done
  pass "$name"
}

# A custom launcher directory reached through a symbolic link is judged by the
# directory it points to, which is what PATH lookups use.
case_custom_bin_symlink_uses_target() {
  local name=custom_bin_symlink_uses_target directory="$tmp/custom_bin_symlink_uses_target" output status=0
  mkdir -p "$directory/safe" "$directory/open"
  chmod 755 "$directory/safe"; chmod 777 "$directory/open"
  ln -s "$directory/safe" "$directory/link-safe"
  ln -s "$directory/open" "$directory/link-open"
  load_function "$root/install.sh" fail && load_function "$root/install.sh" assert_custom_launcher_directory_safe \
    || { failed "$name" 'could not load the installer check'; return; }
  output=$( (assert_custom_launcher_directory_safe "$directory/link-safe") 2>&1) || status=$?
  if (( status != 0 )); then failed "$name" "a link to a private directory was refused: $output"; return; fi
  status=0
  output=$( (assert_custom_launcher_directory_safe "$directory/link-open") 2>&1) || status=$?
  if (( status == 0 )) || [[ "$output" != *'writable by other accounts'* ]]; then
    failed "$name" "a link to a world writable directory was accepted: $output"
    return
  fi
  pass "$name"
}

case_launcher_capability_and_auto_mode_cache() {
  local name=launcher_capability_and_auto_mode_cache dir="$tmp/cap_cache" cfg bin log status=0
  cfg="$dir/config"; bin="$dir/bin"; log="$dir/claude.log"
  mkdir -p "$cfg" "$bin"
  printf 'CLAUDEX_PROXY_TOKEN=cache-token\n' > "$cfg/env"
  cp "$root/settings.json" "$cfg/settings.json"
  cp "$root/preload.cjs" "$cfg/preload.cjs"
  cat > "$bin/claude" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CAP_CACHE_LOG"
case "${1:-}" in
  --version) printf '%s\n' '2.1.350 (test)' ;;
  --help)
    if [[ -n "${CLAUDEX_PRELOAD_PROBE_FILE:-}" && "${BUN_OPTIONS:-}" == *--preload* ]]; then
      printf 'ok\n' > "$CLAUDEX_PRELOAD_PROBE_FILE"
    fi
    printf '%s\n' '--model --agents --append-system-prompt --permission-mode --settings --effort --add-dir --plugin-dir'
    ;;
  auto-mode)
    printf '%s\n' '{"allow":["a"],"environment":["e"],"soft_deny":["s"],"hard_deny":["h"]}'
    ;;
  *) exit 0 ;;
esac
EOF
  cat > "$bin/curl" <<'EOF'
#!/usr/bin/env bash
out=""
while (( $# )); do
  case "$1" in --output) out="$2"; shift 2 ;; *) shift ;; esac
done
body='{"data":[{"id":"gpt-6.3-astra"},{"id":"gpt-6.2-sol"},{"id":"gpt-6.1-terra"},{"id":"gpt-6-luna"}]}'
if [[ -n "$out" ]]; then printf '%s\n' "$body" > "$out"; printf '200'
else printf '%s\n' "$body"; fi
EOF
  cat > "$dir/codex-session" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == status ]] && printf 'Codex: authenticated\n'
exit 0
EOF
  chmod +x "$bin/claude" "$bin/curl" "$dir/codex-session"
  local common_env=(
    HOME="$dir" PATH="$bin:/usr/bin:/bin"
    CLAUDEX_CONFIG_DIR="$cfg" CLAUDEX_TEST_MODE=0
    CLAUDEX_CODEX_SESSION_HELPER="$dir/codex-session"
    CLAUDEX_CURL_BIN="$bin/curl"
    CLAUDEX_SKIP_AUTH_WATCHER=1 CLAUDEX_SKIP_PROXY_WATCHER=1 CLAUDEX_SKIP_AUTO_UPDATE=1
    CLAUDEX_SKILL_BRIDGE=off CLAUDEX_USAGE_DISPLAY=off CLAUDEX_MOUSE_POINTER_SHAPE=off
    CAP_CACHE_LOG="$log"
  )
  env "${common_env[@]}" bash "$root/claudex" --sol cold-run >/dev/null 2>"$dir/err1" || status=$?
  if (( status != 0 )) || [[ "$(grep -cx -- '--help' "$log")" != 1 ]] || [[ "$(grep -cx -- 'auto-mode defaults' "$log")" != 1 ]]; then
    failed "$name" "cold run failed (status=$status, log=$(tr '\n' '|' <"$log"), err=$(cat "$dir/err1"))"; return
  fi
  : > "$log"
  env "${common_env[@]}" bash "$root/claudex" --sol warm-run >/dev/null 2>"$dir/err2" || status=$?
  if (( status != 0 )) || [[ "$(grep -cx -- '--help' "$log")" != 0 ]] || [[ "$(grep -cx -- 'auto-mode defaults' "$log")" != 0 ]]; then
    failed "$name" "warm run missed cache (status=$status, log=$(tr '\n' '|' <"$log"))"; return
  fi
  printf '\n' >> "$cfg/settings.json"
  : > "$log"
  env "${common_env[@]}" bash "$root/claudex" --sol edited-run >/dev/null 2>"$dir/err3" || status=$?
  if (( status != 0 )) || [[ "$(grep -cx -- '--help' "$log")" != 0 ]] || [[ "$(grep -cx -- 'auto-mode defaults' "$log")" != 1 ]]; then
    failed "$name" "settings edit cache invalidation failed (status=$status, log=$(tr '\n' '|' <"$log"))"; return
  fi
  : > "$log"
  env "${common_env[@]}" bash "$root/claudex" --doctor >/dev/null 2>"$dir/err4" || status=$?
  if (( status != 0 )) || [[ "$(grep -cx -- '--help' "$log")" != 1 ]] || [[ "$(grep -cx -- 'auto-mode defaults' "$log")" != 1 ]]; then
    failed "$name" "doctor did not bypass cache (status=$status, log=$(tr '\n' '|' <"$log"))"; return
  fi
  pass "$name"
}

case_self_update_backoff_deferral() {
  local name=self_update_backoff_deferral dir="$tmp/su_backoff" cfg bin log now status=0
  cfg="$dir/config"; bin="$dir/bin"; log="$dir/su.log"
  mkdir -p "$cfg/update/claudex" "$bin"
  printf 'CLAUDEX_PROXY_TOKEN=tok\n' > "$cfg/env"
  cp "$root/settings.json" "$cfg/settings.json"
  cat > "$bin/claude" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in --version) printf '2.1.350\n' ;; *) exit 0 ;; esac
EOF
  cat > "$cfg/self-update" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$SU_BACKOFF_LOG"
exit 0
EOF
  chmod +x "$bin/claude" "$cfg/self-update"
  now=$(date +%s)
  printf '{"schema":1,"version":"1.7.4","method":"archive","binDir":"/tmp","repository":"BeamoTech/Claudex"}\n' > "$cfg/install.json"
  # Active failure backoff (nextAttemptAt in future) must defer even when an update is available.
  printf '{"schemaVersion":1,"currentVersion":"1.7.4","availableVersion":"1.8.0","lastCheckedAt":%s,"failureCount":1,"nextAttemptAt":%s}\n' "$((now - 60))" "$((now + 3600))" > "$cfg/update/claudex/state.json"
  : > "$log"
  env HOME="$dir" PATH="$bin:/usr/bin:/bin" CLAUDEX_CONFIG_DIR="$cfg" CLAUDEX_TEST_MODE=0 \
    CLAUDEX_CLAUDE_AUTO_UPDATE=off CLAUDEX_AUTO_UPDATE=on SU_BACKOFF_LOG="$log" \
    bash "$root/claudex" --version >/dev/null 2>&1 || status=$?
  sleep 0.2
  if (( status != 0 )) || [[ -s "$log" ]]; then
    failed "$name" "active failure backoff was not deferred (status=$status, log=$(cat "$log"))"; return
  fi
  # Elapsed failure backoff (nextAttemptAt in past) must retry even within the 24h check interval.
  printf '{"schemaVersion":1,"currentVersion":"1.7.4","availableVersion":"1.7.4","lastCheckedAt":%s,"failureCount":1,"nextAttemptAt":%s}\n' "$((now - 600))" "$((now - 1))" > "$cfg/update/claudex/state.json"
  : > "$log"
  env HOME="$dir" PATH="$bin:/usr/bin:/bin" CLAUDEX_CONFIG_DIR="$cfg" CLAUDEX_TEST_MODE=0 \
    CLAUDEX_CLAUDE_AUTO_UPDATE=off CLAUDEX_AUTO_UPDATE=on SU_BACKOFF_LOG="$log" \
    bash "$root/claudex" --version >/dev/null 2>&1 || status=$?
  local attempt=0
  while (( attempt < 50 )) && [[ ! -s "$log" ]]; do sleep 0.05; attempt=$((attempt + 1)); done
  if (( status != 0 )) || [[ ! -s "$log" ]]; then
    failed "$name" "elapsed failure backoff did not retry (status=$status)"; return
  fi
  pass "$name"
}

for case_name in \
  case_lock_release_race \
  case_release_failure_keeps_sync_status \
  case_usage_refresh_lock_release_race \
  case_relaxed_auth_validation \
  case_same_workspace_member_switch \
  case_unknown_identity_switch \
  case_watcher_invalid_backoff \
  case_appserver_returns_promptly \
  case_appserver_window_without_duration \
  case_missing_used_percent_is_unknown \
  case_curl_config_removed_on_interrupt \
  case_statusline_current_usage_fallback \
  case_lock_age_and_racy_reads \
  case_identity_ignores_caller_locale \
  case_bounded_update_keeps_errors \
  case_custom_bin_symlink_uses_target \
  case_bridge_has_no_refresh_token \
  case_near_expiry_refresh_through_codex \
  case_recent_refresh_attempt_not_retried \
  case_expired_token_refresh_failure \
  case_watcher_refreshes_near_expiry \
  case_logged_out_message \
  case_logout_without_lock \
  case_logout_during_stalled_sync \
  case_refresh_during_stalled_sync \
  case_appserver_error_fails_promptly \
  case_allowed_false_preserved \
  case_expired_time_string_is_usable \
  case_plan_detail_names \
  case_launcher_capability_and_auto_mode_cache \
  case_self_update_backoff_deferral; do
  if [[ -z "${CLAUDEX_HELPER_AUDIT_CASES:-}" || " $CLAUDEX_HELPER_AUDIT_CASES " == *" ${case_name#case_} "* ]]; then
    "$case_name"
  fi
done

if (( failures > 0 )); then
  printf 'helper audit regressions: %s failed\n' "$failures" >&2
  exit 1
fi
printf '%s\n' 'helper audit regressions passed'
