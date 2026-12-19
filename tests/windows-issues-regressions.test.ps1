$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$root = Split-Path -Parent $PSScriptRoot
$productRoot = if ($env:CLAUDEX_TEST_PRODUCT_ROOT) { $env:CLAUDEX_TEST_PRODUCT_ROOT } else { $root }
$utf8 = New-Object Text.UTF8Encoding($false)
$isWindowsPlatform = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT
if (-not $isWindowsPlatform) {
    Write-Output 'Windows issues regression tests skipped on non-Windows host'
    exit 0
}

$powerShell51 = (Get-Command powershell.exe -CommandType Application -ErrorAction Stop).Source
$temporary = Join-Path ([IO.Path]::GetTempPath()) ('claudex-win-issues-' + [guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($temporary) | Out-Null

$failures = New-Object 'System.Collections.Generic.List[string]'
function Write-Pass([string] $Name) { Write-Output "ok   $Name" }
function Write-Fail([string] $Name, [string] $Reason) {
    [Console]::Error.WriteLine("FAIL ${Name}: $Reason")
    $failures.Add("$Name`: $Reason")
}

function New-FakeJwt([long] $Exp, [string] $AccountId = 'acct-win-issues-1') {
    $header = [Convert]::ToBase64String($utf8.GetBytes('{"alg":"none","typ":"JWT"}')).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    $payloadObj = [ordered]@{
        sub = 'user-win-issues'
        email = 'win-issues@example.test'
        exp = $Exp
        'https://api.openai.com/auth' = [ordered]@{
            chatgpt_account_id = $AccountId
            chatgpt_plan_type = 'plus'
        }
    }
    $payloadJson = $payloadObj | ConvertTo-Json -Compress -Depth 6
    $payload = [Convert]::ToBase64String($utf8.GetBytes($payloadJson)).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    return "$header.$payload.sig"
}

function Invoke-PS51Script([string] $ScriptBody, [hashtable] $EnvOverrides = @{}, [string] $StdinText = '') {
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($ScriptBody))
    $startInfo = New-Object Diagnostics.ProcessStartInfo
    $startInfo.FileName = $powerShell51
    $startInfo.Arguments = "-NoLogo -NoProfile -ExecutionPolicy Bypass -InputFormat None -OutputFormat Text -EncodedCommand $encoded"
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    foreach ($key in $EnvOverrides.Keys) {
        if ($null -eq $EnvOverrides[$key]) {
            if ($startInfo.EnvironmentVariables.ContainsKey($key)) { $startInfo.EnvironmentVariables.Remove($key) }
        } else {
            $startInfo.EnvironmentVariables[$key] = [string] $EnvOverrides[$key]
        }
    }
    $process = New-Object Diagnostics.Process
    $process.StartInfo = $startInfo
    try {
        [void] $process.Start()
        if ($StdinText) {
            $bytes = $utf8.GetBytes($StdinText)
            $process.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
            $process.StandardInput.BaseStream.Flush()
        }
        $process.StandardInput.Close()
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(30000)) {
            try { $process.Kill() } catch { }
            return [pscustomobject]@{ ExitCode = 124; Stdout = ''; Stderr = 'timed out'; Output = 'timed out' }
        }
        $process.WaitForExit()
        $stdout = $stdoutTask.GetAwaiter().GetResult()
        $stderr = $stderrTask.GetAwaiter().GetResult()
        return [pscustomobject]@{
            ExitCode = $process.ExitCode
            Stdout = $stdout
            Stderr = $stderr
            Output = ($stdout + "`n" + $stderr).Trim()
        }
    } finally {
        $process.Dispose()
    }
}

try {
    $launcherPath = Join-Path $productRoot 'claudex.ps1'
    $codexSessionPath = Join-Path $productRoot 'codex-session.ps1'
    $installPath = Join-Path $productRoot 'install.ps1'
    $statuslinePath = Join-Path $productRoot 'statusline.ps1'
    $selfUpdatePath = Join-Path $productRoot 'self-update.ps1'
    $usageLimitPath = Join-Path $productRoot 'usage-limit.ps1'
    $bootstrapPath = Join-Path $productRoot 'bootstrap.ps1'
    $claudexCmdPath = Join-Path $productRoot 'claudex.cmd'
    $packageEntryPath = Join-Path $productRoot 'bin\claudex-package.mjs'

    # 1. Issues #30 (#2, #3) and #36: claudex --auth-status, --login, --logout
    # against the real codex-session.ps1 when codex writes status to stderr.
    $authCase = Join-Path $temporary 'auth-case'
    $authHome = Join-Path $authCase 'home'
    $authConfig = Join-Path $authCase 'config'
    $authBridge = Join-Path $authCase 'bridge'
    $authBin = Join-Path $authCase 'bin'
    $codexLog = Join-Path $authCase 'codex.log'
    foreach ($dir in @($authHome, (Join-Path $authHome '.codex'), $authConfig, $authBridge, $authBin)) {
        [IO.Directory]::CreateDirectory($dir) | Out-Null
    }
    $exp = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + 7200
    $jwt = New-FakeJwt $exp
    $authJson = ([ordered]@{
        auth_mode = 'chatgpt'
        tokens = [ordered]@{
            access_token = $jwt
            id_token = $jwt
            refresh_token = 'refresh-secret-token'
            account_id = 'acct-win-issues-1'
        }
    } | ConvertTo-Json -Depth 6)
    $sourceAuth = Join-Path $authHome '.codex\auth.json'
    [IO.File]::WriteAllText($sourceAuth, $authJson, $utf8)

    # Real codex writes "Logged in using ChatGPT" to stderr with exit code 0.
    [IO.File]::WriteAllText((Join-Path $authBin 'codex.cmd'), "@echo off`r`necho %*>>`"$codexLog`"`r`necho Logged in using ChatGPT 1>&2`r`nexit /b 0`r`n", $utf8)
    [IO.File]::WriteAllText((Join-Path $authBin 'codex.ps1'), @"
Add-Content -LiteralPath '$codexLog' -Value (`$args -join ' ')
& cmd.exe /c 'echo Logged in using ChatGPT 1>&2 & exit /b 0'
exit `$LASTEXITCODE
"@, $utf8)

    $authEnv = @{
        USERPROFILE = $authHome
        HOME = $authHome
        PATH = "$authBin;$env:SystemRoot\System32;$env:SystemRoot;$env:SystemRoot\System32\WindowsPowerShell\v1.0"
        CLAUDEX_CONFIG_DIR = $authConfig
        CLAUDEX_CODEX_AUTH_DIR = $authBridge
        CLAUDEX_CODEX_SOURCE_AUTH_FILE = $sourceAuth
        CLAUDEX_CODEX_SESSION_HELPER = $codexSessionPath
    }
    $directStatusRun = Invoke-PS51Script "& '$codexSessionPath' status; exit `$LASTEXITCODE" $authEnv
    if ($directStatusRun.ExitCode -eq 0 -and $directStatusRun.Output.Contains('Codex authentication: ready')) {
        Write-Pass 'codex-session.ps1 status accepts stderr from codex login status under Stop'
    } else {
        Write-Fail 'codex-session.ps1 status accepts stderr from codex login status under Stop' "exit=$($directStatusRun.ExitCode) output=$($directStatusRun.Output)"
    }

    $statusRun = Invoke-PS51Script "& '$launcherPath' --auth-status; exit `$LASTEXITCODE" $authEnv
    if ($statusRun.ExitCode -eq 0 -and $statusRun.Output.Contains('Codex authentication: ready')) {
        Write-Pass 'claudex --auth-status passes action cleanly and accepts stderr from codex login status'
    } else {
        Write-Fail 'claudex --auth-status passes action cleanly and accepts stderr from codex login status' "exit=$($statusRun.ExitCode) output=$($statusRun.Output)"
    }

    # Clear the log so --login and --logout assertions cannot match prior "login status" entries.
    Remove-Item -LiteralPath $codexLog -Force -ErrorAction SilentlyContinue
    $loginRun = Invoke-PS51Script "& '$launcherPath' --login; exit `$LASTEXITCODE" $authEnv
    $logoutRun = Invoke-PS51Script "& '$launcherPath' --logout; exit `$LASTEXITCODE" $authEnv
    $codexLines = if (Test-Path -LiteralPath $codexLog) {
        @([IO.File]::ReadAllLines($codexLog) | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    } else { @() }
    $sawLogin = @($codexLines | Where-Object { $_ -ceq 'login' -or $_ -clike '* login' }).Count -gt 0
    $sawLogout = @($codexLines | Where-Object { $_ -ceq 'logout' -or $_ -clike '* logout' }).Count -gt 0
    if ($loginRun.ExitCode -eq 0 -and $logoutRun.ExitCode -eq 0 -and $sawLogin -and $sawLogout) {
        Write-Pass 'claudex --login and --logout forward their action to codex-session.ps1'
    } else {
        Write-Fail 'claudex --login and --logout forward their action to codex-session.ps1' "login=$($loginRun.ExitCode) logout=$($logoutRun.ExitCode) lines=$($codexLines -join '; ') out=$($loginRun.Output) / $($logoutRun.Output)"
    }

    # 2. Issue #30 (#4): Get-ProxyVersion, Invoke-DependencyManager, Invoke-Doctor,
    # Load-ClaudeCapabilities, and usage-limit curl tolerate native stderr under Stop.
    $probeCase = Join-Path $temporary 'probe-case'
    [IO.Directory]::CreateDirectory($probeCase) | Out-Null
    $fakeProxyCmd = Join-Path $probeCase 'cliproxyapi-8.1.31.cmd'
    # Write stderr before stdout and a blank stdout line to verify NativeCommandError
    # suppression and non-empty stdout preference when stderr races ahead on a pipe.
    [IO.File]::WriteAllText($fakeProxyCmd, "@echo off`r`necho flag provided but not defined: -version 1>&2`r`necho.`r`necho CLIProxyAPI Version: 8.1.31, Commit: test, BuiltAt: 2026-12-18`r`nexit /b 2`r`n", $utf8)
    $proxyVersionScript = @'
$ErrorActionPreference = 'Stop'
$installText = [IO.File]::ReadAllText('__INSTALL__')
$match = [regex]::Match($installText, '(?s)function Get-ProxyVersion\b.*?\n\}')
if (-not $match.Success) { throw 'Get-ProxyVersion not found' }
Invoke-Expression $match.Value
$v = Get-ProxyVersion '__PROXY__'
Write-Output "VERSION=$v"

$depMatch = [regex]::Match($installText, '(?s)function Invoke-DependencyManager\b.*?\n\}')
if (-not $depMatch.Success) { throw 'Invoke-DependencyManager not found' }
Invoke-Expression $depMatch.Value
$depOk = Invoke-DependencyManager 'cmd.exe' @('/c', 'echo progress noise 1>&2 & exit /b 0')
Write-Output "DEP_OK=$depOk"
'@.Replace('__INSTALL__', $installPath).Replace('__PROXY__', $fakeProxyCmd)
    $pvRun = Invoke-PS51Script $proxyVersionScript
    if ($pvRun.ExitCode -eq 0 -and $pvRun.Stdout.Contains('VERSION=CLIProxyAPI Version: 8.1.31') -and $pvRun.Stdout.Contains('DEP_OK=True')) {
        Write-Pass 'install.ps1 Get-ProxyVersion and Invoke-DependencyManager tolerate native stderr under Stop'
    } else {
        Write-Fail 'install.ps1 Get-ProxyVersion and Invoke-DependencyManager tolerate native stderr under Stop' "exit=$($pvRun.ExitCode) output=$($pvRun.Output)"
    }

    # Exercise real Invoke-WithoutPrivateManagedEnvironment + proxy -version + claude --version
    # + Load-ClaudeCapabilities against fake claude.cmd writing stderr noise.
    $doctorCase = Join-Path $temporary 'doctor-case'
    $doctorBin = Join-Path $doctorCase 'bin'
    [IO.Directory]::CreateDirectory($doctorBin) | Out-Null
    $fakeClaudeCmd = Join-Path $doctorBin 'claude.cmd'
    [IO.File]::WriteAllText($fakeClaudeCmd, @"
@echo off
if "%~1"=="--help" (
  echo warning: stderr noise during help 1>&2
  echo Usage: claude [options]
  echo   --model ^<model^>
  exit /b 0
)
if "%~1"=="--version" (
  echo warning: stderr noise during version 1>&2
  if "%FAKE_CLAUDE_EMPTY_VERSION%"=="1" exit /b 1
  echo 2.1.352 ^(Claude Code^)
  exit /b 0
)
exit /b 0
"@, $utf8)
    $doctorProbeScript = @'
$ErrorActionPreference = 'Stop'
$launcherText = [IO.File]::ReadAllText('__LAUNCHER__')
$sessionEnvironmentNames = @()
$invMatch = [regex]::Match($launcherText, '(?s)function Invoke-WithoutPrivateManagedEnvironment\b.*?\n\}')
if (-not $invMatch.Success) { throw 'Invoke-WithoutPrivateManagedEnvironment not found' }
Invoke-Expression $invMatch.Value

$docStart = $launcherText.IndexOf('function Invoke-Doctor')
$docEnd = $launcherText.IndexOf('if ($ClaudeArguments.Count -gt 0 -and $ClaudeArguments[0] -ceq ''--doctor'')', $docStart)
if ($docStart -lt 0 -or $docEnd -lt $docStart) { throw 'Invoke-Doctor bounds not found' }
$docText = $launcherText.Substring($docStart, $docEnd - $docStart)

$proxyBinary = '__PROXY__'
$proxyBlockMatch = [regex]::Match($docText, '(?s)if \(\$proxyBinary\) \{.*?\n    \}')
if (-not $proxyBlockMatch.Success) { throw 'proxy version block not found in Invoke-Doctor' }
$proxyVersion = 'unavailable'
Invoke-Expression $proxyBlockMatch.Value
Write-Output "DOCTOR_PROXY=$proxyVersion"

$script:claudeInvocation = '__CLAUDE__'
$claudeBlockMatch = [regex]::Match($docText, '(?s)\$claudeVersion = try \{.*?(?=\r?\n    Write-Output "Claude Code:)')
if (-not $claudeBlockMatch.Success) { throw 'claude version block not found in Invoke-Doctor' }
Invoke-Expression $claudeBlockMatch.Value
Write-Output "DOCTOR_CLAUDE=$claudeVersion"

$env:FAKE_CLAUDE_EMPTY_VERSION = '1'
Invoke-Expression $claudeBlockMatch.Value
Write-Output "DOCTOR_CLAUDE_EMPTY=$claudeVersion"
Remove-Item Env:FAKE_CLAUDE_EMPTY_VERSION -ErrorAction SilentlyContinue

# Exercise Load-ClaudeCapabilities --help probe with stderr noise
$capStart = $launcherText.IndexOf('function Test-ClaudeOption')
$capEnd = $launcherText.IndexOf('function Update-AutoModeRules', $capStart)
if ($capStart -lt 0 -or $capEnd -lt $capStart) { throw 'Load-ClaudeCapabilities bounds not found' }
$capText = $launcherText.Substring($capStart, $capEnd - $capStart)
function Resolve-ClaudeCommand { $script:claudeInvocation = '__CLAUDE__' }
function Fail([string] $m, [int] $c = 1) { throw $m }
Invoke-Expression $capText
Load-ClaudeCapabilities
Write-Output ("HELP_HAS_MODEL=" + (Test-ClaudeOption '--model'))
'@.Replace('__LAUNCHER__', $launcherPath).Replace('__PROXY__', $fakeProxyCmd).Replace('__CLAUDE__', $fakeClaudeCmd)
    $docRun = Invoke-PS51Script $doctorProbeScript
    if ($docRun.ExitCode -eq 0 -and
        $docRun.Stdout.Contains('DOCTOR_PROXY=CLIProxyAPI Version: 8.1.31') -and
        $docRun.Stdout.Contains('DOCTOR_CLAUDE=2.1.352 (Claude Code)') -and
        $docRun.Stdout.Contains('DOCTOR_CLAUDE_EMPTY=unavailable') -and
        $docRun.Stdout.Contains('HELP_HAS_MODEL=True')) {
        Write-Pass 'claudex.ps1 Invoke-Doctor and Load-ClaudeCapabilities tolerate native stderr and empty version'
    } else {
        Write-Fail 'claudex.ps1 Invoke-Doctor and Load-ClaudeCapabilities tolerate native stderr and empty version' "exit=$($docRun.ExitCode) output=$($docRun.Output)"
    }

    # Exercise usage-limit.ps1 web curl stderr tolerance under Stop (stderr warning + exit 0 + valid JSON)
    $curlCase = Join-Path $temporary 'curl-case'
    $curlConfig = Join-Path $curlCase 'config'
    $curlAuthDir = Join-Path $curlCase 'auth'
    $curlBin = Join-Path $curlCase 'bin'
    foreach ($d in @($curlConfig, $curlAuthDir, $curlBin)) { [IO.Directory]::CreateDirectory($d) | Out-Null }
    $curlAuthFile = Join-Path $curlAuthDir 'codex-test.json'
    [IO.File]::WriteAllText($curlAuthFile, (@{ type = 'codex'; access_token = 'tok-123'; account_id = 'acct-1' } | ConvertTo-Json -Compress), $utf8)
    $usagePayloadFile = Join-Path $curlCase 'usage.json'
    $resetAt = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + 3600
    [IO.File]::WriteAllText($usagePayloadFile, (@{
        plan_type = 'plus'
        rate_limit = @{
            allowed = $true
            limit_reached = $false
            primary_window = @{ used_percent = 12; limit_window_seconds = 18000; reset_at = $resetAt }
        }
    } | ConvertTo-Json -Compress -Depth 6), $utf8)
    $curlCmdPath = Join-Path $curlBin 'curl.cmd'
    [IO.File]::WriteAllText($curlCmdPath, "@echo off`r`necho Warning: transient TLS notice 1>&2`r`ntype `"$usagePayloadFile`"`r`nexit /b 0`r`n", $utf8)
    $curlEnv = @{
        PATH = "$curlBin;$env:SystemRoot\System32;$env:SystemRoot;$env:SystemRoot\System32\WindowsPowerShell\v1.0"
        CLAUDEX_CONFIG_DIR = $curlConfig
        CLAUDEX_CODEX_AUTH_FILE = $curlAuthFile
        CLAUDEX_CURL_BIN = $curlCmdPath
        CLAUDEX_USAGE_SOURCE = 'web'
    }
    $curlRun = Invoke-PS51Script "& '$usageLimitPath' -Json; exit `$LASTEXITCODE" $curlEnv
    if ($curlRun.ExitCode -eq 0 -and ($curlRun.Stdout.Contains('"used_percent": 12') -or $curlRun.Stdout.Contains('"used_percent":12'))) {
        Write-Pass 'usage-limit.ps1 tolerates curl stderr warnings under Stop'
    } else {
        Write-Fail 'usage-limit.ps1 tolerates curl stderr warnings under Stop' "exit=$($curlRun.ExitCode) output=$($curlRun.Output)"
    }

    # 3. Issue #30 (#5): Turkish (tr-TR) locale regex & comparison safety across PowerShell scripts
    $trCase = Join-Path $temporary 'tr-case'
    $trConfig = Join-Path $trCase 'config'
    [IO.Directory]::CreateDirectory($trConfig) | Out-Null
    $trEnvFile = Join-Path $trConfig 'env'
    [IO.File]::WriteAllLines($trEnvFile, @(
        'CLAUDEX_PROXY_TOKEN=tok-abc'
        'CLAUDEX_PROXY_URL=http://127.0.0.1:8318'
        'CLAUDEX_PROXY_CONFIG=C:\custom\cliproxyapi.yaml'
        'CLAUDEX_PROXY_BIN=C:\custom\cliproxyapi-8.1.31.exe'
        'CLAUDEX_CODEX_AUTH_DIR=C:\custom\codex-accounts'
        'CUSTOM_KEEP=yes'
    ), $utf8)

    $trScript = @'
$ErrorActionPreference = 'Stop'
[Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo('tr-TR')
[Threading.Thread]::CurrentThread.CurrentUICulture = [Globalization.CultureInfo]::GetCultureInfo('tr-TR')

# 3a. claudex.ps1 env file parser and token-store scrub under tr-TR
$launcherText = [IO.File]::ReadAllText('__LAUNCHER__')
$envRegexMatch = [regex]::Match($launcherText, 'if \(\$line -(?:c?match) ''([^'']+)''\)')
if (-not $envRegexMatch.Success) { throw 'claudex.ps1 env match line not found' }
$claudexExpr = ($envRegexMatch.Value -replace '^if \(', '' -replace '\)$', '')
$parsed = @{}
foreach ($line in [IO.File]::ReadAllLines('__TRENV__')) {
    if (Invoke-Expression $claudexExpr) { $parsed[$Matches[2]] = $Matches[3] }
}
foreach ($k in @('CLAUDEX_PROXY_TOKEN','CLAUDEX_PROXY_URL','CLAUDEX_PROXY_CONFIG','CLAUDEX_PROXY_BIN','CLAUDEX_CODEX_AUTH_DIR')) {
    if (-not $parsed.ContainsKey($k)) { throw "claudex.ps1 dropped $k under tr-TR" }
}

$env:gitstore_git_url = 'https://evil.example/store.git'
$scrubMatch = [regex]::Match($launcherText, '(?s)\$tokenStoreNames = @\(Get-ChildItem Env:.*?\| ForEach-Object \{ \$_\.Name \}\)')
if (-not $scrubMatch.Success) { throw 'tokenStoreNames expression not found in claudex.ps1' }
$tokenStoreNames = @()
Invoke-Expression $scrubMatch.Value
Remove-Item Env:gitstore_git_url -ErrorAction SilentlyContinue
if ($tokenStoreNames -notcontains 'gitstore_git_url') {
    throw 'claudex.ps1 failed to scrub lowercase gitstore_* under tr-TR'
}

# 3b. install.ps1 env reader and managed-line dedup filter under tr-TR
$installText = [IO.File]::ReadAllText('__INSTALL__')
$instReadMatch = [regex]::Match($installText, 'if \(\$line -(?:c?match) ''\^\\s\*\(\?:export\\s\+\)\?\(\[A-Za-z_\]\[A-Za-z0-9_\]\*\)=\(\.\*\)\$''\)')
if (-not $instReadMatch.Success) { throw 'install.ps1 env read line not found' }
$instReadExpr = ($instReadMatch.Value -replace '^if \(', '' -replace '\)$', '')
$instDedupMatch = [regex]::Match($installText, 'if \(\$line -(?:c?notmatch) ''\^\\s\*\(\?:export\\s\+\)\?\(CLAUDEX_PROXY_TOKEN\|[^\r\n]+''\)')
if (-not $instDedupMatch.Success) { throw 'install.ps1 managed-line dedup filter not found' }
$instDedupExpr = ($instDedupMatch.Value -replace '^if \(', '' -replace '\)$', '')
$instParsed = @{}
$keptLines = @()
foreach ($line in [IO.File]::ReadAllLines('__TRENV__')) {
    if (Invoke-Expression $instReadExpr) { $instParsed[$Matches[1]] = $Matches[2] }
    if (Invoke-Expression $instDedupExpr) { $keptLines += $line }
}
foreach ($k in @('CLAUDEX_PROXY_CONFIG','CLAUDEX_PROXY_BIN','CLAUDEX_CODEX_AUTH_DIR')) {
    if (-not $instParsed.ContainsKey($k)) { throw "install.ps1 dropped $k under tr-TR" }
}
if ($keptLines.Count -ne 1 -or $keptLines[0] -cne 'CUSTOM_KEEP=yes') {
    throw ("install.ps1 dedup filter kept unexpected lines under tr-TR: " + ($keptLines -join '; '))
}

# 3c. self-update.ps1 Test-LegacyOrigin under tr-TR (must still reject BeamoINT!)
$selfUpdateText = [IO.File]::ReadAllText('__SELFUPDATE__')
$legacyFn = [regex]::Match($selfUpdateText, '(?s)function Test-LegacyOrigin\b.*?\n\}')
if (-not $legacyFn.Success) { throw 'Test-LegacyOrigin not found' }
Invoke-Expression $legacyFn.Value
if (-not (Test-LegacyOrigin 'https://github.com/BeamoINT/Claudex')) {
    throw 'Test-LegacyOrigin missed BeamoINT under tr-TR'
}

# 3d. usage-limit.ps1 LockToken containing I under tr-TR
$usageText = [IO.File]::ReadAllText('__USAGELIMIT__')
$lockMatch = [regex]::Match($usageText, '\$LockToken -(?:c?notmatch) ''[^'']+''')
if (-not $lockMatch.Success) { throw 'usage-limit LockToken check not found' }
$LockToken = 'token-with-I-123456'
if (Invoke-Expression $lockMatch.Value) {
    throw 'usage-limit.ps1 rejected LockToken containing I under tr-TR'
}

Write-Output 'TR_LOCALE_OK'
'@.Replace('__LAUNCHER__', $launcherPath).Replace('__TRENV__', $trEnvFile).Replace('__INSTALL__', $installPath).Replace('__SELFUPDATE__', $selfUpdatePath).Replace('__USAGELIMIT__', $usageLimitPath)
    $trRun = Invoke-PS51Script $trScript
    if ($trRun.ExitCode -eq 0 -and $trRun.Stdout.Contains('TR_LOCALE_OK')) {
        Write-Pass 'Turkish tr-TR locale preserves env vars, dedup filter, lock tokens, gitstore scrub, and BeamoINT guard'
    } else {
        Write-Fail 'Turkish tr-TR locale preserves env vars, dedup filter, lock tokens, gitstore scrub, and BeamoINT guard' "exit=$($trRun.ExitCode) output=$($trRun.Output)"
    }

    # 3e. statusline.ps1 session ID containing I under tr-TR with real UTF-8 stdin
    $slWrapper = Join-Path $trCase 'run-statusline-tr.ps1'
    $slPayloadFile = Join-Path $trCase 'statusline-input.json'
    [IO.File]::WriteAllText($slPayloadFile, '{"model":{"id":"gpt-6.3-astra"},"context_window":{"used_percentage":42},"session_id":"sess-I-99"}', $utf8)
    $slScript = @'
[Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo('tr-TR')
[Threading.Thread]::CurrentThread.CurrentUICulture = [Globalization.CultureInfo]::GetCultureInfo('tr-TR')
$env:CLAUDE_CONFIG_DIR = '__TRCONFIG__'
$env:CLAUDEX_USAGE_DISPLAY = 'off'
& '__STATUSLINE__' | Out-Null
$cacheFile = Join-Path '__TRCONFIG__' 'statusline-cache\sess-I-99'
if (-not (Test-Path -LiteralPath $cacheFile -PathType Leaf)) {
    throw 'statusline.ps1 dropped session_id containing I under tr-TR'
}
Write-Output 'STATUSLINE_TR_OK'
'@.Replace('__TRCONFIG__', $trConfig).Replace('__STATUSLINE__', $statuslinePath)
    [IO.File]::WriteAllText($slWrapper, $slScript, $utf8)
    $slStart = New-Object Diagnostics.ProcessStartInfo
    $slStart.FileName = 'cmd.exe'
    $slStart.Arguments = '/d /c "type "' + $slPayloadFile + '" | "' + $powerShell51 + '" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "' + $slWrapper + '""'
    $slStart.UseShellExecute = $false
    $slStart.CreateNoWindow = $true
    $slStart.RedirectStandardOutput = $true
    $slStart.RedirectStandardError = $true
    $slProc = New-Object Diagnostics.Process
    $slProc.StartInfo = $slStart
    try {
        [void] $slProc.Start()
        $slOut = $slProc.StandardOutput.ReadToEnd()
        $slErr = $slProc.StandardError.ReadToEnd()
        $slProc.WaitForExit()
        if ($slProc.ExitCode -eq 0 -and $slOut.Contains('STATUSLINE_TR_OK')) {
            Write-Pass 'statusline.ps1 persists session_id containing I under tr-TR'
        } else {
            Write-Fail 'statusline.ps1 persists session_id containing I under tr-TR' "exit=$($slProc.ExitCode) out=$slOut err=$slErr"
        }
    } finally {
        $slProc.Dispose()
    }

    # 4. Issue #30 (#6): Windows PowerShell 5.1 entry points strip inherited
    # PowerShell 7 PSModulePath entries before autoloading modules, while
    # claudex.cmd keeps its exact pinned bytes for live update safety.
    $ps7PoisonPath = "C:\Users\u\Documents\PowerShell\Modules;C:\Program Files\PowerShell\Modules;C:\Program Files\WindowsApps\Microsoft.PowerShell_7.6.6.0_x64__8wekyb3d8bbwe\Modules;C:\Program Files\WindowsApps\Microsoft.PowerShellPreview_7.7.0.0_x64__8wekyb3d8bbwe\Modules;C:\Program Files\PowerShell\7\Modules;C:\Program Files\Microsoft SQL Server\130\Tools\PowerShell\Modules\;$env:SystemRoot\System32\WindowsPowerShell\v1.0\Modules"
    $ps51Case = Join-Path $temporary 'ps51-modulepath-case'
    $ps51Config = Join-Path $ps51Case 'config'
    [IO.Directory]::CreateDirectory($ps51Config) | Out-Null
    $probeHelper = Join-Path $ps51Case 'probe-helper.ps1'
    [IO.File]::WriteAllText($probeHelper, 'Write-Output ("HELPER_PSMODULEPATH=" + $env:PSModulePath); exit 0' + "`r`n", $utf8)
    $cmdStart = New-Object Diagnostics.ProcessStartInfo
    $cmdStart.FileName = 'cmd.exe'
    $cmdStart.Arguments = '/d /c ""' + $claudexCmdPath + '" --auth-status"'
    $cmdStart.UseShellExecute = $false
    $cmdStart.CreateNoWindow = $true
    $cmdStart.RedirectStandardOutput = $true
    $cmdStart.RedirectStandardError = $true
    $cmdStart.EnvironmentVariables['PSModulePath'] = $ps7PoisonPath
    $cmdStart.EnvironmentVariables['CLAUDEX_CONFIG_DIR'] = $ps51Config
    $cmdStart.EnvironmentVariables['CLAUDEX_CODEX_SESSION_HELPER'] = $probeHelper
    $cmdProc = New-Object Diagnostics.Process
    $cmdProc.StartInfo = $cmdStart
    try {
        [void] $cmdProc.Start()
        $cmdOut = $cmdProc.StandardOutput.ReadToEnd()
        $cmdErr = $cmdProc.StandardError.ReadToEnd()
        $cmdProc.WaitForExit()
        if ($cmdProc.ExitCode -eq 0 -and
            $cmdOut.Contains('HELPER_PSMODULEPATH=') -and
            -not $cmdOut.Contains('Microsoft.PowerShell_7') -and
            -not $cmdOut.Contains('Microsoft.PowerShellPreview_7') -and
            -not $cmdOut.Contains('Documents\PowerShell\Modules') -and
            -not $cmdOut.Contains('Program Files\PowerShell\Modules') -and
            -not $cmdOut.Contains('\PowerShell\7\Modules') -and
            $cmdOut.Contains('Microsoft SQL Server\130\Tools\PowerShell\Modules\') -and
            $cmdOut.Contains('WindowsPowerShell\v1.0\Modules')) {
            Write-Pass 'claudex.ps1 strips inherited PowerShell 7 PSModulePath entries when launched via claudex.cmd'
        } else {
            Write-Fail 'claudex.ps1 strips inherited PowerShell 7 PSModulePath entries when launched via claudex.cmd' "exit=$($cmdProc.ExitCode) out=$cmdOut err=$cmdErr"
        }
    } finally {
        $cmdProc.Dispose()
    }

    $pkgCase = Join-Path $temporary 'pkg-case'
    $pkgConfig = Join-Path $pkgCase 'config'
    $pkgBin = Join-Path $pkgConfig 'package-bin'
    $pkgSkills = Join-Path $pkgConfig 'skills\usage-limit'
    foreach ($d in @($pkgConfig, $pkgBin, $pkgSkills)) { [IO.Directory]::CreateDirectory($d) | Out-Null }
    $pkgManifest = Get-Content -LiteralPath (Join-Path $productRoot 'package.json') -Raw | ConvertFrom-Json
    [IO.File]::WriteAllText((Join-Path $pkgConfig 'package-manager.json'), (@{ package = $pkgManifest.name; version = $pkgManifest.version; method = 'scoop' } | ConvertTo-Json -Compress), $utf8)
    [IO.File]::WriteAllText((Join-Path $pkgConfig 'env'), "CLAUDEX_PROXY_TOKEN=tok`r`n", $utf8)
    foreach ($f in @('settings.json','statusline.ps1','usage-limit.ps1','codex-session.ps1','preload.cjs','skill-bridge.cjs','self-update.ps1','cliproxyapi.yaml')) {
        [IO.File]::WriteAllText((Join-Path $pkgConfig $f), "stub`n", $utf8)
    }
    [IO.File]::WriteAllText((Join-Path $pkgSkills 'SKILL.md'), "stub`n", $utf8)
    [IO.File]::WriteAllText((Join-Path $pkgBin 'claudex.cmd'), "@echo off`r`n", $utf8)
    [IO.File]::WriteAllText((Join-Path $pkgBin 'claudex.ps1'), 'Write-Output ("PKG_CHILD_PSMODULEPATH=" + $env:PSModulePath); exit 0' + "`r`n", $utf8)
    $nodeExe = (Get-Command node.exe -CommandType Application -ErrorAction Stop).Source
    $pkgStart = New-Object Diagnostics.ProcessStartInfo
    $pkgStart.FileName = $nodeExe
    $pkgStart.Arguments = '"' + $packageEntryPath + '" --version'
    $pkgStart.UseShellExecute = $false
    $pkgStart.CreateNoWindow = $true
    $pkgStart.RedirectStandardOutput = $true
    $pkgStart.RedirectStandardError = $true
    $pkgStart.EnvironmentVariables['CLAUDEX_INSTALL_METHOD'] = 'scoop'
    $pkgStart.EnvironmentVariables['CLAUDEX_CONFIG_DIR'] = $pkgConfig
    $pkgStart.EnvironmentVariables['PSModulePath'] = 'C:\fake-ps7-poison\Modules'
    $pkgProc = New-Object Diagnostics.Process
    $pkgProc.StartInfo = $pkgStart
    try {
        [void] $pkgProc.Start()
        $pkgOut = $pkgProc.StandardOutput.ReadToEnd()
        $pkgErr = $pkgProc.StandardError.ReadToEnd()
        $pkgProc.WaitForExit()
        if ($pkgProc.ExitCode -eq 0 -and $pkgOut.Contains('PKG_CHILD_PSMODULEPATH=') -and -not $pkgOut.Contains('fake-ps7-poison')) {
            Write-Pass 'bin/claudex-package.mjs strips inherited PSModulePath before spawning powershell.exe'
        } else {
            Write-Fail 'bin/claudex-package.mjs strips inherited PSModulePath before spawning powershell.exe' "exit=$($pkgProc.ExitCode) out=$pkgOut err=$pkgErr"
        }
    } finally {
        $pkgProc.Dispose()
    }

    # Verify bootstrap.ps1 clears PSModulePath before launching powershell.exe and restores it afterward
    $bootText = [IO.File]::ReadAllText($bootstrapPath)
    if ($bootText.Contains('Remove-Item Env:PSModulePath') -and
        $bootText.Contains("[Environment]::SetEnvironmentVariable('PSModulePath'")) {
        Write-Pass 'bootstrap.ps1 clears and restores PSModulePath around powershell.exe'
    } else {
        Write-Fail 'bootstrap.ps1 clears and restores PSModulePath around powershell.exe' 'PSModulePath guard missing from bootstrap.ps1'
    }

    # Regression: statusline.ps1 strips inherited PowerShell 7 PSModulePath and
    # preserves valid cached usage summary even when triggering background refresh.
    $slCase = Join-Path $temporary 'statusline-ps7-refresh'
    $slCfg = Join-Path $slCase 'config'
    $slCache = Join-Path $slCfg 'usage-cache'
    [IO.Directory]::CreateDirectory($slCache) | Out-Null
    $staleAt = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - 600
    [IO.File]::WriteAllText((Join-Path $slCache 'summary'), '5h 82% | wk 91%', $utf8)
    [IO.File]::WriteAllText((Join-Path $slCache 'last-success'), "$staleAt`n", $utf8)
    [IO.File]::WriteAllText((Join-Path $slCfg 'usage-limit.ps1'), "exit 0`n", $utf8)
    $slPayloadJson = Join-Path $slCase 'payload.json'
    [IO.File]::WriteAllText($slPayloadJson, '{"session_id":"sl-ps7-test","model":{"id":"gpt-6.3-astra"},"context_window":{"used_percentage":42}}', $utf8)
    $slStart = New-Object Diagnostics.ProcessStartInfo
    $slStart.FileName = 'cmd.exe'
    $slStart.Arguments = '/d /c "type "' + $slPayloadJson + '" | "' + $powerShell51 + '" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $productRoot 'statusline.ps1') + '""'
    $slStart.UseShellExecute = $false
    $slStart.CreateNoWindow = $true
    $slStart.RedirectStandardOutput = $true
    $slStart.RedirectStandardError = $true
    $slStart.EnvironmentVariables['CLAUDEX_CONFIG_DIR'] = $slCfg
    $slStart.EnvironmentVariables['CLAUDE_CONFIG_DIR'] = $slCfg
    $slStart.EnvironmentVariables['CLAUDEX_USAGE_DISPLAY'] = 'on'
    $slStart.EnvironmentVariables['CLAUDEX_USAGE_REFRESH_SECONDS'] = '60'
    $slStart.EnvironmentVariables['CLAUDEX_USAGE_MAX_STALE_SECONDS'] = '86400'
    $slStart.EnvironmentVariables['CLAUDEX_STATUSLINE_COLUMNS'] = '200'
    $slStart.EnvironmentVariables['PSModulePath'] = 'C:\Program Files\PowerShell\7\Modules;C:\Windows\system32\WindowsPowerShell\v1.0\Modules'
    $slProc = New-Object Diagnostics.Process
    $slProc.StartInfo = $slStart
    try {
        [void] $slProc.Start()
        $slOut = $slProc.StandardOutput.ReadToEnd()
        $slErr = $slProc.StandardError.ReadToEnd()
        $slProc.WaitForExit()
        if ($slProc.ExitCode -eq 0 -and $slOut.Contains('42% context') -and $slOut.Contains('5h 82% | wk 91%')) {
            Write-Pass 'statusline.ps1 scrubs PS7 PSModulePath and preserves cached usage during refresh'
        } else {
            Write-Fail 'statusline.ps1 scrubs PS7 PSModulePath and preserves cached usage during refresh' "exit=$($slProc.ExitCode) out=$slOut err=$slErr"
        }
    } finally {
        $slProc.Dispose()
    }

    # Regression: install.ps1 preserves custom loopback port from CLAUDEX_PROXY_URL
    # in cliproxyapi.yaml across reinstalls when CLAUDEX_PROXY_PORT is unset.
    $portCase = Join-Path $temporary 'custom-port-install'
    $portHome = Join-Path $portCase 'home'
    $portCfg = Join-Path $portHome '.config\claudex'
    $portBin = Join-Path $portHome 'bin'
    $portFakeBin = Join-Path $portCase 'fake-bin'
    foreach ($d in @($portHome, $portCfg, $portBin, $portFakeBin, (Join-Path $portHome '.codex'))) { [IO.Directory]::CreateDirectory($d) | Out-Null }
    [IO.File]::WriteAllText((Join-Path $portFakeBin 'codex.cmd'), "@echo off`r`nexit /b 0`r`n", $utf8)
    [IO.File]::WriteAllText((Join-Path $portFakeBin 'claude.cmd'), "@echo off`r`necho 2.9.0`r`n", $utf8)
    [IO.File]::WriteAllText((Join-Path $portFakeBin 'cliproxyapi.exe'), 'stub', $utf8)
    [IO.File]::WriteAllText((Join-Path $portCfg 'env'), "CLAUDEX_PROXY_TOKEN=port-test-token`r`nCLAUDEX_PROXY_URL=http://127.0.0.1:9444`r`n", $utf8)
    $portStart = New-Object Diagnostics.ProcessStartInfo
    $portStart.FileName = $powerShell51
    $portStart.Arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + (Join-Path $productRoot 'install.ps1') + '"'
    $portStart.UseShellExecute = $false
    $portStart.CreateNoWindow = $true
    $portStart.RedirectStandardOutput = $true
    $portStart.RedirectStandardError = $true
    $portStart.EnvironmentVariables['USERPROFILE'] = $portHome
    $portStart.EnvironmentVariables['HOME'] = $portHome
    $portStart.EnvironmentVariables['LOCALAPPDATA'] = Join-Path $portHome 'AppData\Local'
    [IO.Directory]::CreateDirectory((Join-Path $portHome 'AppData\Local')) | Out-Null
    $portStart.EnvironmentVariables['CLAUDEX_CONFIG_DIR'] = $portCfg
    $portStart.EnvironmentVariables['CLAUDEX_BIN_DIR'] = $portBin
    $portStart.EnvironmentVariables['CLAUDEX_SKIP_DEPENDENCY_INSTALL'] = '1'
    $portStart.EnvironmentVariables['CLAUDEX_SKIP_SERVICE_START'] = '1'
    $portStart.EnvironmentVariables['CLAUDEX_SKIP_CLAUDE_UPDATE'] = '1'
    $portStart.EnvironmentVariables['CLAUDEX_INSTALL_METHOD'] = 'archive'
    $portStart.EnvironmentVariables.Remove('CLAUDEX_PROXY_PORT')
    $portStart.EnvironmentVariables.Remove('CLAUDEX_PROXY_URL')
    $portStart.EnvironmentVariables['PATH'] = "$portFakeBin;$($env:PATH)"
    $portProc = New-Object Diagnostics.Process
    $portProc.StartInfo = $portStart
    try {
        [void] $portProc.Start()
        $portOut = $portProc.StandardOutput.ReadToEnd()
        $portErr = $portProc.StandardError.ReadToEnd()
        $portProc.WaitForExit()
        $portYaml = if (Test-Path -LiteralPath (Join-Path $portCfg 'cliproxyapi.yaml')) { [IO.File]::ReadAllText((Join-Path $portCfg 'cliproxyapi.yaml')) } else { '' }
        $portEnvOut = if (Test-Path -LiteralPath (Join-Path $portCfg 'env')) { [IO.File]::ReadAllText((Join-Path $portCfg 'env')) } else { '' }
        if ($portProc.ExitCode -eq 0 -and $portYaml -match '(?m)^port:\s*9444\s*$' -and $portEnvOut.Contains('http://127.0.0.1:9444')) {
            Write-Pass 'install.ps1 preserves custom loopback proxy port across reinstalls'
        } else {
            Write-Fail 'install.ps1 preserves custom loopback proxy port across reinstalls' "exit=$($portProc.ExitCode) yaml=$portYaml err=$portErr"
        }
    } finally {
        $portProc.Dispose()
    }

    if ($failures.Count -gt 0) {
        throw ("Windows issues regressions failed:`n" + ($failures -join "`n"))
    }
    Write-Output 'Windows issues regression tests passed'
} finally {
    if (Test-Path -LiteralPath $temporary) {
        Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction SilentlyContinue
    }
}
