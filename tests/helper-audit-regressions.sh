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
if [[ "${1:-}" == -c ]]; then shift 2; fi
if [[ "${1:-}" == login && "${2:-}" == status ]]; then
  [[ -z "${FAKE_CODEX_STATUS_LOG:-}" ]] || printf '%s\n' status >> "$FAKE_CODEX_STATUS_LOG"
  exit 0
fi
if [[ "${1:-}" == app-server ]]; then
  IFS= read -r _
  printf '%s\n' '{"id":1,"result":{"ready":true}}'
  IFS= read -r _
  IFS= read -r _
  if [[ -n "${FAKE_APPSERVER_RESPONSE:-}" ]]; then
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
  case_lock_age_and_racy_reads; do
  if [[ -z "${CLAUDEX_HELPER_AUDIT_CASES:-}" || " $CLAUDEX_HELPER_AUDIT_CASES " == *" ${case_name#case_} "* ]]; then
    "$case_name"
  fi
done

if (( failures > 0 )); then
  printf 'helper audit regressions: %s failed\n' "$failures" >&2
  exit 1
fi
printf '%s\n' 'helper audit regressions passed'
