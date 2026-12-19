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
    'CLAUDEX_TEST_REFRESH_LOCK_AFTER_RENAME_CONTINUE_FILE', 'CLAUDEX_TEST_REFRESH_LOCK_CONTENDED_READY_FILE',
    'FAKE_CODEX_LOGGED_OUT', 'FAKE_CODEX_LOGOUT_LOG', 'FAKE_REFRESH_LOG', 'FAKE_REFRESH_AUTH', 'FAKE_APPSERVER_ERROR',
    'CLAUDEX_TEST_TOKEN_CHECK_SECONDS', 'CLAUDEX_USAGE_TIMEOUT_SECONDS', 'FAKE_CODEX_LOGOUT_REMOVES_AUTH',
    'CLAUDEX_TEST_SESSION_PUBLISH_READY_FILE', 'CLAUDEX_TEST_SESSION_PUBLISH_CONTINUE_FILE', 'FAKE_APPSERVER_EXIT_AFTER_INITIALIZE'
)
$savedEnvironment = @{}
foreach ($name in $script:managedVariables + @('PATH')) { $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process') }
$env:PATH = $fakeBin + [IO.Path]::PathSeparator + $env:PATH

[IO.File]::WriteAllText((Join-Path $fakeBin 'codex.ps1'), @'
$arguments = @($args)
if ($arguments.Count -ge 4 -and $arguments[0] -eq '-c' -and $arguments[2] -eq 'login' -and $arguments[3] -eq 'status') {
    if ($env:FAKE_CODEX_STATUS_LOG) { [IO.File]::AppendAllText($env:FAKE_CODEX_STATUS_LOG, "status`n") }
    if ($env:FAKE_CODEX_LOGGED_OUT -eq '1') { exit 1 }
    exit 0
}
if ($arguments -contains 'logout') {
    if ($env:FAKE_CODEX_LOGOUT_LOG) { [IO.File]::AppendAllText($env:FAKE_CODEX_LOGOUT_LOG, "logout`n") }
    # Real Codex removes its file backed login.
    if ($env:FAKE_CODEX_LOGOUT_REMOVES_AUTH -eq '1') { Remove-Item -LiteralPath (Join-Path $env:CODEX_HOME 'auth.json') -Force -ErrorAction SilentlyContinue }
    exit 0
}
if ($arguments -contains 'app-server' -and $env:FAKE_REFRESH_LOG) {
    # Credential refresh: record the request, then act like Codex refreshing
    # its own login by replacing auth.json when FAKE_REFRESH_AUTH is set.
    [IO.File]::AppendAllText($env:FAKE_REFRESH_LOG, ('argv:' + ($arguments -join ' ') + "`n"))
    [void] [Console]::In.ReadLine()
    [Console]::Out.WriteLine('{"id":1,"result":{}}')
    [Console]::Out.Flush()
    [void] [Console]::In.ReadLine()
    $request = [Console]::In.ReadLine()
    [IO.File]::AppendAllText($env:FAKE_REFRESH_LOG, "request:$request`n")
    $parsed = $request | ConvertFrom-Json
    if ($env:FAKE_REFRESH_AUTH -and $parsed.method -eq 'account/read' -and $parsed.params.refreshToken -eq $true) {
        Copy-Item -LiteralPath $env:FAKE_REFRESH_AUTH -Destination (Join-Path $env:CODEX_HOME 'auth.json') -Force
    }
    [Console]::Out.WriteLine('{"id":2,"result":{"account":null,"requiresOpenaiAuth":true}}')
    [Console]::Out.Flush()
    exit 0
}
# Like the real server, the fakes read each request before answering it. A
# fake that answered and exited early made the helper write into a closed
# pipe, which failed intermittently under PowerShell 7.
if ($arguments.Count -ge 1 -and $arguments[0] -eq 'app-server' -and $env:FAKE_APPSERVER_EXIT_AFTER_INITIALIZE -eq '1') {
    [void] [Console]::In.ReadLine()
    [Console]::Out.WriteLine('{"id":1,"result":{}}')
    [Console]::Out.Flush()
    [Console]::In.Close()
    exit 0
}
if ($arguments.Count -ge 1 -and $arguments[0] -eq 'app-server' -and ($env:FAKE_APPSERVER_ERROR -eq '1' -or $env:FAKE_APPSERVER_RESPONSE)) {
    [void] [Console]::In.ReadLine()
    [Console]::Out.WriteLine('{"id":1,"result":{}}')
    [Console]::Out.Flush()
    [void] [Console]::In.ReadLine()
    [void] [Console]::In.ReadLine()
    if ($env:FAKE_APPSERVER_ERROR -eq '1') { [Console]::Out.WriteLine('{"id":2,"error":{"code":-32600,"message":"rate limits unavailable"}}') }
    else { [Console]::Out.WriteLine('{"id":2,"result":' + [IO.File]::ReadAllText($env:FAKE_APPSERVER_RESPONSE) + '}') }
    [Console]::Out.Flush()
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
# bind `--json` by name, hiding the positional binding bug. Use ProcessStartInfo
# so Windows PowerShell 5.1 does not feed mixed CLIXML progress and plain-text
# stderr through its parent CLIXML stream parser.
function Invoke-EncodedHelper([string] $Command) {
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Command))
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $shell
    $psi.Arguments = "-NoLogo -NoProfile -NonInteractive -OutputFormat Text -ExecutionPolicy Bypass -EncodedCommand $encoded"
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($psi)
    try {
        $process.StandardInput.Close()
        $outTask = $process.StandardOutput.ReadToEndAsync()
        $errTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(60000)) {
            try { $process.Kill() } catch { }
            throw 'encoded helper timed out after 60s'
        }
        $stdout = $outTask.GetAwaiter().GetResult()
        $stderr = $errTask.GetAwaiter().GetResult()
        $cleanStderr = [regex]::Replace($stderr, '(?s)#<\s*CLIXML\r?\n<Objs\b[^>]*>.*?</Objs>', '')
        $combined = if ($stdout.Length -gt 0 -and $cleanStderr.Length -gt 0) {
            $stdout + $cleanStderr
        } elseif ($stdout.Length -gt 0) {
            $stdout
        } else {
            $cleanStderr
        }
        return [pscustomobject]@{ ExitCode = $process.ExitCode; Output = $combined }
    } finally {
        $process.Dispose()
    }
}

function Invoke-SplattedHelper([string] $Script, [string[]] $Arguments) {
    $quoted = @($Arguments | ForEach-Object { "'" + $_.Replace("'", "''") + "'" }) -join ', '
    $command = "`$ProgressPreference = 'SilentlyContinue'; `$forwarded = @($quoted); & '" + $Script.Replace("'", "''") + "' @forwarded; exit `$LASTEXITCODE"
    return Invoke-EncodedHelper $command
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
    $command = "`$ProgressPreference = 'SilentlyContinue'; `$forwarded = `$null; & '" + $usageHelper.Replace("'", "''") + "' @forwarded; exit `$LASTEXITCODE"
    $nullResult = Invoke-EncodedHelper $command
    if ($nullResult.ExitCode -ne 0 -or $nullResult.Output.Contains('unknown argument')) { Write-Fail $name "a forwarded null argument was rejected: $($nullResult.Output)"; return }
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

function New-AccessToken([long] $Seconds, [string] $Marker) {
    # Unsigned test access token that expires the given number of seconds from now.
    $expiry = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + $Seconds
    return (ConvertTo-Base64Url '{"alg":"none"}') + '.' + (ConvertTo-Base64Url ('{"exp":' + $expiry + ',"marker":"' + $Marker + '"}')) + '.sig'
}

function New-JwtAuth([long] $Seconds, [string] $Marker) {
    $idToken = New-IdToken 'workspace-1' 'user-1' 'one@example.com'
    return '{"auth_mode":"chatgpt","tokens":{"id_token":"' + $idToken + '","access_token":"' + (New-AccessToken $Seconds $Marker) + '","refresh_token":"refresh-' + $Marker + '","account_id":"workspace-1"}}'
}

function Get-BridgePath { return (Join-Path $env:CLAUDEX_CODEX_AUTH_DIR 'codex-claudex-managed.json') }

function Read-Bridge {
    $path = Get-BridgePath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    return ([IO.File]::ReadAllText($path) | ConvertFrom-Json)
}

function Get-RefreshRequests([string] $Log) {
    if (-not (Test-Path -LiteralPath $Log -PathType Leaf)) { return @() }
    return @([IO.File]::ReadAllLines($Log) | Where-Object { $_.StartsWith('request:') } | ForEach-Object { $_.Substring(8) })
}

# R1. The bridge never carries the Codex refresh token, so CLIProxyAPI never
# rotates it behind Codex. An older bridge that still has one is rewritten.
function Test-BridgeHasNoRefreshToken {
    $name = 'bridge-has-no-refresh-token'
    [void] (Use-TestHome $name)
    Write-SourceAuth '{"auth_mode":"chatgpt","tokens":{"access_token":"access","refresh_token":"refresh-secret","account_id":"account"}}'
    $result = Invoke-Helper $sessionHelper @('sync')
    if ($result.ExitCode -ne 0) { Write-Fail $name "sync failed: $($result.Output)"; return }
    $bridge = Read-Bridge
    if ($null -ne $bridge.PSObject.Properties['refresh_token']) { Write-Fail $name 'the bridge was published with a refresh_token'; return }
    $bridge | Add-Member -NotePropertyName refresh_token -NotePropertyValue 'refresh-secret'
    [IO.File]::WriteAllText((Get-BridgePath), ($bridge | ConvertTo-Json -Compress), $utf8)
    $result = Invoke-Helper $sessionHelper @('sync')
    if ($result.ExitCode -ne 0) { Write-Fail $name "second sync failed: $($result.Output)"; return }
    $bridge = Read-Bridge
    if ($null -ne $bridge.PSObject.Properties['refresh_token'] -or $bridge.access_token -ne 'access') { Write-Fail $name 'an older bridge with a refresh_token was not rewritten'; return }
    Write-Pass $name
}

# R2. A near expiry access token makes Codex refresh its own login exactly once
# through its app server; the refreshed auth.json is then synchronized.
function Test-NearExpiryRefreshThroughCodex {
    $name = 'near-expiry-refresh-through-codex'
    $caseRoot = Use-TestHome $name
    $log = Join-Path $caseRoot 'refresh.log'
    $refreshed = Join-Path $caseRoot 'refreshed.json'
    Write-SourceAuth (New-JwtAuth 3600 'old')
    [IO.File]::WriteAllText($refreshed, (New-JwtAuth 864000 'new'), $utf8)
    $fresh = ([IO.File]::ReadAllText($refreshed) | ConvertFrom-Json).tokens.access_token
    $env:FAKE_REFRESH_LOG = $log
    $env:FAKE_REFRESH_AUTH = $refreshed
    $result = Invoke-Helper $sessionHelper @('sync')
    if ($result.ExitCode -ne 0) { Write-Fail $name "sync failed ($($result.ExitCode)): $($result.Output)"; return }
    $requests = @(Get-RefreshRequests $log)
    if ($requests.Count -ne 1) { Write-Fail $name "expected one refresh request, got $($requests.Count)"; return }
    $request = $requests[0] | ConvertFrom-Json
    if ($request.method -ne 'account/read' -or $request.params.refreshToken -ne $true) { Write-Fail $name "unexpected refresh request: $($requests[0])"; return }
    $logText = [IO.File]::ReadAllText($log)
    if (-not $logText.Contains("argv:-c cli_auth_credentials_store='file' app-server") -or $logText.Contains('refresh-old')) { Write-Fail $name "unexpected app server arguments: $logText"; return }
    $bridge = Read-Bridge
    if ($bridge.access_token -ne $fresh -or $null -ne $bridge.PSObject.Properties['refresh_token']) { Write-Fail $name 'the refreshed Codex token was not synchronized'; return }
    $result = Invoke-Helper $sessionHelper @('sync')
    if ($result.ExitCode -ne 0 -or @(Get-RefreshRequests $log).Count -ne 1) { Write-Fail $name 'a fresh token was refreshed again'; return }
    Write-Pass $name
}

# R3. A refresh attempt that did not help is not retried within 30 minutes; a
# still valid token keeps working meanwhile.
function Test-RecentRefreshAttemptNotRetried {
    $name = 'recent-refresh-attempt-not-retried'
    $caseRoot = Use-TestHome $name
    $log = Join-Path $caseRoot 'refresh.log'
    Write-SourceAuth (New-JwtAuth 3600 'old')
    [IO.File]::WriteAllText((Join-Path $env:CLAUDEX_CONFIG_DIR 'codex-token-refresh-attempt'), ([string] ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - 60) + "`n"), $utf8)
    $env:FAKE_REFRESH_LOG = $log
    $result = Invoke-Helper $sessionHelper @('sync')
    if ($result.ExitCode -ne 0) { Write-Fail $name "sync failed ($($result.ExitCode)): $($result.Output)" }
    elseif (@(Get-RefreshRequests $log).Count -ne 0) { Write-Fail $name 'a recent failed refresh was retried' }
    elseif ($null -eq (Read-Bridge)) { Write-Fail $name 'the valid token was not synchronized' }
    else { Write-Pass $name }
}

# R4. An expired token that Codex cannot refresh fails clearly and is never
# published; the failed attempt is not repeated at once.
function Test-ExpiredTokenRefreshFailure {
    $name = 'expired-token-refresh-failure'
    $caseRoot = Use-TestHome $name
    $log = Join-Path $caseRoot 'refresh.log'
    Write-SourceAuth (New-JwtAuth -60 'old')
    $env:FAKE_REFRESH_LOG = $log
    $result = Invoke-Helper $sessionHelper @('sync')
    if ($result.ExitCode -ne 16) { Write-Fail $name "expected exit 16, got $($result.ExitCode): $($result.Output)"; return }
    if (-not $result.Output.Contains('claudex --login')) { Write-Fail $name "message lacks the repair command: $($result.Output)"; return }
    if (Test-Path -LiteralPath (Get-BridgePath)) { Write-Fail $name 'an expired credential was published'; return }
    if (@(Get-RefreshRequests $log).Count -ne 1) { Write-Fail $name 'the expired token was not refreshed once'; return }
    $result = Invoke-Helper $sessionHelper @('sync')
    if ($result.ExitCode -ne 16 -or @(Get-RefreshRequests $log).Count -ne 1) { Write-Fail $name "the failed refresh was retried at once or the failure changed ($($result.ExitCode))"; return }
    Write-Pass $name
}

# R5. The session watcher refreshes a near expiry token during a long session,
# not only at launch.
function Test-WatcherRefreshesNearExpiry {
    $name = 'watcher-refreshes-near-expiry'
    $caseRoot = Use-TestHome $name
    $log = Join-Path $caseRoot 'refresh.log'
    $refreshed = Join-Path $caseRoot 'refreshed.json'
    $attemptFile = Join-Path $env:CLAUDEX_CONFIG_DIR 'codex-token-refresh-attempt'
    Write-SourceAuth (New-JwtAuth 3600 'old')
    [IO.File]::WriteAllText($refreshed, (New-JwtAuth 864000 'new'), $utf8)
    $fresh = ([IO.File]::ReadAllText($refreshed) | ConvertFrom-Json).tokens.access_token
    # A recent attempt keeps the initial synchronization from refreshing.
    [IO.File]::WriteAllText($attemptFile, ([string] [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + "`n"), $utf8)
    $env:CLAUDEX_TEST_MODE = '1'
    $env:CLAUDEX_TEST_TOKEN_CHECK_SECONDS = '1'
    $env:CLAUDEX_AUTH_WATCH_SECONDS = '1'
    $env:CLAUDEX_AUTH_WATCH_READY_FILE = Join-Path $caseRoot 'ready'
    $env:FAKE_REFRESH_LOG = $log
    $env:FAKE_REFRESH_AUTH = $refreshed
    $watcher = Start-Helper $sessionHelper @('watch', '-ParentProcessId', [string] $PID) (Join-Path $caseRoot 'watcher')
    try {
        if (-not (Wait-TestPath $env:CLAUDEX_AUTH_WATCH_READY_FILE 60)) { Write-Fail $name 'watcher never became ready'; return }
        if (@(Get-RefreshRequests $log).Count -ne 0) { Write-Fail $name 'the initial sync ignored the recent attempt'; return }
        Remove-Item -LiteralPath $attemptFile -Force
        $deadline = [DateTime]::UtcNow.AddSeconds(60)
        $synchronized = $false
        while ([DateTime]::UtcNow -lt $deadline) {
            try { $bridge = Read-Bridge } catch { $bridge = $null }
            if ($null -ne $bridge -and $bridge.access_token -eq $fresh) { $synchronized = $true; break }
            Start-Sleep -Milliseconds 200
        }
        if (-not $synchronized) { Write-Fail $name 'the watcher did not refresh and synchronize' }
        elseif (@(Get-RefreshRequests $log).Count -ne 1) { Write-Fail $name "expected one refresh request, got $(@(Get-RefreshRequests $log).Count)" }
        else { Write-Pass $name }
    } finally { Stop-Helper $watcher }
}

# R6. A missing file backed login points at `claudex --login`: a plain
# `codex login` may store the credentials in the OS keyring again.
function Test-LoggedOutMessage {
    $name = 'logged-out-message'
    [void] (Use-TestHome $name)
    Write-SourceAuth $validAuth
    $env:FAKE_CODEX_LOGGED_OUT = '1'
    $result = Invoke-Helper $sessionHelper @('sync')
    if ($result.ExitCode -ne 11) { Write-Fail $name "expected exit 11, got $($result.ExitCode)" }
    elseif (-not $result.Output.Contains('claudex --login') -or -not $result.Output.Contains('keyring')) { Write-Fail $name "message does not explain the file backed login: $($result.Output)" }
    elseif ($result.Output.Contains('Run `codex login`')) { Write-Fail $name "message still recommends a plain codex login: $($result.Output)" }
    else { Write-Pass $name }
}

# R7. Logout clears the bridge and account scoped state even when another
# synchronization holds the lock past the timeout.
function Test-LogoutWithoutLock {
    $name = 'logout-without-lock'
    $caseRoot = Use-TestHome $name
    Write-SourceAuth $validAuth
    if ((Invoke-Helper $sessionHelper @('sync')).ExitCode -ne 0) { Write-Fail $name 'initial sync failed'; return }
    $usageCache = Join-Path $env:CLAUDEX_CONFIG_DIR 'usage-cache'
    $summary = Join-Path $usageCache 'summary'
    $selection = Join-Path $env:CLAUDEX_CONFIG_DIR 'codex-usage-account'
    [IO.Directory]::CreateDirectory($usageCache) | Out-Null
    [IO.File]::WriteAllText($summary, "Codex 5h 10% left`n", $utf8)
    [IO.File]::WriteAllText($selection, "codex-claudex-managed.json`n", $utf8)
    $lock = Join-Path $env:CLAUDEX_CODEX_AUTH_DIR '.codex-session-sync.lock'
    [IO.Directory]::CreateDirectory($lock) | Out-Null
    [IO.File]::WriteAllText((Join-Path $lock 'generation'), "held`n", $utf8)
    [IO.File]::WriteAllText((Join-Path $lock 'owner'), "pid=$PID`nidentity=`nnonce=held`n", $utf8)
    $logoutLog = Join-Path $caseRoot 'logout.log'
    $env:FAKE_CODEX_LOGOUT_LOG = $logoutLog
    try { $result = Invoke-Helper $sessionHelper @('logout') }
    finally { Remove-Item -LiteralPath $lock -Recurse -Force -ErrorAction SilentlyContinue }
    if ($result.ExitCode -ne 0) { Write-Fail $name "logout failed ($($result.ExitCode)): $($result.Output)" }
    elseif (Test-Path -LiteralPath (Get-BridgePath)) { Write-Fail $name 'the bridge survived logout' }
    elseif ((Test-Path -LiteralPath $summary) -or (Test-Path -LiteralPath $selection)) { Write-Fail $name 'account scoped state survived logout' }
    elseif (-not (Test-Path -LiteralPath $logoutLog) -or [IO.File]::ReadAllText($logoutLog).Trim() -ne 'logout') { Write-Fail $name 'Codex logout was not run' }
    else { Write-Pass $name }
}

# R7b. A synchronization stalled after its source check, while a logout gives
# up waiting for the lock and clears the bridge without it, must not restore
# the logged out session when it resumes.
function Test-LogoutDuringStalledSync {
    $name = 'logout-during-stalled-sync'
    $caseRoot = Use-TestHome $name
    Write-SourceAuth $validAuth
    $continue = Join-Path $caseRoot 'publish-continue'
    $env:CLAUDEX_TEST_MODE = '1'
    $env:CLAUDEX_TEST_SESSION_PUBLISH_READY_FILE = Join-Path $caseRoot 'publish-ready'
    $env:CLAUDEX_TEST_SESSION_PUBLISH_CONTINUE_FILE = $continue
    $sync = Start-Helper $sessionHelper @('sync') (Join-Path $caseRoot 'sync')
    try {
        if (-not (Wait-TestPath $env:CLAUDEX_TEST_SESSION_PUBLISH_READY_FILE 60)) { Write-Fail $name 'the synchronization never reached publication'; return }
        Remove-Item Env:CLAUDEX_TEST_SESSION_PUBLISH_READY_FILE, Env:CLAUDEX_TEST_SESSION_PUBLISH_CONTINUE_FILE
        $env:FAKE_CODEX_LOGOUT_REMOVES_AUTH = '1'
        $logout = Invoke-Helper $sessionHelper @('logout')
        [IO.File]::WriteAllText($continue, '', $utf8)
        if (-not $sync.WaitForExit(90000)) { Write-Fail $name 'the synchronization did not finish'; return }
        $syncError = [IO.File]::ReadAllText((Join-Path $caseRoot 'sync.err')) + [IO.File]::ReadAllText((Join-Path $caseRoot 'sync.out'))
        if ($logout.ExitCode -ne 0) { Write-Fail $name "logout failed ($($logout.ExitCode)): $($logout.Output)" }
        elseif (Test-Path -LiteralPath (Get-BridgePath)) { Write-Fail $name 'the stalled synchronization restored the bridge after logout' }
        elseif ($sync.ExitCode -ne 11) { Write-Fail $name "the synchronization returned $($sync.ExitCode): $syncError" }
        elseif (-not $syncError.Contains('logged out during synchronization')) { Write-Fail $name "unexpected message: $syncError" }
        else { Write-Pass $name }
    } finally {
        if (-not (Test-Path -LiteralPath $continue)) { [IO.File]::WriteAllText($continue, '', $utf8) }
        Stop-Helper $sync
    }
}

# R7c. Codex refreshing the same login while a synchronization is paused
# before publishing must not withdraw the session or the account selection;
# the synchronization publishes the refreshed token instead.
function Test-RefreshDuringStalledSync {
    $name = 'refresh-during-stalled-sync'
    $caseRoot = Use-TestHome $name
    Write-SourceAuth (New-JwtAuth 86400 'before')
    if ((Invoke-Helper $sessionHelper @('sync')).ExitCode -ne 0) { Write-Fail $name 'initial sync failed'; return }
    Write-SourceAuth (New-JwtAuth 86400 'middle')
    $selection = Join-Path $env:CLAUDEX_CONFIG_DIR 'codex-usage-account'
    [IO.File]::WriteAllText($selection, "codex-claudex-managed.json`n", $utf8)
    $continue = Join-Path $caseRoot 'publish-continue'
    $env:CLAUDEX_TEST_MODE = '1'
    $env:CLAUDEX_TEST_SESSION_PUBLISH_READY_FILE = Join-Path $caseRoot 'publish-ready'
    $env:CLAUDEX_TEST_SESSION_PUBLISH_CONTINUE_FILE = $continue
    $sync = Start-Helper $sessionHelper @('sync') (Join-Path $caseRoot 'sync')
    try {
        if (-not (Wait-TestPath $env:CLAUDEX_TEST_SESSION_PUBLISH_READY_FILE 60)) { Write-Fail $name 'the synchronization never reached publication'; return }
        Remove-Item Env:CLAUDEX_TEST_SESSION_PUBLISH_READY_FILE, Env:CLAUDEX_TEST_SESSION_PUBLISH_CONTINUE_FILE
        Write-SourceAuth (New-JwtAuth 86400 'after')
        $refreshed = ([IO.File]::ReadAllText((Join-Path $env:CODEX_HOME 'auth.json')) | ConvertFrom-Json).tokens.access_token
        [IO.File]::WriteAllText($continue, '', $utf8)
        if (-not $sync.WaitForExit(90000)) { Write-Fail $name 'the synchronization did not finish'; return }
        $syncError = [IO.File]::ReadAllText((Join-Path $caseRoot 'sync.err'))
        $bridge = if (Test-Path -LiteralPath (Get-BridgePath)) { [IO.File]::ReadAllText((Get-BridgePath)) } else { '' }
        if ($sync.ExitCode -ne 0) { Write-Fail $name "the synchronization returned $($sync.ExitCode): $syncError" }
        elseif (-not $bridge.Contains($refreshed)) { Write-Fail $name 'the refreshed token was not published' }
        elseif (-not (Test-Path -LiteralPath $selection)) { Write-Fail $name 'a same account refresh cleared the usage account selection' }
        else { Write-Pass $name }
    } finally {
        if (-not (Test-Path -LiteralPath $continue)) { [IO.File]::WriteAllText($continue, '', $utf8) }
        Stop-Helper $sync
    }
}

# R8. CLIProxyAPI writes expired as an RFC3339 time. Only a JSON true marks a
# credential expired; PowerShell treated any string as expired.
function Test-ExpiredTimeStringUsable {
    $name = 'expired-time-string-usable'
    [void] (Use-TestHome $name)
    [IO.File]::WriteAllText((Join-Path $env:CLAUDEX_CODEX_AUTH_DIR 'codex-one.json'),
        '{"type":"codex","access_token":"secret-usage-token","account_id":"workspace-1","email":"one@example.com","expired":"2026-12-25T00:00:00Z","disabled":false}', $utf8)
    $result = Invoke-SplattedHelper $usageHelper @('--accounts')
    if ($result.ExitCode -ne 0 -or -not $result.Output.Contains('[*] 1. one@example.com') -or $result.Output.Contains('(expired)')) {
        Write-Fail $name "an expiry time marked the account expired ($($result.ExitCode)): $($result.Output)"; return
    }
    Remove-Item -LiteralPath (Join-Path $env:CLAUDEX_CODEX_AUTH_DIR 'codex-one.json') -Force
    # A bridge that CLIProxyAPI stamped with an expiry time is current, not
    # expired, so the credential helper keeps it instead of rewriting it.
    Write-SourceAuth $validAuth
    if ((Invoke-Helper $sessionHelper @('sync')).ExitCode -ne 0) { Write-Fail $name 'initial sync failed'; return }
    $bridge = Read-Bridge
    $bridge.expired = '2026-12-25T00:00:00Z'
    [IO.File]::WriteAllText((Get-BridgePath), ($bridge | ConvertTo-Json -Compress), $utf8)
    if ((Invoke-Helper $sessionHelper @('sync')).ExitCode -ne 0) { Write-Fail $name 'second sync failed'; return }
    if (-not [IO.File]::ReadAllText((Get-BridgePath)).Contains('"expired":"2026-12-25T00:00:00Z"')) { Write-Fail $name 'an expiry time made the bridge look expired'; return }
    Write-Pass $name
}

# R9. The app server reports a reached per model limit only through
# rateLimitReachedType; Windows read allowed and limit_reached instead.
function Test-AppServerPerLimitReached {
    $name = 'app-server-per-limit-reached'
    $caseRoot = Use-TestHome $name
    $responseFile = Join-Path $caseRoot 'appserver.json'
    [IO.File]::WriteAllText($responseFile, '{"rateLimits":{"limitId":"codex","planType":"plus","rateLimitReachedType":null,"primary":{"usedPercent":25,"windowDurationMins":300,"resetsAt":0}},"rateLimitsByLimitId":{"spark":{"limitId":"spark","limitName":"Spark","rateLimitReachedType":"rate_limit_reached","primary":{"usedPercent":100,"windowDurationMins":300,"resetsAt":0}}}}', $utf8)
    $env:FAKE_APPSERVER_RESPONSE = $responseFile
    $env:CLAUDEX_USAGE_SOURCE = 'app-server'
    $result = Invoke-SplattedHelper $usageHelper @('--json')
    $parsed = $null
    try { $parsed = $result.Output | ConvertFrom-Json } catch { }
    if ($result.ExitCode -ne 0 -or $null -eq $parsed) { Write-Fail $name "refresh failed ($($result.ExitCode)): $($result.Output)"; return }
    $spark = @($parsed.additional_rate_limits)[0].rate_limit
    if ($parsed.rate_limit.allowed -ne $true -or $parsed.rate_limit.limit_reached -ne $false -or
        $spark.allowed -ne $false -or $spark.limit_reached -ne $true) {
        Write-Fail $name "per model reached limit lost: $($result.Output)"; return
    }
    # The web response keeps an explicit allowed false, as on Unix.
    Remove-Item Env:FAKE_APPSERVER_RESPONSE
    Write-UsageFixture $caseRoot '{"plan_type":"plus","rate_limit":{"allowed":false,"limit_reached":true,"primary_window":{"used_percent":100,"limit_window_seconds":18000,"reset_at":0}}}'
    $result = Invoke-SplattedHelper $usageHelper @('--json')
    $parsed = $null
    try { $parsed = $result.Output | ConvertFrom-Json } catch { }
    if ($result.ExitCode -ne 0 -or $null -eq $parsed -or $parsed.rate_limit.allowed -ne $false -or $parsed.rate_limit.limit_reached -ne $true) {
        Write-Fail $name "web allowed false was not kept ($($result.ExitCode)): $($result.Output)"; return
    }
    Write-Pass $name
}

# R10. A JSON-RPC error from the app server fails at once on both platforms,
# well before the configured timeout.
function Test-AppServerErrorFailsPromptly {
    $name = 'app-server-error-fails-promptly'
    [void] (Use-TestHome $name)
    $env:FAKE_APPSERVER_ERROR = '1'
    $env:CLAUDEX_USAGE_SOURCE = 'app-server'
    $env:CLAUDEX_USAGE_TIMEOUT_SECONDS = '30'
    $timer = [Diagnostics.Stopwatch]::StartNew()
    # -File keeps stderr as text; an encoded command would wrap it in CLIXML.
    $result = Invoke-Helper $usageHelper @('-Json')
    $timer.Stop()
    if ($result.ExitCode -eq 0) { Write-Fail $name 'an app server error was accepted' }
    elseif ($timer.Elapsed.TotalSeconds -ge 25) { Write-Fail $name "an app server error took $([int] $timer.Elapsed.TotalSeconds)s to fail" }
    elseif (-not $result.Output.Contains('live refresh failed')) { Write-Fail $name "unexpected message: $($result.Output)" }
    else { Write-Pass $name }
}

# R10b. An app server that exits after initializing fails with the same clear
# message as Bash, never a raw "pipe is being closed" error.
function Test-AppServerClosedEarly {
    $name = 'app-server-closed-early'
    [void] (Use-TestHome $name)
    $env:FAKE_APPSERVER_EXIT_AFTER_INITIALIZE = '1'
    $env:CLAUDEX_USAGE_SOURCE = 'app-server'
    $env:CLAUDEX_USAGE_TIMEOUT_SECONDS = '30'
    $result = Invoke-Helper $usageHelper @('--refresh-cache')
    if ($result.ExitCode -eq 0) { Write-Fail $name 'a closed app server was accepted' }
    elseif (-not $result.Output.Contains('Codex app-server closed before') -or $result.Output.Contains('pipe')) { Write-Fail $name "unexpected message: $($result.Output)" }
    else { Write-Pass $name }
}

# R11. The detail view names the plan instead of printing a raw value such as
# "Hc_consumption"; an unknown plan shows the neutral ChatGPT name.
function Test-PlanDetailNames {
    $name = 'plan-detail-names'
    $caseRoot = Use-TestHome $name
    foreach ($entry in @(@('hc_consumption', 'Enterprise'), @('prolite', 'Pro Lite'), @('self_serve_business_usage_based', 'Business'), @('quorum', 'ChatGPT'))) {
        Write-UsageFixture $caseRoot ('{"plan_type":"' + $entry[0] + '","rate_limit":{"allowed":true,"limit_reached":false,"primary_window":{"used_percent":10,"limit_window_seconds":18000,"reset_at":0}}}')
        $result = Invoke-Helper $usageHelper @()
        if ($result.ExitCode -ne 0 -or -not $result.Output.Contains("Codex usage limits ($($entry[1]) plan)")) {
            Write-Fail $name "plan $($entry[0]) rendered as ($($result.ExitCode)): $($result.Output)"; return
        }
    }
    Write-Pass $name
}

$cases = @(
    'Test-LockReleaseRace', 'Test-UsageRefreshLockReleaseRace', 'Test-RelaxedAuthValidation', 'Test-SameWorkspaceMemberSwitch', 'Test-UnknownIdentitySwitch', 'Test-WatcherInvalidBackoff',
    'Test-LastRefreshPreserved', 'Test-UsageLimitArgumentBinding', 'Test-NullWindowsAccepted', 'Test-AppServerWindowWithoutDuration', 'Test-MissingUsedPercentUnknown',
    'Test-StatuslineCurrentUsage', 'Test-BridgeHasNoRefreshToken', 'Test-NearExpiryRefreshThroughCodex',
    'Test-RecentRefreshAttemptNotRetried', 'Test-ExpiredTokenRefreshFailure', 'Test-WatcherRefreshesNearExpiry',
    'Test-LoggedOutMessage', 'Test-LogoutWithoutLock', 'Test-LogoutDuringStalledSync', 'Test-RefreshDuringStalledSync', 'Test-ExpiredTimeStringUsable', 'Test-AppServerPerLimitReached',
    'Test-AppServerErrorFailsPromptly', 'Test-AppServerClosedEarly', 'Test-PlanDetailNames'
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
