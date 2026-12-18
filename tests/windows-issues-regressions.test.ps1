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

function Invoke-PS51Script([string] $ScriptBody, [hashtable] $EnvOverrides = @{}) {
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($ScriptBody))
    $startInfo = New-Object Diagnostics.ProcessStartInfo
    $startInfo.FileName = $powerShell51
    $startInfo.Arguments = "-NoLogo -NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded"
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

    $loginRun = Invoke-PS51Script "& '$launcherPath' --login; exit `$LASTEXITCODE" $authEnv
    $logoutRun = Invoke-PS51Script "& '$launcherPath' --logout; exit `$LASTEXITCODE" $authEnv
    $codexCalls = if (Test-Path -LiteralPath $codexLog) { [IO.File]::ReadAllText($codexLog) } else { '' }
    if ($loginRun.ExitCode -eq 0 -and $logoutRun.ExitCode -eq 0 -and
        $codexCalls.Contains('login') -and $codexCalls.Contains('logout')) {
        Write-Pass 'claudex --login and --logout forward their action to codex-session.ps1'
    } else {
        Write-Fail 'claudex --login and --logout forward their action to codex-session.ps1' "login=$($loginRun.ExitCode) logout=$($logoutRun.ExitCode) log=$codexCalls out=$($loginRun.Output) / $($logoutRun.Output)"
    }

    # 2. Issue #30 (#4): Get-ProxyVersion in install.ps1 and --doctor proxy/claude probes
    # tolerate native stderr (like Go's "flag provided but not defined: -version") under Stop.
    $probeCase = Join-Path $temporary 'probe-case'
    [IO.Directory]::CreateDirectory($probeCase) | Out-Null
    $fakeProxyCmd = Join-Path $probeCase 'cliproxyapi-8.1.31.cmd'
    # Write stderr before stdout to test both NativeCommandError suppression
    # and stdout preference when stderr races ahead on a pipe.
    [IO.File]::WriteAllText($fakeProxyCmd, "@echo off`r`necho flag provided but not defined: -version 1>&2`r`necho CLIProxyAPI Version: 8.1.31, Commit: test, BuiltAt: 2026-12-18`r`nexit /b 2`r`n", $utf8)
    $proxyVersionScript = @"
`$ErrorActionPreference = 'Stop'
`$installText = [IO.File]::ReadAllText('$installPath')
`$match = [regex]::Match(`$installText, '(?s)function Get-ProxyVersion\b.*?\n\}')
if (-not `$match.Success) { throw 'Get-ProxyVersion not found' }
Invoke-Expression `$match.Value
`$v = Get-ProxyVersion '$fakeProxyCmd'
Write-Output "VERSION=`$v"
"@
    $pvRun = Invoke-PS51Script $proxyVersionScript
    if ($pvRun.ExitCode -eq 0 -and $pvRun.Stdout.Contains('VERSION=CLIProxyAPI Version: 8.1.31')) {
        Write-Pass 'install.ps1 Get-ProxyVersion captures stdout version line despite stderr and exit 2'
    } else {
        Write-Fail 'install.ps1 Get-ProxyVersion captures stdout version line despite stderr and exit 2' "exit=$($pvRun.ExitCode) output=$($pvRun.Output)"
    }

    # Test Invoke-Doctor's proxy -version probe directly under PS 5.1 Stop
    $doctorCase = Join-Path $temporary 'doctor-case'
    $doctorConfig = Join-Path $doctorCase 'config'
    $doctorBin = Join-Path $doctorCase 'bin'
    foreach ($d in @($doctorConfig, $doctorBin)) { [IO.Directory]::CreateDirectory($d) | Out-Null }
    $fakeClaudeCmd = Join-Path $doctorBin 'claude.cmd'
    [IO.File]::WriteAllText($fakeClaudeCmd, @"
@echo off
if "%~1"=="--help" (
  echo Usage: claude [options]
  echo   --model ^<model^>
  echo warning: stderr noise during help 1>&2
  exit /b 0
)
if "%~1"=="--version" (
  echo 2.1.352 ^(Claude Code^)
  echo warning: stderr noise during version 1>&2
  exit /b 0
)
exit /b 0
"@, $utf8)
    # Run Load-ClaudeCapabilities and proxy -version probe via claudex.ps1 --version / --help path
    $helpProbeScript = @'
$ErrorActionPreference = 'Stop'
$launcherText = [IO.File]::ReadAllText('__LAUNCHER__')
$docStart = $launcherText.IndexOf('function Invoke-Doctor')
$docEnd = $launcherText.IndexOf('if ($ClaudeArguments.Count -gt 0 -and $ClaudeArguments[0] -ceq ''--doctor'')', $docStart)
if ($docStart -lt 0 -or $docEnd -lt $docStart) { throw 'Invoke-Doctor bounds not found' }
$docText = $launcherText.Substring($docStart, $docEnd - $docStart)
$proxyBinary = '__PROXY__'
function Invoke-WithoutPrivateManagedEnvironment { param([scriptblock] $Action, [string[]] $PreserveNames = @()); & $Action }
$proxyBlockMatch = [regex]::Match($docText, '(?s)if \(\$proxyBinary\) \{.*?\n    \}')
if (-not $proxyBlockMatch.Success) { throw 'proxy version block not found in Invoke-Doctor' }
$proxyVersion = 'unavailable'
Invoke-Expression $proxyBlockMatch.Value
Write-Output "DOCTOR_PROXY=$proxyVersion"
'@.Replace('__LAUNCHER__', $launcherPath).Replace('__PROXY__', $fakeProxyCmd)
    $docRun = Invoke-PS51Script $helpProbeScript
    if ($docRun.ExitCode -eq 0 -and $docRun.Stdout.Contains('DOCTOR_PROXY=CLIProxyAPI Version: 8.1.31')) {
        Write-Pass 'claudex.ps1 Invoke-Doctor tolerates CLIProxyAPI -version stderr and exit 2'
    } else {
        Write-Fail 'claudex.ps1 Invoke-Doctor tolerates CLIProxyAPI -version stderr and exit 2' "exit=$($docRun.ExitCode) output=$($docRun.Output)"
    }

    # 3. Issue #30 (#5): Turkish (tr-TR) locale regex safety across PowerShell scripts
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
    ), $utf8)

    $trScript = @'
$ErrorActionPreference = 'Stop'
[Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo('tr-TR')
[Threading.Thread]::CurrentThread.CurrentUICulture = [Globalization.CultureInfo]::GetCultureInfo('tr-TR')

# 3a. claudex.ps1 env file parser under tr-TR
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

# 3b. install.ps1 env reader under tr-TR
$installText = [IO.File]::ReadAllText('__INSTALL__')
$instReadMatch = [regex]::Match($installText, 'if \(\$line -(?:c?match) ''\^\\s\*\(\?:export\\s\+\)\?\(\[A-Za-z_\]\[A-Za-z0-9_\]\*\)=\(\.\*\)\$''\)')
if (-not $instReadMatch.Success) { throw 'install.ps1 env read line not found' }
$instReadExpr = ($instReadMatch.Value -replace '^if \(', '' -replace '\)$', '')
$instParsed = @{}
foreach ($line in [IO.File]::ReadAllLines('__TRENV__')) {
    if (Invoke-Expression $instReadExpr) { $instParsed[$Matches[1]] = $Matches[2] }
}
foreach ($k in @('CLAUDEX_PROXY_CONFIG','CLAUDEX_PROXY_BIN','CLAUDEX_CODEX_AUTH_DIR')) {
    if (-not $instParsed.ContainsKey($k)) { throw "install.ps1 dropped $k under tr-TR" }
}

# 3c. self-update.ps1 Test-LegacyOrigin under tr-TR (must still reject BeamoINT!)
$selfUpdateText = [IO.File]::ReadAllText('__SELFUPDATE__')
$legacyFn = [regex]::Match($selfUpdateText, '(?s)function Test-LegacyOrigin\b.*?\n\}')
if (-not $legacyFn.Success) { throw 'Test-LegacyOrigin not found' }
Invoke-Expression $legacyFn.Value
if (-not (Test-LegacyOrigin 'https://github.com/BeamoINT/Claudex')) {
    throw 'Test-LegacyOrigin missed BeamoINT under tr-TR'
}

# 3d. statusline.ps1 session ID containing I under tr-TR
$env:CLAUDE_CONFIG_DIR = '__TRCONFIG__'
$env:CLAUDEX_USAGE_DISPLAY = 'off'
$payload = '{"model":{"id":"gpt-6.3-astra"},"context_window":{"used_percentage":42},"session_id":"sess-I-99"}'
$payload | & '__STATUSLINE__' | Out-Null
$cacheFile = Join-Path '__TRCONFIG__' 'statusline-cache\sess-I-99'
if (-not (Test-Path -LiteralPath $cacheFile -PathType Leaf)) {
    throw 'statusline.ps1 dropped session_id containing I under tr-TR'
}

# 3e. usage-limit.ps1 LockToken containing I under tr-TR
$usageText = [IO.File]::ReadAllText('__USAGELIMIT__')
$lockMatch = [regex]::Match($usageText, '\$LockToken -(?:c?notmatch) ''[^'']+''')
if (-not $lockMatch.Success) { throw 'usage-limit LockToken check not found' }
$LockToken = 'token-with-I-123456'
if (Invoke-Expression $lockMatch.Value) {
    throw 'usage-limit.ps1 rejected LockToken containing I under tr-TR'
}

Write-Output 'TR_LOCALE_OK'
'@.Replace('__LAUNCHER__', $launcherPath).Replace('__TRENV__', $trEnvFile).Replace('__INSTALL__', $installPath).Replace('__SELFUPDATE__', $selfUpdatePath).Replace('__TRCONFIG__', $trConfig).Replace('__STATUSLINE__', $statuslinePath).Replace('__USAGELIMIT__', $usageLimitPath)
    $trRun = Invoke-PS51Script $trScript
    if ($trRun.ExitCode -eq 0 -and $trRun.Stdout.Contains('TR_LOCALE_OK')) {
        Write-Pass 'Turkish tr-TR locale preserves env vars, session IDs, lock tokens, and BeamoINT guard'
    } else {
        Write-Fail 'Turkish tr-TR locale preserves env vars, session IDs, lock tokens, and BeamoINT guard' "exit=$($trRun.ExitCode) output=$($trRun.Output)"
    }

    # 4. Issue #30 (#6): claudex.cmd and bin/claudex-package.mjs clear inherited PSModulePath
    $cmdCase = Join-Path $temporary 'cmd-case'
    [IO.Directory]::CreateDirectory($cmdCase) | Out-Null
    Copy-Item -LiteralPath $claudexCmdPath -Destination (Join-Path $cmdCase 'claudex.cmd')
    [IO.File]::WriteAllText((Join-Path $cmdCase 'claudex.ps1'), 'Write-Output ("CHILD_PSMODULEPATH=" + $env:PSModulePath); exit 0' + "`r`n", $utf8)
    $cmdStart = New-Object Diagnostics.ProcessStartInfo
    $cmdStart.FileName = 'cmd.exe'
    $cmdStart.Arguments = '/d /c "' + (Join-Path $cmdCase 'claudex.cmd') + '"'
    $cmdStart.UseShellExecute = $false
    $cmdStart.CreateNoWindow = $true
    $cmdStart.RedirectStandardOutput = $true
    $cmdStart.RedirectStandardError = $true
    $cmdStart.EnvironmentVariables['PSModulePath'] = 'C:\fake-ps7-poison\Modules'
    $cmdProc = New-Object Diagnostics.Process
    $cmdProc.StartInfo = $cmdStart
    try {
        [void] $cmdProc.Start()
        $cmdOut = $cmdProc.StandardOutput.ReadToEnd()
        $cmdErr = $cmdProc.StandardError.ReadToEnd()
        $cmdProc.WaitForExit()
        if ($cmdProc.ExitCode -eq 0 -and $cmdOut.Contains('CHILD_PSMODULEPATH=') -and -not $cmdOut.Contains('fake-ps7-poison')) {
            Write-Pass 'claudex.cmd clears inherited PowerShell 7 PSModulePath before starting powershell.exe'
        } else {
            Write-Fail 'claudex.cmd clears inherited PowerShell 7 PSModulePath before starting powershell.exe' "exit=$($cmdProc.ExitCode) out=$cmdOut err=$cmdErr"
        }
    } finally {
        $cmdProc.Dispose()
    }

    # Also verify bin/claudex-package.mjs strips PSModulePath when spawning powershell.exe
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

    if ($failures.Count -gt 0) {
        throw ("Windows issues regressions failed:`n" + ($failures -join "`n"))
    }
    Write-Output 'Windows issues regression tests passed'
} finally {
    if (Test-Path -LiteralPath $temporary) {
        Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction SilentlyContinue
    }
}
