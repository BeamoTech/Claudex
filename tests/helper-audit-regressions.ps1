# Windows regressions for the 2026-12 helper audit: credential bridge locking
# and validation, the auth watcher, usage-limit argument binding and windows,
# and the status line fallback. Every case runs even when an earlier one
# fails, so one run reports all regressions. Keep this file ASCII only.
$ErrorActionPreference = 'Continue'
Set-StrictMode -Version 2.0

if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    Write-Output 'Windows helper audit regressions skipped on non-Windows host'
    return
}

$root = Split-Path -Parent $PSScriptRoot
$shell = (Get-Process -Id $PID).Path
$sessionHelper = Join-Path $root 'codex-session.ps1'
$usageHelper = Join-Path $root 'usage-limit.ps1'
$statusHelper = Join-Path $root 'statusline.ps1'
$utf8 = New-Object Text.UTF8Encoding($false)
$middleDot = [string] [char] 0x00B7
$temporary = Join-Path ([IO.Path]::GetTempPath()) ('claudex-helper-audit-' + [guid]::NewGuid().ToString('N'))
$fakeBin = Join-Path $temporary 'bin'
[IO.Directory]::CreateDirectory($fakeBin) | Out-Null
$script:failures = 0
$script:managedVariables = @(
    'CLAUDEX_CONFIG_DIR', 'CODEX_HOME', 'CLAUDEX_CODEX_AUTH_DIR', 'CLAUDEX_CODEX_SOURCE_AUTH_FILE', 'CLAUDE_CONFIG_DIR',
    'CLAUDEX_TEST_MODE', 'CLAUDEX_TEST_LOCK_MATCH', 'CLAUDEX_TEST_LOCK_AFTER_RENAME_READY', 'CLAUDEX_TEST_LOCK_AFTER_RENAME_CONTINUE',
    'CLAUDEX_TEST_SESSION_SYNC_LOCK_WAIT_READY_FILE', 'CLAUDEX_AUTH_WATCH_SECONDS', 'CLAUDEX_AUTH_WATCH_READY_FILE',
    'FAKE_CODEX_STATUS_LOG', 'CLAUDEX_CURL_BIN', 'CLAUDEX_USAGE_SOURCE', 'CLAUDEX_INSECURE_TEST_ALLOW_USAGE_URL',
    'CLAUDEX_USAGE_URL', 'FAKE_CURL_RESPONSE', 'CLAUDEX_USAGE_DISPLAY', 'CLAUDEX_STATUSLINE_COLUMNS', 'CLAUDEX_CODEX_AUTH_FILE',
    'FAKE_APPSERVER_RESPONSE', 'CLAUDEX_TEST_REFRESH_LOCK_AFTER_RENAME_READY_FILE',
    'CLAUDEX_TEST_REFRESH_LOCK_AFTER_RENAME_CONTINUE_FILE', 'CLAUDEX_TEST_REFRESH_LOCK_CONTENDED_READY_FILE'
)
$savedEnvironment = @{}
foreach ($name in $script:managedVariables + @('PATH')) { $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process') }
$env:PATH = $fakeBin + [IO.Path]::PathSeparator + $env:PATH

[IO.File]::WriteAllText((Join-Path $fakeBin 'codex.ps1'), @'
$arguments = @($args)
if ($arguments.Count -ge 4 -and $arguments[0] -eq '-c' -and $arguments[2] -eq 'login' -and $arguments[3] -eq 'status') {
    if ($env:FAKE_CODEX_STATUS_LOG) { [IO.File]::AppendAllText($env:FAKE_CODEX_STATUS_LOG, "status`n") }
    exit 0
}
if ($arguments.Count -ge 1 -and $arguments[0] -eq 'app-server' -and $env:FAKE_APPSERVER_RESPONSE) {
    Write-Output '{"id":1,"result":{}}'
    Write-Output ('{"id":2,"result":' + [IO.File]::ReadAllText($env:FAKE_APPSERVER_RESPONSE) + '}')
    exit 0
}
exit 2
'@, $utf8)
[IO.File]::WriteAllText((Join-Path $fakeBin 'curl.cmd'), "@type `"%FAKE_CURL_RESPONSE%`"`r`n", $utf8)

function Write-Pass([string] $Name) { Write-Output "ok   $Name" }
function Write-Fail([string] $Name, [string] $Message) {
    [Console]::Error.WriteLine("FAIL ${Name}: $Message")
    $script:failures++
}

function Wait-TestPath([string] $Path, [int] $Seconds = 30) {
    $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
    while (-not (Test-Path -LiteralPath $Path) -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 20 }
    return (Test-Path -LiteralPath $Path)
}

function ConvertTo-Base64Url([string] $Text) {
    return [Convert]::ToBase64String($utf8.GetBytes($Text)).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function New-IdToken([string] $Account, [string] $User, [string] $Email) {
    $claims = '{"email":"' + $Email + '","https://api.openai.com/auth":{"chatgpt_account_id":"' + $Account + '","chatgpt_user_id":"' + $User + '"}}'
    return (ConvertTo-Base64Url '{"alg":"none"}') + '.' + (ConvertTo-Base64Url $claims) + '.sig'
}

function Use-TestHome([string] $Name) {
    foreach ($variable in $script:managedVariables) { Remove-Item -LiteralPath "Env:$variable" -ErrorAction SilentlyContinue }
    $caseRoot = Join-Path $temporary $Name
    $env:CLAUDEX_CONFIG_DIR = Join-Path $caseRoot 'config'
    $env:CODEX_HOME = Join-Path $caseRoot 'codex'
    $env:CLAUDEX_CODEX_AUTH_DIR = Join-Path $env:CLAUDEX_CONFIG_DIR 'codex-accounts'
    foreach ($directory in @($env:CODEX_HOME, $env:CLAUDEX_CODEX_AUTH_DIR, (Join-Path $env:CLAUDEX_CONFIG_DIR 'usage-cache'))) {
        [IO.Directory]::CreateDirectory($directory) | Out-Null
    }
    return $caseRoot
}

function Write-SourceAuth([string] $Json) {
    [IO.File]::WriteAllText((Join-Path $env:CODEX_HOME 'auth.json'), $Json, $utf8)
}

function Invoke-Helper([string] $Script, [string[]] $Arguments, [string] $HostPath = $shell) {
    $output = & $HostPath -NoLogo -NoProfile -ExecutionPolicy Bypass -File $Script @Arguments 2>&1 | Out-String
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
}

# claudex.ps1 runs `& $usageHelper @usageArguments` in process. Reproduce that
# array splatting exactly: `powershell -File` would instead strip one dash and
# bind `--json` by name, hiding the positional binding bug.
function Invoke-SplattedHelper([string] $Script, [string[]] $Arguments) {
    $quoted = @($Arguments | ForEach-Object { "'" + $_.Replace("'", "''") + "'" }) -join ', '
    $command = "`$forwarded = @($quoted); & '" + $Script.Replace("'", "''") + "' @forwarded; exit `$LASTEXITCODE"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    $output = & $shell -NoLogo -NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded 2>&1 | Out-String
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
}

function Start-Helper([string] $Script, [string[]] $Arguments, [string] $LogBase) {
    $process = Start-Process -FilePath $shell -PassThru -WindowStyle Hidden `
        -ArgumentList (@('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $Script + '"')) + $Arguments) `
        -RedirectStandardOutput ($LogBase + '.out') -RedirectStandardError ($LogBase + '.err')
    $null = $process.Handle
    return $process
}

function Stop-Helper($Process) {
    if ($null -eq $Process) { return }
    try { if (-not $Process.HasExited) { Stop-Process -Id $Process.Id -Force -ErrorAction SilentlyContinue } } catch { }
    try { $null = $Process.WaitForExit(5000) } catch { }
}

$validAuth = '{"OPENAI_API_KEY":null,"auth_mode":"chatgpt","tokens":{"access_token":"access","refresh_token":"refresh","account_id":"account"}}'

# 1. A contender must never restore the releasing owner's quarantine as a
# live lock; before the fix the watcher kept the lock for its whole life.
function Test-LockReleaseRace {
    $name = 'lock-release-race'
    $caseRoot = Use-TestHome $name
    Write-SourceAuth $validAuth
    $lock = Join-Path $env:CLAUDEX_CODEX_AUTH_DIR '.codex-session-sync.lock'
    $env:CLAUDEX_TEST_MODE = '1'
    $env:CLAUDEX_TEST_LOCK_MATCH = '.codex-session-sync.lock'
    $env:CLAUDEX_TEST_LOCK_AFTER_RENAME_READY = Join-Path $caseRoot 'released'
    $env:CLAUDEX_TEST_LOCK_AFTER_RENAME_CONTINUE = Join-Path $caseRoot 'continue'
    $env:CLAUDEX_AUTH_WATCH_SECONDS = '1'
    $watcher = Start-Helper $sessionHelper @('watch', '-ParentProcessId', [string] $PID) (Join-Path $caseRoot 'watcher')
    $contender = $null
    try {
        if (-not (Wait-TestPath $env:CLAUDEX_TEST_LOCK_AFTER_RENAME_READY 60)) { Write-Fail $name 'watcher never released its lock'; return }
        Remove-Item Env:CLAUDEX_TEST_LOCK_AFTER_RENAME_READY, Env:CLAUDEX_TEST_LOCK_AFTER_RENAME_CONTINUE
        # A release that stalls between its rename and its cleanup for longer
        # than any grace period must still never be restored as the lock.
        Start-Sleep -Milliseconds 2500
        $env:CLAUDEX_TEST_SESSION_SYNC_LOCK_WAIT_READY_FILE = Join-Path $caseRoot 'contending'
        $contender = Start-Helper $sessionHelper @('sync') (Join-Path $caseRoot 'contender')
        [void] (Wait-TestPath $env:CLAUDEX_TEST_SESSION_SYNC_LOCK_WAIT_READY_FILE 60)
        # Let the contender run barrier recovery while the release is paused
        # between its rename and its verification.
        Start-Sleep -Milliseconds 1500
        [IO.File]::WriteAllText((Join-Path $caseRoot 'continue'), '', $utf8)
        if (-not $contender.WaitForExit(90000)) { Write-Fail $name 'contender did not finish'; return }
        $quarantines = @(Get-ChildItem -LiteralPath $env:CLAUDEX_CODEX_AUTH_DIR -Directory -Force -Filter '.codex-session-sync.lock.quarantine.*' -ErrorAction SilentlyContinue)
        if ($contender.ExitCode -ne 0) {
            Write-Fail $name ("contender failed with $($contender.ExitCode): " + [IO.File]::ReadAllText((Join-Path $caseRoot 'contender.err')))
        } elseif ((Test-Path -LiteralPath $lock) -or $quarantines.Count -gt 0) {
            Write-Fail $name 'lock or quarantine remained after both owners released'
        } else { Write-Pass $name }
    } finally {
        Stop-Helper $contender
        Stop-Helper $watcher
    }
}

# 4. Current Codex auth files may omit auth_mode and tokens.account_id; the
# account comes from the ID token. Malformed and API key files still fail.
function Test-RelaxedAuthValidation {
    $name = 'relaxed-auth-validation'
    [void] (Use-TestHome $name)
    $token = New-IdToken 'workspace-1' 'user-1' 'one@example.com'
    Write-SourceAuth ('{"OPENAI_API_KEY":null,"last_refresh":"2026-12-01T00:00:00Z","tokens":{"id_token":"' + $token + '","access_token":"access","refresh_token":"refresh"}}')
    $result = Invoke-Helper $sessionHelper @('sync')
    if ($result.ExitCode -ne 0) { Write-Fail $name "valid auth without auth_mode/account_id rejected: $($result.Output)"; return }
    $bridge = [IO.File]::ReadAllText((Join-Path $env:CLAUDEX_CODEX_AUTH_DIR 'codex-claudex-managed.json')) | ConvertFrom-Json
    if ($bridge.account_id -ne 'workspace-1' -or $bridge.email -ne 'one@example.com') { Write-Fail $name 'account_id was not derived from the ID token'; return }
    $emptyClaim = New-IdToken '' 'user-1' 'one@example.com'
    $falseClaim = (ConvertTo-Base64Url '{"alg":"none"}') + '.' + (ConvertTo-Base64Url '{"https://api.openai.com/auth":{"chatgpt_account_id":false}}') + '.sig'
    foreach ($malformed in @(
        ('{"auth_mode":"chatgpt","tokens":{"id_token":"' + $emptyClaim + '","access_token":"a","refresh_token":"r"}}'),
        ('{"auth_mode":"chatgpt","tokens":{"id_token":"' + $falseClaim + '","access_token":"a","refresh_token":"r"}}'),
        '{"auth_mode":"apikey","OPENAI_API_KEY":"sk-test","tokens":{"access_token":"a","refresh_token":"r","account_id":"x"}}',
        '{"OPENAI_API_KEY":"sk-test","tokens":{"access_token":"a","refresh_token":"r","account_id":"x"}}',
        '{"auth_mode":"chatgpt","tokens":{"access_token":"","refresh_token":"r","account_id":"x"}}',
        '{"auth_mode":"chatgpt","tokens":{"access_token":"a","refresh_token":"r","account_id":7}}',
        '{"auth_mode":"chatgpt","tokens":{"access_token":"a","refresh_token":"r"}}',
        '{"auth_mode":"chatgpt","tokens":{"access_token":"a","refresh_token":"r","account_id":""}}',
        '{"auth_mode":"chatgpt","tokens":"broken"}',
        'not json')) {
        Write-SourceAuth $malformed
        $result = Invoke-Helper $sessionHelper @('sync')
        if ($result.ExitCode -ne 14) { Write-Fail $name "malformed auth accepted or misreported ($($result.ExitCode)): $malformed"; return }
    }
    Write-Pass $name
}

# 10. A different member of the same workspace keeps account_id; the user
# claim must still clear account scoped usage state.
function Test-SameWorkspaceMemberSwitch {
    $name = 'same-workspace-member-switch'
    [void] (Use-TestHome $name)
    $usageCache = Join-Path $env:CLAUDEX_CONFIG_DIR 'usage-cache'
    $summary = Join-Path $usageCache 'summary'
    $selection = Join-Path $env:CLAUDEX_CONFIG_DIR 'codex-usage-account'
    $first = New-IdToken 'workspace-1' 'user-1' 'one@example.com'
    $second = New-IdToken 'workspace-1' 'user-2' 'two@example.com'
    Write-SourceAuth ('{"auth_mode":"chatgpt","tokens":{"id_token":"' + $first + '","access_token":"access-1","refresh_token":"refresh-1","account_id":"workspace-1"}}')
    if ((Invoke-Helper $sessionHelper @('sync')).ExitCode -ne 0) { Write-Fail $name 'initial sync failed'; return }
    [IO.Directory]::CreateDirectory($usageCache) | Out-Null
    [IO.File]::WriteAllText($summary, "Codex 5h 10% left`n", $utf8)
    [IO.File]::WriteAllText($selection, "codex-claudex-managed.json`n", $utf8)
    Write-SourceAuth ('{"auth_mode":"chatgpt","tokens":{"id_token":"' + $second + '","access_token":"access-2","refresh_token":"refresh-2","account_id":"workspace-1"}}')
    if ((Invoke-Helper $sessionHelper @('sync')).ExitCode -ne 0) { Write-Fail $name 'second sync failed'; return }
    if ((Test-Path -LiteralPath $summary) -or (Test-Path -LiteralPath $selection)) { Write-Fail $name 'cached usage or account selection survived a member switch'; return }
    [IO.Directory]::CreateDirectory($usageCache) | Out-Null
    [IO.File]::WriteAllText($summary, "Codex 5h 10% left`n", $utf8)
    Write-SourceAuth ('{"auth_mode":"chatgpt","tokens":{"id_token":"' + $second + '","access_token":"access-3","refresh_token":"refresh-3","account_id":"workspace-1"}}')
    if ((Invoke-Helper $sessionHelper @('sync')).ExitCode -ne 0) { Write-Fail $name 'refresh sync failed'; return }
    if (-not (Test-Path -LiteralPath $summary)) { Write-Fail $name 'a same member token refresh cleared usage state'; return }
    Write-Pass $name
}

# 10b. Credentials of one account without a member identity cannot be told apart,
# so switching between two of them must still clear account scoped state.
function Test-UnknownIdentitySwitch {
    $name = 'unknown-identity-switch'
    [void] (Use-TestHome $name)
    $usageCache = Join-Path $env:CLAUDEX_CONFIG_DIR 'usage-cache'
    $summary = Join-Path $usageCache 'summary'
    $selection = Join-Path $env:CLAUDEX_CONFIG_DIR 'codex-usage-account'
    Write-SourceAuth '{"auth_mode":"chatgpt","tokens":{"access_token":"access-a","refresh_token":"refresh-a","account_id":"workspace-1"}}'
    if ((Invoke-Helper $sessionHelper @('sync')).ExitCode -ne 0) { Write-Fail $name 'initial sync failed'; return }
    [IO.Directory]::CreateDirectory($usageCache) | Out-Null
    [IO.File]::WriteAllText($summary, "Codex 5h 10% left`n", $utf8)
    [IO.File]::WriteAllText($selection, "codex-claudex-managed.json`n", $utf8)
    Write-SourceAuth '{"auth_mode":"chatgpt","tokens":{"access_token":"access-b","refresh_token":"refresh-b","account_id":"workspace-1"}}'
    if ((Invoke-Helper $sessionHelper @('sync')).ExitCode -ne 0) { Write-Fail $name 'second sync failed'; return }
    if ((Test-Path -LiteralPath $summary) -or (Test-Path -LiteralPath $selection)) { Write-Fail $name 'cached usage or account selection survived a switch between unidentified credentials'; return }
    Write-Pass $name
}

# 5. An invalid auth.json must not be resynchronized on every poll.
function Test-WatcherInvalidBackoff {
    $name = 'watcher-invalid-backoff'
    $caseRoot = Use-TestHome $name
    Write-SourceAuth $validAuth
    $env:CLAUDEX_AUTH_WATCH_SECONDS = '1'
    $env:CLAUDEX_AUTH_WATCH_READY_FILE = Join-Path $caseRoot 'ready'
    $statusLog = Join-Path $caseRoot 'status.log'
    $env:FAKE_CODEX_STATUS_LOG = $statusLog
    $watcher = Start-Helper $sessionHelper @('watch', '-ParentProcessId', [string] $PID) (Join-Path $caseRoot 'watcher')
    try {
        if (-not (Wait-TestPath $env:CLAUDEX_AUTH_WATCH_READY_FILE 60)) { Write-Fail $name 'watcher never became ready'; return }
        [IO.File]::WriteAllText($statusLog, '', $utf8)
        Write-SourceAuth '{"auth_mode":"chatgpt","tokens":{"access_token":"","refresh_token":"refresh"}}'
        Start-Sleep -Seconds 14
    } finally { Stop-Helper $watcher }
    $count = @([IO.File]::ReadAllLines($statusLog) | Where-Object { $_ -eq 'status' }).Count
    if ($count -gt 4) { Write-Fail $name "invalid credentials were resynchronized $count times in 14 seconds" }
    elseif ($count -lt 1) { Write-Fail $name 'the invalid credential change was never synchronized' }
    else { Write-Pass $name }
}

# 6. PowerShell 7 must keep last_refresh as the original ISO 8601 string.
function Test-LastRefreshPreserved {
    $name = 'last-refresh-preserved'
    [void] (Use-TestHome $name)
    $refresh = '2026-07-15T01:00:00.123456Z'
    Write-SourceAuth ('{"auth_mode":"chatgpt","last_refresh":"' + $refresh + '","tokens":{"access_token":"access","refresh_token":"refresh","account_id":"account"}}')
    $hosts = @($shell)
    $pwsh = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($pwsh) { $hosts += $pwsh.Source } else { Write-Output "note $name : pwsh is not installed; only Windows PowerShell was checked" }
    foreach ($candidateHost in $hosts) {
        Remove-Item -LiteralPath (Join-Path $env:CLAUDEX_CODEX_AUTH_DIR 'codex-claudex-managed.json') -Force -ErrorAction SilentlyContinue
        $result = Invoke-Helper $sessionHelper @('sync') $candidateHost
        if ($result.ExitCode -ne 0) { Write-Fail $name "sync failed under ${candidateHost}: $($result.Output)"; return }
        $bridgeText = [IO.File]::ReadAllText((Join-Path $env:CLAUDEX_CODEX_AUTH_DIR 'codex-claudex-managed.json'))
        if (-not $bridgeText.Contains('"last_refresh":"' + $refresh + '"')) { Write-Fail $name "last_refresh changed under ${candidateHost}: $bridgeText"; return }
    }
    Write-Pass $name
}

function Write-UsageFixture([string] $CaseRoot, [string] $Response) {
    [IO.File]::WriteAllText((Join-Path $env:CLAUDEX_CODEX_AUTH_DIR 'codex-one.json'),
        '{"type":"codex","access_token":"secret-usage-token","refresh_token":"r","account_id":"workspace-1","email":"one@example.com"}', $utf8)
    $responseFile = Join-Path $CaseRoot 'response.json'
    [IO.File]::WriteAllText($responseFile, $Response, $utf8)
    $env:FAKE_CURL_RESPONSE = $responseFile
    $env:CLAUDEX_CURL_BIN = Join-Path $fakeBin 'curl.cmd'
    $env:CLAUDEX_USAGE_SOURCE = 'web'
    $env:CLAUDEX_INSECURE_TEST_ALLOW_USAGE_URL = '1'
    $env:CLAUDEX_USAGE_URL = 'http://127.0.0.1:9/usage'
}

# 2. The launcher forwards `claudex --usage-limit --json` unchanged; GNU
# style options must bind instead of landing in -LockToken.
function Test-UsageLimitArgumentBinding {
    $name = 'usage-limit-argument-binding'
    $caseRoot = Use-TestHome $name
    $cache = Join-Path $env:CLAUDEX_CONFIG_DIR 'usage-cache'
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    [IO.File]::WriteAllText((Join-Path $cache 'limits.json'), ('{"version":1,"fetched_at":' + $now + ',"source":"web","plan_type":"plus","rate_limit":{"allowed":true,"limit_reached":false,"primary_window":{"used_percent":25,"limit_window_seconds":18000,"reset_after_seconds":0,"reset_at":0},"secondary_window":null},"code_review_rate_limit":null,"additional_rate_limits":[],"credits":null,"spend_control_reached":false,"rate_limit_reached_type":null,"reset_credits_available":0}'), $utf8)
    [IO.File]::WriteAllText((Join-Path $cache 'last-success'), "$now`n", $utf8)
    foreach ($arguments in @(@('--cached', '--json'), @('--json', '--cached'))) {
        $result = Invoke-SplattedHelper $usageHelper $arguments
        $parsed = $null
        try { $parsed = $result.Output | ConvertFrom-Json } catch { }
        if ($result.ExitCode -ne 0 -or $null -eq $parsed -or $parsed.version -ne 1) {
            Write-Fail $name "$($arguments -join ' ') did not print the cached JSON ($($result.ExitCode)): $($result.Output)"; return
        }
    }
    # claudex.ps1 forwards no options as a splatted $null.
    $command = "`$forwarded = `$null; & '" + $usageHelper.Replace("'", "''") + "' @forwarded; exit `$LASTEXITCODE"
    $output = & $shell -NoLogo -NoProfile -ExecutionPolicy Bypass -EncodedCommand ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))) 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0 -or $output.Contains('unknown argument')) { Write-Fail $name "a forwarded null argument was rejected: $output"; return }
    $result = Invoke-SplattedHelper $usageHelper @('--cached')
    if ($result.ExitCode -ne 0 -or -not $result.Output.Contains('Codex 5-hour: 75% remaining')) { Write-Fail $name "--cached did not render the cached detail: $($result.Output)"; return }
    Write-UsageFixture $caseRoot '{"plan_type":"plus","rate_limit":{"allowed":true,"limit_reached":false,"primary_window":{"used_percent":40,"limit_window_seconds":18000,"reset_at":0}}}'
    $result = Invoke-SplattedHelper $usageHelper @('--refresh', '--json')
    $parsed = $null
    try { $parsed = $result.Output | ConvertFrom-Json } catch { }
    if ($result.ExitCode -ne 0 -or $null -eq $parsed -or $parsed.rate_limit.primary_window.used_percent -ne 40) { Write-Fail $name "--refresh --json did not refresh: $($result.Output)"; return }
    $result = Invoke-SplattedHelper $usageHelper @('--help')
    if ($result.ExitCode -ne 0 -or -not $result.Output.Contains('Usage: claudex --usage-limit')) { Write-Fail $name "--help failed: $($result.Output)"; return }
    $result = Invoke-SplattedHelper $usageHelper @('--bogus')
    if ($result.ExitCode -ne 2 -or -not $result.Output.Contains('unknown argument: --bogus')) { Write-Fail $name "unknown argument was accepted ($($result.ExitCode)): $($result.Output)"; return }
    Write-Pass $name
}

# 9. Code review or additional limits with no windows are valid responses.
function Test-NullWindowsAccepted {
    $name = 'null-rate-limit-windows'
    $caseRoot = Use-TestHome $name
    Write-UsageFixture $caseRoot '{"plan_type":"plus","rate_limit":{"allowed":true,"limit_reached":false,"primary_window":{"used_percent":10,"limit_window_seconds":18000,"reset_at":0},"secondary_window":{"used_percent":30,"limit_window_seconds":604800,"reset_at":0}},"code_review_rate_limit":{"allowed":true,"limit_reached":false,"primary_window":null,"secondary_window":null},"additional_rate_limits":[{"limit_name":"Spark","metered_feature":"spark","rate_limit":{"allowed":true,"limit_reached":false,"primary_window":null,"secondary_window":null}}]}'
    $result = Invoke-Helper $usageHelper @()
    if ($result.ExitCode -ne 0 -or -not $result.Output.Contains('Codex 7-day: 70% remaining (30% used)')) { Write-Fail $name "refresh rejected null windows ($($result.ExitCode)): $($result.Output)"; return }
    Write-Pass $name
}

# 1b. The usage refresh lock had the same release race as the credential
# lock: a contender restored the releasing refresher's quarantine as the
# canonical lock, which then outlived the refresher.
function Test-UsageRefreshLockReleaseRace {
    $name = 'usage-refresh-lock-release-race'
    $caseRoot = Use-TestHome $name
    $lock = Join-Path $env:CLAUDEX_CONFIG_DIR 'usage-cache\refresh.lock'
    $responseFile = Join-Path $caseRoot 'appserver.json'
    [IO.File]::WriteAllText($responseFile, '{"rateLimits":{"limitId":"codex","planType":"plus","primary":{"usedPercent":25,"windowDurationMins":300,"resetsAt":0}},"rateLimitsByLimitId":{}}', $utf8)
    $env:FAKE_APPSERVER_RESPONSE = $responseFile
    $env:CLAUDEX_USAGE_SOURCE = 'app-server'
    $env:CLAUDEX_TEST_MODE = '1'
    $released = Join-Path $caseRoot 'released'; $continue = Join-Path $caseRoot 'continue'; $contended = Join-Path $caseRoot 'contended'
    $env:CLAUDEX_TEST_REFRESH_LOCK_AFTER_RENAME_READY_FILE = $released
    $env:CLAUDEX_TEST_REFRESH_LOCK_AFTER_RENAME_CONTINUE_FILE = $continue
    $owner = $null; $contender = $null
    try {
        $owner = Start-Helper $usageHelper @('-RefreshCache') (Join-Path $caseRoot 'a')
        Remove-Item Env:CLAUDEX_TEST_REFRESH_LOCK_AFTER_RENAME_READY_FILE, Env:CLAUDEX_TEST_REFRESH_LOCK_AFTER_RENAME_CONTINUE_FILE -ErrorAction SilentlyContinue
        if (-not (Wait-TestPath $released)) { Write-Fail $name 'refresher never released its lock'; return }
        # A release that stalls between its rename and its cleanup for longer
        # than any grace period must still never be restored as the lock.
        Start-Sleep -Milliseconds 2500
        $env:CLAUDEX_TEST_REFRESH_LOCK_CONTENDED_READY_FILE = $contended
        $contender = Start-Helper $usageHelper @('-RefreshCache') (Join-Path $caseRoot 'b')
        Remove-Item Env:CLAUDEX_TEST_REFRESH_LOCK_CONTENDED_READY_FILE -ErrorAction SilentlyContinue
        [void] (Wait-TestPath $contended)
        $restored = Test-Path -LiteralPath $lock -PathType Container
        [IO.File]::WriteAllText($continue, "continue`n", $utf8)
        $ownerExited = $owner.WaitForExit(30000); $contenderExited = $contender.WaitForExit(30000)
        $leftovers = @(Get-ChildItem -LiteralPath (Split-Path $lock) -Directory -Filter 'refresh.lock*' -ErrorAction SilentlyContinue)
        if ($restored) { Write-Fail $name "contender restored the releasing owner's barrier as the canonical lock" }
        elseif (-not $ownerExited -or -not $contenderExited) { Write-Fail $name 'a refresher did not exit' }
        elseif ($owner.ExitCode -ne 0 -or $contender.ExitCode -ne 0) { Write-Fail $name "refresh failed (A $($owner.ExitCode), B $($contender.ExitCode))" }
        elseif ($leftovers.Count -gt 0) { Write-Fail $name "lock or quarantine remained: $(($leftovers | ForEach-Object Name) -join ', ')" }
        else { Write-Pass $name }
    } finally {
        if (-not (Test-Path -LiteralPath $continue)) { [IO.File]::WriteAllText($continue, "continue`n", $utf8) }
        Stop-Helper $owner; Stop-Helper $contender
    }
}

# An app-server window without a positive duration cannot be labeled. Unix
# drops just that window; Windows must not reject the whole refresh.
function Test-AppServerWindowWithoutDuration {
    $name = 'app-server-window-without-duration'
    $caseRoot = Use-TestHome $name
    $responseFile = Join-Path $caseRoot 'appserver.json'
    [IO.File]::WriteAllText($responseFile, '{"rateLimits":{"limitId":"codex","planType":"plus","primary":{"usedPercent":25,"windowDurationMins":300,"resetsAt":0},"secondary":{"usedPercent":40,"windowDurationMins":null,"resetsAt":0}},"rateLimitsByLimitId":{"spark":{"limitId":"spark","limitName":"Spark","primary":{"usedPercent":5}}}}', $utf8)
    $env:FAKE_APPSERVER_RESPONSE = $responseFile
    $env:CLAUDEX_USAGE_SOURCE = 'app-server'
    $result = Invoke-Helper $usageHelper @()
    if ($result.ExitCode -ne 0 -or -not $result.Output.Contains('Codex 5-hour: 75% remaining (25% used)')) {
        Write-Fail $name "refresh rejected a window without a duration ($($result.ExitCode)): $($result.Output)"
    } elseif ($result.Output.Contains('40% used')) {
        Write-Fail $name "a window without a duration was displayed: $($result.Output)"
    } else { Write-Pass $name }
}

# 8. A window without used_percent is unknown, never an invented 0% used,
# and the summary keeps its separator under Windows PowerShell 5.1 (12).
function Test-MissingUsedPercentUnknown {
    $name = 'missing-used-percent-unknown'
    $caseRoot = Use-TestHome $name
    Write-UsageFixture $caseRoot '{"plan_type":"plus","rate_limit":{"allowed":true,"limit_reached":false,"primary_window":{"used_percent":10,"limit_window_seconds":18000,"reset_at":0},"secondary_window":{"limit_window_seconds":604800,"reset_at":0}}}'
    $result = Invoke-Helper $usageHelper @()
    $summaryFile = Join-Path $env:CLAUDEX_CONFIG_DIR 'usage-cache\summary'
    $summary = if (Test-Path -LiteralPath $summaryFile) { [IO.File]::ReadAllText($summaryFile, $utf8).TrimEnd() } else { '' }
    if ($result.ExitCode -ne 0 -or -not $result.Output.Contains('Codex 7-day: usage unknown') -or $result.Output.Contains('(0% used)')) {
        Write-Fail $name "detail invented a percentage ($($result.ExitCode)): $($result.Output)"
    } elseif ($summary -cne "Codex 5h 90% left $middleDot 7d unknown") {
        Write-Fail $name "summary invented a percentage or lost its separator: $summary"
    } else { Write-Pass $name }
}

# 3. The fallback uses the current request's context usage, never the
# cumulative session input total.
function Test-StatuslineCurrentUsage {
    $name = 'statusline-current-usage'
    [void] (Use-TestHome $name)
    $env:CLAUDE_CONFIG_DIR = $env:CLAUDEX_CONFIG_DIR
    $env:CLAUDEX_USAGE_DISPLAY = 'off'
    $env:CLAUDEX_STATUSLINE_COLUMNS = '200'
    $current = '{"session_id":"fallback-session","model":{"id":"gpt-6.3-astra"},"context_window":{"used_percentage":0,"total_input_tokens":300000,"context_window_size":400000,"current_usage":{"input_tokens":1000,"output_tokens":500,"cache_creation_input_tokens":2000,"cache_read_input_tokens":37000}}}'
    $output = $current | & $shell -NoLogo -NoProfile -ExecutionPolicy Bypass -File $statusHelper | Out-String
    if (-not $output.Contains('10% context')) { Write-Fail $name "expected 10% from current usage: $output"; return }
    $cumulative = '{"session_id":"cumulative-only","model":{"id":"gpt-6.3-astra"},"context_window":{"used_percentage":0,"total_input_tokens":300000,"context_window_size":400000,"current_usage":null}}'
    $output = $cumulative | & $shell -NoLogo -NoProfile -ExecutionPolicy Bypass -File $statusHelper | Out-String
    if ($output.Contains('% context')) { Write-Fail $name "cumulative input tokens produced a context value: $output"; return }
    Write-Pass $name
}

$cases = @(
    'Test-LockReleaseRace', 'Test-UsageRefreshLockReleaseRace', 'Test-RelaxedAuthValidation', 'Test-SameWorkspaceMemberSwitch', 'Test-UnknownIdentitySwitch', 'Test-WatcherInvalidBackoff',
    'Test-LastRefreshPreserved', 'Test-UsageLimitArgumentBinding', 'Test-NullWindowsAccepted', 'Test-AppServerWindowWithoutDuration', 'Test-MissingUsedPercentUnknown',
    'Test-StatuslineCurrentUsage'
)
try {
    foreach ($case in $cases) {
        if ($env:CLAUDEX_HELPER_AUDIT_CASES -and -not (@($env:CLAUDEX_HELPER_AUDIT_CASES -split '\s+') -contains $case)) { continue }
        try { & $case } catch { Write-Fail $case "unexpected error: $($_.Exception.Message)" }
    }
} finally {
    foreach ($name in $savedEnvironment.Keys) {
        if ($null -eq $savedEnvironment[$name]) { Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue }
        else { [Environment]::SetEnvironmentVariable($name, [string] $savedEnvironment[$name], 'Process') }
    }
    Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction SilentlyContinue
}
if ($script:failures -gt 0) { throw "helper audit regressions: $($script:failures) failed" }
Write-Output 'Windows helper audit regressions passed'
