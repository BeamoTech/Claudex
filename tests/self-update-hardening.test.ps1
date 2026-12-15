#Requires -Version 5.1
# Automatic update hardening regressions for the Windows updater and launcher.
# Every case runs against local fixtures; nothing here touches the network.
# CLAUDEX_TEST_KEEP_GOING=1 lists every failing case instead of stopping.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    Write-Output 'Windows self-update hardening regressions skipped on non-Windows host'
    return
}

$root = Split-Path $PSScriptRoot -Parent
$temporary = Join-Path ([IO.Path]::GetTempPath()) ('claudex-update-hardening-' + [guid]::NewGuid().ToString('N'))
$config = Join-Path $temporary 'config'
$update = Join-Path $config 'update\claudex'
$fixture = Join-Path $temporary 'fixture'
$fakeBin = Join-Path $temporary 'bin'
$launcherBin = Join-Path $temporary 'launcher-bin'
$requestLog = Join-Path $temporary 'requests.log'
$utf8 = New-Object Text.UTF8Encoding($false)
$shell = (Get-Process -Id $PID).Path
$helper = Join-Path $root 'self-update.ps1'
$script:failures = 0
$script:holder = $null

function Assert-True([bool] $Condition, [string] $Message) {
    if ($Condition) { return }
    if ($env:CLAUDEX_TEST_KEEP_GOING -eq '1') {
        [Console]::Error.WriteLine("self-update hardening: $Message")
        $script:failures++
        return
    }
    throw "assertion failed: $Message"
}

function Write-Json([string] $Path, $Value) {
    [IO.Directory]::CreateDirectory((Split-Path $Path -Parent)) | Out-Null
    [IO.File]::WriteAllText($Path, (($Value | ConvertTo-Json -Depth 10) + "`n"), $utf8)
}

function Write-Receipt([string] $Version, [string] $Method) {
    Write-Json (Join-Path $config 'install.json') ([ordered]@{
        schema = 1; version = $Version; method = $Method; binDir = $launcherBin; repository = 'BeamoTech/Claudex'
    })
}

function Write-Release([string] $Tag, [bool] $Prerelease = $false) {
    $version = $Tag.TrimStart('v')
    $zipName = "claudex-$version-windows.zip"
    Write-Json (Join-Path $fixture 'latest.json') ([ordered]@{
        tag_name = $Tag; draft = $false; prerelease = $Prerelease; published_at = '2026-12-01T00:00:00Z'
        assets = @(
            [ordered]@{ name = $zipName; url = "https://api.github.com/assets/$zipName" },
            [ordered]@{ name = 'SHA256SUMS'; url = 'https://api.github.com/assets/SHA256SUMS' }
        )
    })
    [IO.File]::WriteAllText((Join-Path $fixture 'latest-redirect.txt'), "https://github.com/BeamoTech/Claudex/releases/tag/$Tag`n", $utf8)
}

function Reset-State { Remove-Item -LiteralPath $update -Recurse -Force -ErrorAction SilentlyContinue }

function Get-State { return (Get-Content -LiteralPath (Join-Path $update 'state.json') -Raw | ConvertFrom-Json) }

function Get-StateValue([string] $Name) {
    $state = Get-State
    $property = $state.PSObject.Properties[$Name]
    if ($null -eq $property -or $null -eq $property.Value) { return '' }
    return [string] $property.Value
}

function Invoke-Helper([string] $Action, [hashtable] $Environment = @{}) {
    $saved = @{}
    foreach ($name in $Environment.Keys) {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
        [Environment]::SetEnvironmentVariable($name, [string] $Environment[$name], 'Process')
    }
    $savedPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = & $shell -NoLogo -NoProfile -ExecutionPolicy Bypass -File $helper $Action 2>&1
        return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = (($output | ForEach-Object { [string] $_ }) -join "`n") }
    } finally {
        $ErrorActionPreference = $savedPreference
        foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name], 'Process') }
        $global:LASTEXITCODE = 0
    }
}

function Get-Requests {
    if (-not (Test-Path -LiteralPath $requestLog -PathType Leaf)) { return @() }
    return @([IO.File]::ReadAllLines($requestLog) | Where-Object { $_ })
}

function New-ZipFixture([string] $Version, [string] $InstallerBody) {
    $source = Join-Path $temporary "zip-source-$Version"
    Remove-Item -LiteralPath $source -Recurse -Force -ErrorAction SilentlyContinue
    $releaseRoot = Join-Path $source "claudex-$Version"
    [IO.Directory]::CreateDirectory($releaseRoot) | Out-Null
    [IO.File]::WriteAllText((Join-Path $releaseRoot 'package.json'), "{`"version`":`"$Version`"}`n", $utf8)
    [IO.File]::WriteAllText((Join-Path $releaseRoot 'skill-bridge.cjs'), "'use strict';`n", $utf8)
    [IO.File]::WriteAllText((Join-Path $releaseRoot 'install.ps1'), $InstallerBody, $utf8)
    $zipName = "claudex-$Version-windows.zip"
    $zip = Join-Path $fixture $zipName
    Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
    Compress-Archive -LiteralPath $releaseRoot -DestinationPath $zip
    $digest = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
    [IO.File]::WriteAllText((Join-Path $fixture 'SHA256SUMS'), "$digest  $zipName`n", $utf8)
    return $zip
}

$savedEnvironment = @{}
foreach ($name in @('CLAUDEX_CONFIG_DIR', 'CLAUDEX_TEST_MODE', 'CLAUDEX_TEST_UPDATE_FIXTURE_DIR', 'CLAUDEX_TEST_UPDATE_REQUEST_LOG',
        'CLAUDEX_UPDATE_BACKGROUND', 'CLAUDEX_UPDATE_INTERVAL_SECONDS', 'PATH', 'GITHUB_TOKEN', 'SCOOP')) {
    $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
}
try {
    foreach ($directory in @($config, $fixture, $fakeBin, $launcherBin)) { [IO.Directory]::CreateDirectory($directory) | Out-Null }
    $env:CLAUDEX_CONFIG_DIR = $config
    $env:CLAUDEX_TEST_MODE = '1'
    $env:CLAUDEX_TEST_UPDATE_FIXTURE_DIR = $fixture
    $env:CLAUDEX_TEST_UPDATE_REQUEST_LOG = $requestLog
    Remove-Item Env:CLAUDEX_UPDATE_BACKGROUND, Env:CLAUDEX_UPDATE_INTERVAL_SECONDS, Env:GITHUB_TOKEN -ErrorAction SilentlyContinue
    $env:PATH = "$fakeBin$([IO.Path]::PathSeparator)$env:PATH"
    # Never scan the real Scoop buckets of the account running the tests.
    $env:SCOOP = Join-Path $temporary 'scoop'
    $scoopLog = Join-Path $temporary 'scoop.log'
    $wingetLog = Join-Path $temporary 'winget.log'
    [IO.File]::WriteAllText((Join-Path $fakeBin 'scoop.cmd'), "@echo off`r`necho %*>>`"$scoopLog`"`r`nif defined FAKE_SCOOP_EXIT exit /b %FAKE_SCOOP_EXIT%`r`nexit /b 1`r`n", $utf8)
    $brewLog = Join-Path $temporary 'brew.log'
    $tapRoot = Join-Path $temporary 'taps'
    [IO.File]::WriteAllText((Join-Path $fakeBin 'brew.cmd'), (@(
        '@echo off',
        'if not "%~1"=="tap" goto :not_tap',
        'if defined FAKE_BREW_TAPS echo %FAKE_BREW_TAPS%',
        'exit /b 0',
        ':not_tap',
        "if `"%~1`"==`"--repo`" (echo $tapRoot\beamoint-tap& exit /b 0)",
        "echo %*>>`"$brewLog`"",
        'exit /b 0') -join "`r`n") + "`r`n", $utf8)
    # Only `git -C DIR config --get remote.origin.url` is modeled.
    [IO.File]::WriteAllText((Join-Path $fakeBin 'git.cmd'), (@(
        '@echo off',
        'if not "%~1"=="-C" exit /b 2',
        'if not exist "%~2\origin-url" exit /b 1',
        'type "%~2\origin-url"') -join "`r`n") + "`r`n", $utf8)
    # The package manager's public wrapper reports the packaged release.
    [IO.File]::WriteAllText((Join-Path $fakeBin 'claudex.cmd'), (@(
        '@echo off',
        'if "%~1"=="--package-version" (echo %FAKE_PACKAGE_VERSION%& exit /b 0)',
        'exit /b 2') -join "`r`n") + "`r`n", $utf8)
    [IO.File]::WriteAllText((Join-Path $fakeBin 'winget.cmd'), "@echo off`r`necho %*>>`"$wingetLog`"`r`nexit /b 0`r`n", $utf8)

    Write-Receipt '1.3.1' 'archive'
    Write-Release 'v1.3.2'

    # 1. A foreground command explains lock contention; a background run is quiet.
    Reset-State
    $holderReady = Join-Path $temporary 'holder-ready'
    $holderContinue = Join-Path $temporary 'holder-continue'
    $env:CLAUDEX_TEST_UPDATE_LOCK_AFTER_PUBLISH_READY = $holderReady
    $env:CLAUDEX_TEST_UPDATE_LOCK_AFTER_PUBLISH_CONTINUE = $holderContinue
    $holderParameters = @{
        FilePath = $shell
        ArgumentList = @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $helper + '"'), '-Check')
        PassThru = $true
        WindowStyle = 'Hidden'
    }
    $script:holder = Start-Process @holderParameters
    Remove-Item Env:CLAUDEX_TEST_UPDATE_LOCK_AFTER_PUBLISH_READY, Env:CLAUDEX_TEST_UPDATE_LOCK_AFTER_PUBLISH_CONTINUE
    for ($attempt = 0; $attempt -lt 1500 -and -not (Test-Path -LiteralPath $holderReady); $attempt++) { Start-Sleep -Milliseconds 20 }
    Assert-True (Test-Path -LiteralPath $holderReady) 'lock holder reached its pause'
    $busy = Invoke-Helper '-Check' @{ CLAUDEX_TEST_UPDATE_LOCK_ATTEMPTS = '3' }
    $busyBackground = Invoke-Helper '-Apply' @{ CLAUDEX_TEST_UPDATE_LOCK_ATTEMPTS = '3'; CLAUDEX_UPDATE_BACKGROUND = '1' }
    [IO.File]::WriteAllText($holderContinue, "continue`n", $utf8)
    Assert-True ($script:holder.WaitForExit(60000)) 'lock holder exits'
    Remove-Item Env:CLAUDEX_TEST_UPDATE_LOCK_ATTEMPTS -ErrorAction SilentlyContinue
    Assert-True ($busy.ExitCode -eq 1) "foreground check with a busy lock exited $($busy.ExitCode)"
    Assert-True ($busy.Output.Contains('another Claudex update is already running')) "busy lock explanation: $($busy.Output)"
    Assert-True ($busyBackground.ExitCode -eq 0 -and -not $busyBackground.Output) "background apply with a busy lock: $($busyBackground.Output)"

    # 2. A failed background check retries once its backoff deadline passes.
    Reset-State
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    Write-Json (Join-Path $update 'state.json') ([ordered]@{
        schemaVersion = 1; currentVersion = '1.3.1'; lastCheckAt = $now - 600; nextCheckAt = $now - 1
        consecutiveFailures = 1; lastError = 'offline'
    })
    Remove-Item -LiteralPath $requestLog -Force -ErrorAction SilentlyContinue
    [void] (Invoke-Helper '-Check' @{ CLAUDEX_UPDATE_BACKGROUND = '1' })
    Assert-True ((Get-Requests) -contains 'https://api.github.com/repos/BeamoTech/Claudex/releases/latest') 'background check ignored an elapsed failure backoff'
    Assert-True ((Get-StateValue 'consecutiveFailures') -eq '0' -and (Get-StateValue 'latestVersion') -eq '1.3.2') 'retried background check recorded success'

    # 3. Package manager failures are recorded with the failed version, and
    #    repeated apply failures keep growing the backoff.
    Reset-State
    Write-Receipt '1.3.1' 'scoop'
    $managerFailure = Invoke-Helper '-Apply'
    Assert-True ($managerFailure.ExitCode -eq 1) "failed Scoop update exited $($managerFailure.ExitCode)"
    Assert-True ((Get-StateValue 'lastFailedVersion') -eq '1.3.2') 'Scoop failure records the failed version'
    Assert-True (-not [string]::IsNullOrEmpty((Get-StateValue 'lastFailedError'))) 'Scoop failure records why the release failed'
    Assert-True ((Get-StateValue 'consecutiveFailures') -eq '1') 'first Scoop failure is counted'
    [void] (Invoke-Helper '-Apply')
    Assert-True ((Get-StateValue 'consecutiveFailures') -eq '2') 'a repeated apply failure grows the failure count'
    # A later check keeps the failed release until it is installed, so the
    # launcher can still report it, as on Unix.
    [void] (Invoke-Helper '-Check')
    Assert-True ((Get-StateValue 'lastFailedVersion') -eq '1.3.2' -and (Get-StateValue 'latestVersion') -eq '1.3.2') 'a check dropped the failed release before it was installed'
    $olderFailureState = Get-State
    $olderFailureState.lastFailedVersion = '1.3.0'
    Write-Json (Join-Path $update 'state.json') $olderFailureState
    [void] (Invoke-Helper '-Check')
    Assert-True (-not (Get-StateValue 'lastFailedVersion') -and -not (Get-StateValue 'lastFailedError')) 'a check kept a failed release that is not newer than the installed one'

    # 4. A WinGet receipt fails clearly without invoking WinGet.
    Reset-State
    Write-Receipt '1.3.1' 'winget'
    Remove-Item -LiteralPath $wingetLog -Force -ErrorAction SilentlyContinue
    $winget = Invoke-Helper '-Apply'
    Assert-True ($winget.ExitCode -eq 1 -and $winget.Output.Contains('WinGet is not a supported Claudex update channel')) "WinGet failure: $($winget.Output)"
    Assert-True (-not (Test-Path -LiteralPath $wingetLog)) 'WinGet was not invoked for an unsupported channel'
    Write-Receipt '1.3.1' 'archive'

    # 5. A rate limited API falls back to the public release redirect.
    foreach ($apiStatus in @('403', '429')) {
        Reset-State
        Remove-Item -LiteralPath $requestLog -Force -ErrorAction SilentlyContinue
        $fallback = Invoke-Helper '-Check' @{ CLAUDEX_TEST_UPDATE_API_STATUS = $apiStatus }
        Assert-True ($fallback.ExitCode -eq 0 -and $fallback.Output.Contains('Claudex 1.3.2 is available')) "HTTP $apiStatus fallback: $($fallback.Output)"
        Assert-True ((Get-Requests) -contains 'https://github.com/BeamoTech/Claudex/releases/latest') "HTTP $apiStatus used the release redirect"
    }
    Remove-Item Env:CLAUDEX_TEST_UPDATE_API_STATUS -ErrorAction SilentlyContinue
    Reset-State
    [IO.File]::WriteAllText((Join-Path $fixture 'latest-redirect.txt'), "https://github.com/BeamoTech/Claudex/releases/tag/v1.4.0-rc.1`n", $utf8)
    $prereleaseRedirect = Invoke-Helper '-Check' @{ CLAUDEX_TEST_UPDATE_API_STATUS = '403' }
    Assert-True ($prereleaseRedirect.ExitCode -eq 1) 'a prerelease redirect tag is rejected'
    Write-Release 'v1.3.2'

    # 6. Offline: the foreground explains, the background is quiet and records.
    Reset-State
    $offline = Invoke-Helper '-Check' @{ CLAUDEX_TEST_UPDATE_OFFLINE = '1' }
    Assert-True ($offline.ExitCode -eq 1 -and $offline.Output.Contains('will retry later')) "offline check: $($offline.Output)"
    Reset-State
    $offlineBackground = Invoke-Helper '-Apply' @{ CLAUDEX_TEST_UPDATE_OFFLINE = '1'; CLAUDEX_UPDATE_BACKGROUND = '1' }
    Assert-True ($offlineBackground.ExitCode -eq 0 -and -not $offlineBackground.Output) "offline background apply: $($offlineBackground.Output)"
    Assert-True ((Get-StateValue 'consecutiveFailures') -eq '1' -and -not (Get-StateValue 'lastFailedVersion')) 'offline check is not recorded as a failed apply'

    # 7. Prereleases and older releases never install.
    Reset-State
    Write-Release 'v1.3.2' $true
    Assert-True ((Invoke-Helper '-Check').ExitCode -eq 1) 'a prerelease is rejected'
    Reset-State
    Write-Release 'v1.3.0'
    $older = Invoke-Helper '-Apply'
    Assert-True ($older.ExitCode -eq 0 -and $older.Output.Contains('Claudex 1.3.1 is newer than the latest stable release 1.3.0')) "older release: $($older.Output)"
    Assert-True ((Get-StateValue 'consecutiveFailures') -eq '0') 'an older release is not a failure'
    Write-Release 'v1.3.2'

    # 8. --status shows readable times and the last applied release.
    Reset-State
    Write-Json (Join-Path $update 'state.json') ([ordered]@{
        schemaVersion = 1; currentVersion = '1.3.1'; latestVersion = '1.3.2'; lastCheckAt = 1767225600; nextCheckAt = 1767229200
        consecutiveFailures = 1; lastError = 'checksum mismatch'; lastAppliedVersion = '1.3.1'; lastFailedVersion = '1.3.2'
    })
    $status = Invoke-Helper '-Status'
    Assert-True ($status.Output.Contains('Last checked: 2026-01-01T00:00:00Z')) "status time: $($status.Output)"
    Assert-True ($status.Output.Contains('Next check: 2026-01-01T01:00:00Z')) "status next check: $($status.Output)"
    Assert-True ($status.Output.Contains('Last applied: 1.3.1')) "status applied: $($status.Output)"
    Assert-True ($status.Output.Contains('Last update error (1.3.2): checksum mismatch')) "status error: $($status.Output)"

    # 9. A truncated download fails its checksum and changes nothing; the
    #    failed version is recorded.
    Reset-State
    $zip = New-ZipFixture '1.3.2' "exit 0`n"
    $bytes = [IO.File]::ReadAllBytes($zip)
    [IO.File]::WriteAllBytes($zip, $bytes[0..63])
    $truncated = Invoke-Helper '-Apply'
    Assert-True ($truncated.ExitCode -eq 1 -and $truncated.Output.Contains('checksum mismatch')) "truncated archive: $($truncated.Output)"
    Assert-True ((Get-StateValue 'lastFailedVersion') -eq '1.3.2') 'checksum failure records the failed version'
    Assert-True ((Get-Content -LiteralPath (Join-Path $config 'install.json') -Raw).Contains('"1.3.1"')) 'checksum failure keeps the receipt'

    # 10. The launcher announces an available release in notify mode, an
    #     applied release, and a failed apply, once each and only on a terminal.
    $launcherHome = Join-Path $temporary 'launcher-home'
    $launcherConfig = Join-Path $launcherHome '.config\claudex'
    $launcherUpdate = Join-Path $launcherConfig 'update\claudex'
    $launcherFake = Join-Path $temporary 'launcher-fake'
    [IO.Directory]::CreateDirectory($launcherUpdate) | Out-Null
    [IO.Directory]::CreateDirectory($launcherFake) | Out-Null
    [IO.File]::WriteAllText((Join-Path $launcherFake 'claude.cmd'), "@echo off`r`nif `"%1`"==`"--help`" (echo   --version& exit /b 0)`r`necho 2.9.0 (Claude Code)`r`n", $utf8)
    $launcherHelper = Join-Path $temporary 'launcher-helper.ps1'
    [IO.File]::WriteAllText($launcherHelper, "param([switch]`$Check, [switch]`$Apply, [switch]`$Background)`nexit 0`n", $utf8)
    Write-Json (Join-Path $launcherConfig 'install.json') ([ordered]@{ schema = 1; version = '1.3.1'; method = 'archive'; binDir = $launcherBin; repository = 'BeamoTech/Claudex' })
    function Invoke-Launcher([string] $Mode, [string] $Tty = '1') {
        $command = @"
`$env:USERPROFILE = '$launcherHome'
Remove-Item Env:CLAUDEX_CONFIG_DIR -ErrorAction SilentlyContinue
`$env:PATH = '$launcherFake;' + `$env:PATH
`$env:CLAUDEX_TEST_MODE = '1'
`$env:CLAUDEX_TEST_UPDATE_NOTICE = '$Tty'
`$env:CLAUDEX_SELF_UPDATE_HELPER = '$launcherHelper'
`$env:CLAUDEX_CLAUDE_AUTO_UPDATE = 'off'
`$env:CLAUDEX_AUTO_UPDATE = '$Mode'
& '$(Join-Path $root 'claudex.ps1')' --version 2>&1 | ForEach-Object { if (`$_ -is [Management.Automation.ErrorRecord]) { 'STDERR:' + [string] `$_ } }
"@
        $savedPreference = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $result = & $shell -NoLogo -NoProfile -ExecutionPolicy Bypass -Command $command 2>&1
            return (($result | ForEach-Object { [string] $_ }) -join "`n")
        } finally { $ErrorActionPreference = $savedPreference; $global:LASTEXITCODE = 0 }
    }
    $launcherStatePath = Join-Path $launcherUpdate 'state.json'
    Write-Json $launcherStatePath ([ordered]@{ schemaVersion = 1; currentVersion = '1.3.1'; latestVersion = '1.3.2'; lastCheckAt = 1767225600; nextCheckAt = 1767312000; consecutiveFailures = 0 })
    $notice = Invoke-Launcher 'notify'
    Assert-True ($notice.Contains('Claudex 1.3.2 is available (installed: 1.3.1). Run: claudex self-update --apply')) "notify mode notice: $notice"
    Assert-True (-not (Invoke-Launcher 'notify').Contains('is available')) 'notify mode repeats the same notice'
    Assert-True (-not (Invoke-Launcher 'notify' '0').Contains('claudex:')) 'notice printed without a terminal'
    Write-Json $launcherStatePath ([ordered]@{ schemaVersion = 1; currentVersion = '1.3.1'; latestVersion = '1.3.2'; lastCheckAt = 1767229200; nextCheckAt = 1767312000
        consecutiveFailures = 1; lastError = 'checksum mismatch for claudex-1.3.2-windows.zip'; lastFailedVersion = '1.3.2' })
    $notice = Invoke-Launcher 'on'
    Assert-True ($notice.Contains('Automatic update to Claudex 1.3.2 failed: checksum mismatch') -and $notice.Contains('claudex self-update --status')) "failed apply notice: $notice"
    Assert-True (-not (Invoke-Launcher 'on').Contains('failed')) 'failed apply notice repeats'
    # An announced failure must not hide a later available notice in notify mode.
    Write-Json $launcherStatePath ([ordered]@{ schemaVersion = 1; currentVersion = '1.3.1'; latestVersion = '1.3.2'; lastCheckAt = 1767232000; nextCheckAt = 1767312000
        consecutiveFailures = 0; lastFailedVersion = '1.3.2'; lastFailedError = 'checksum mismatch for claudex-1.3.2-windows.zip' })
    $shownNoticesPath = Join-Path $launcherUpdate 'notices-shown'
    foreach ($index in 1..25) { [IO.File]::AppendAllText($shownNoticesPath, "available:1.3.2:$index`n", $utf8) }
    $notice = Invoke-Launcher 'notify'
    Assert-True ($notice.Contains('Claudex 1.3.2 is available (installed: 1.3.1)')) "an announced failure hid the available release notice: $notice"
    $shownNotices = @([IO.File]::ReadAllLines($shownNoticesPath) | Where-Object { $_ })
    Assert-True ($shownNotices -contains 'failed:1.3.2') 'an announced failure was dropped from the shown notices'
    Assert-True (@($shownNotices | Where-Object { -not $_.StartsWith('failed:') }).Count -le 20) 'shown notices grew without a bound'
    foreach ($index in 1..25) { [IO.File]::AppendAllText($shownNoticesPath, "failed:0.0.$index`n", $utf8) }
    Write-Json $launcherStatePath ([ordered]@{ schemaVersion = 1; currentVersion = '1.3.1'; latestVersion = '1.3.2'; lastCheckAt = 1767355200; nextCheckAt = 1767441600; consecutiveFailures = 0 })
    $notice = Invoke-Launcher 'notify'
    Assert-True ($notice.Contains('is available') -and -not $notice.Contains('failed')) "notify mode did not announce only the release after failures were recorded: $notice"
    Assert-True (@([IO.File]::ReadAllLines($shownNoticesPath) | Where-Object { $_.StartsWith('failed:') }).Count -le 20) 'shown failures grew without a bound'
    # Only a release newer than the installed one is announced, as on Unix.
    Write-Json $launcherStatePath ([ordered]@{ schemaVersion = 1; currentVersion = '1.3.1'; latestVersion = '1.3.0'; lastCheckAt = 1767398400; nextCheckAt = 1767484800; consecutiveFailures = 0 })
    Assert-True (-not (Invoke-Launcher 'notify').Contains('is available')) 'an older available release was announced'
    Write-Json $launcherStatePath ([ordered]@{ schemaVersion = 1; currentVersion = '1.3.1'; latestVersion = '1.3.2'; lastCheckAt = 1767484800; nextCheckAt = 1767571200; consecutiveFailures = 0 })
    Assert-True ((Invoke-Launcher 'notify').Contains('Claudex 1.3.2 is available')) 'a newer available release was not announced'
    # A later check failure must not replace the reason a release failed, and a
    # failed release that is not newer than the installed one is never announced.
    Write-Json $launcherStatePath ([ordered]@{ schemaVersion = 1; currentVersion = '1.3.1'; latestVersion = '1.3.3'; lastCheckAt = 1767229800; nextCheckAt = 1767312000
        consecutiveFailures = 2; lastError = 'could not reach GitHub to check for a stable release'; lastFailedVersion = '1.3.3'
        lastFailedError = 'checksum mismatch for claudex-1.3.3-windows.zip' })
    $notice = Invoke-Launcher 'on'
    Assert-True ($notice.Contains('Automatic update to Claudex 1.3.3 failed: checksum mismatch for claudex-1.3.3-windows.zip') -and
        -not $notice.Contains('could not reach GitHub')) "failed apply notice used an unrelated error: $notice"
    Write-Json $launcherStatePath ([ordered]@{ schemaVersion = 1; currentVersion = '1.3.1'; latestVersion = '1.3.1'; lastCheckAt = 1767230400; nextCheckAt = 1767312000
        consecutiveFailures = 1; lastFailedVersion = '1.3.0'; lastFailedError = 'an older release failed' })
    Assert-True (-not (Invoke-Launcher 'on').Contains('failed')) 'a failed release older than the installed one was announced'
    Write-Json (Join-Path $launcherConfig 'install.json') ([ordered]@{ schema = 1; version = '1.3.2'; method = 'archive'; binDir = $launcherBin; repository = 'BeamoTech/Claudex' })
    Write-Json $launcherStatePath ([ordered]@{ schemaVersion = 1; currentVersion = '1.3.2'; latestVersion = '1.3.2'; lastCheckAt = 1767232800; nextCheckAt = 1767312000
        consecutiveFailures = 0; lastAppliedVersion = '1.3.2'; lastAppliedAt = 1767232800 })
    $notice = Invoke-Launcher 'on'
    Assert-True ($notice.Contains('Claudex was updated to 1.3.2')) "applied notice: $notice"
    Assert-True (-not (Invoke-Launcher 'on').Contains('updated to')) 'applied notice repeats'
    Assert-True (-not (Invoke-Launcher 'off').Contains('claudex:')) 'off mode prints an update notice'

    # 11. The command shims must keep their exact lines. A running cmd.exe
    #     reads the line after its PowerShell or Node call from the replaced
    #     file at the old byte offset, so a changed shim would run fragments of
    #     the new file in every session that is open during an update. Release
    #     archives always write these files with CRLF line endings.
    $pinnedShims = @{
        'claudex.cmd' = "@echo off`npowershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File `"%~dp0claudex.ps1`" %*`nexit /b %ERRORLEVEL%`n"
        'claudex-package.cmd' = "@echo off`nnode `"%~dp0bin\claudex-package.mjs`" %*`nexit /b %ERRORLEVEL%`n"
    }
    foreach ($shim in $pinnedShims.Keys) {
        $actual = [IO.File]::ReadAllText((Join-Path $root $shim)).Replace("`r`n", "`n")
        Assert-True ($actual -ceq $pinnedShims[$shim]) "$shim changed; see docs/development.md before changing a command shim"
    }

    # 12. GITHUB_TOKEN reaches only api.github.com, and release assets are
    #     downloaded through the public release URLs, not API asset URLs.
    Reset-State
    Write-Receipt '1.3.1' 'archive'
    $null = New-ZipFixture '1.3.2' "exit 3`n"
    Remove-Item -LiteralPath $requestLog -Force -ErrorAction SilentlyContinue
    [void] (Invoke-Helper '-Apply' @{ GITHUB_TOKEN = 'ghp_hardeningTOKEN0123456789' })
    $requests = Get-Requests
    Assert-True ($requests -contains 'authorized https://api.github.com/repos/BeamoTech/Claudex/releases/latest') "token was not sent to the API: $($requests -join ', ')"
    Assert-True (@($requests | Where-Object { $_.StartsWith('authorized ') }).Count -eq 1) "token was sent beyond the API: $($requests -join ', ')"
    Assert-True ($requests -contains 'https://github.com/BeamoTech/Claudex/releases/download/v1.3.2/claudex-1.3.2-windows.zip' -and
        $requests -contains 'https://github.com/BeamoTech/Claudex/releases/download/v1.3.2/SHA256SUMS') "assets were not downloaded from releases/download: $($requests -join ', ')"
    Assert-True (-not @($requests | Where-Object { $_.Contains('/assets/') })) "an API asset URL was used: $($requests -join ', ')"
    foreach ($unsafeToken in @('abc"def', 'abc\def', "abc`ndef")) {
        Reset-State
        Remove-Item -LiteralPath $requestLog -Force -ErrorAction SilentlyContinue
        $unsafe = Invoke-Helper '-Check' @{ GITHUB_TOKEN = $unsafeToken }
        Assert-True ($unsafe.ExitCode -eq 0 -and $unsafe.Output.Contains('GITHUB_TOKEN contains a quote, backslash or line break')) "unusable token: $($unsafe.Output)"
        Assert-True (-not @(Get-Requests | Where-Object { $_.StartsWith('authorized ') })) 'an unusable GITHUB_TOKEN was sent'
    }

    # 13. The failure backoff starts at one hour plus up to five minutes of
    #     jitter, as on Unix.
    Reset-State
    [void] (Invoke-Helper '-Check' @{ CLAUDEX_TEST_UPDATE_OFFLINE = '1' })
    $firstDelay = [long](Get-StateValue 'nextCheckAt') - [long](Get-StateValue 'lastCheckAt')
    Assert-True ($firstDelay -ge 3600 -and $firstDelay -le 3900) "first failure backoff is ${firstDelay}s"

    # 14. Switching from notify to on applies a release a notify check found at
    #     the next launch, and a shortened interval is honored.
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    Reset-State
    Write-Json (Join-Path $update 'state.json') ([ordered]@{ schemaVersion = 1; currentVersion = '1.3.1'; latestVersion = '1.3.2'
        lastCheckAt = $now; nextCheckAt = $now + 86400; consecutiveFailures = 0 })
    Remove-Item -LiteralPath $requestLog -Force -ErrorAction SilentlyContinue
    [void] (Invoke-Helper '-Check' @{ CLAUDEX_UPDATE_BACKGROUND = '1' })
    Assert-True (@(Get-Requests).Count -eq 0) 'a background check ran before its interval'
    [void] (Invoke-Helper '-Apply' @{ CLAUDEX_UPDATE_BACKGROUND = '1' })
    Assert-True ((Get-Requests) -contains 'https://api.github.com/repos/BeamoTech/Claudex/releases/latest') 'switching from notify to on waited for the next interval'
    Reset-State
    Write-Json (Join-Path $update 'state.json') ([ordered]@{ schemaVersion = 1; currentVersion = '1.3.1'; latestVersion = '1.3.1'
        lastCheckAt = $now - 4000; nextCheckAt = $now + 82400; consecutiveFailures = 0 })
    Remove-Item -LiteralPath $requestLog -Force -ErrorAction SilentlyContinue
    [void] (Invoke-Helper '-Check' @{ CLAUDEX_UPDATE_BACKGROUND = '1'; CLAUDEX_UPDATE_INTERVAL_SECONDS = '3600' })
    Assert-True (@(Get-Requests).Count -gt 0) 'a shortened CLAUDEX_UPDATE_INTERVAL_SECONDS was not honored'

    # 15. A tap or bucket that still fetches from the former BeamoINT owner is
    #     refused with the documented repair; a repaired one keeps working.
    $scoopRoot = Join-Path $temporary 'scoop'
    $legacyBucket = Join-Path $scoopRoot 'buckets\beamoint'
    [IO.Directory]::CreateDirectory($legacyBucket) | Out-Null
    [IO.Directory]::CreateDirectory((Join-Path $tapRoot 'beamoint-tap')) | Out-Null
    [IO.File]::WriteAllText((Join-Path $legacyBucket 'origin-url'), "https://github.com/BeamoINT/scoop-bucket`n", $utf8)
    Reset-State
    Write-Receipt '1.3.1' 'scoop'
    Remove-Item -LiteralPath $scoopLog -Force -ErrorAction SilentlyContinue
    $legacy = Invoke-Helper '-Apply' @{ SCOOP = $scoopRoot }
    Assert-True ($legacy.ExitCode -eq 1 -and $legacy.Output.Contains("remote set-url origin https://github.com/BeamoTech/scoop-bucket")) "BeamoINT bucket: $($legacy.Output)"
    Assert-True (-not (Test-Path -LiteralPath $scoopLog)) 'scoop update ran with a BeamoINT bucket'
    Assert-True ((Get-StateValue 'lastFailedError').Contains('former BeamoINT owner')) 'a BeamoINT bucket failure was not recorded'
    [IO.File]::WriteAllText((Join-Path $legacyBucket 'origin-url'), "https://github.com/BeamoTech/scoop-bucket`n", $utf8)
    Reset-State
    [void] (Invoke-Helper '-Apply' @{ SCOOP = $scoopRoot })
    Assert-True (Test-Path -LiteralPath $scoopLog) 'a repaired Scoop bucket was not updated'
    [IO.File]::WriteAllText((Join-Path $tapRoot 'beamoint-tap\origin-url'), "https://github.com/BeamoINT/homebrew-tap`n", $utf8)
    Reset-State
    Write-Receipt '1.3.1' 'homebrew'
    Remove-Item -LiteralPath $brewLog -Force -ErrorAction SilentlyContinue
    $legacyTap = Invoke-Helper '-Apply' @{ FAKE_BREW_TAPS = 'homebrew/core beamoint/tap' }
    Assert-True ($legacyTap.ExitCode -eq 1 -and $legacyTap.Output.Contains('brew tap --custom-remote beamoint/tap https://github.com/BeamoTech/homebrew-tap')) "BeamoINT tap: $($legacyTap.Output)"
    Assert-True (-not (Test-Path -LiteralPath $brewLog)) 'brew upgrade ran through a BeamoINT tap'

    # 16. A package manager that has not published the release yet leaves it
    #     pending: no failure, and no retry before the interval.
    Reset-State
    Write-Receipt '1.3.1' 'scoop'
    $lag = Invoke-Helper '-Apply' @{ SCOOP = $scoopRoot; FAKE_SCOOP_EXIT = '0'; FAKE_PACKAGE_VERSION = '1.3.1' }
    Assert-True ($lag.ExitCode -eq 0 -and $lag.Output.Contains('Scoop does not offer Claudex 1.3.2 yet')) "package manager lag: $($lag.Output)"
    Assert-True (-not (Get-StateValue 'lastFailedVersion') -and (Get-StateValue 'consecutiveFailures') -eq '0' -and
        (Get-StateValue 'pendingVersion') -eq '1.3.2') "package manager lag was recorded as a failure: $((Get-State) | ConvertTo-Json -Compress)"
    Assert-True ((Invoke-Helper '-Status').Output.Contains('Waiting for the package manager to offer: 1.3.2')) 'status does not show the pending release'
    Remove-Item -LiteralPath $requestLog -Force -ErrorAction SilentlyContinue
    [void] (Invoke-Helper '-Apply' @{ SCOOP = $scoopRoot; FAKE_SCOOP_EXIT = '0'; FAKE_PACKAGE_VERSION = '1.3.1'; CLAUDEX_UPDATE_BACKGROUND = '1' })
    Assert-True (@(Get-Requests).Count -eq 0) 'a pending release was retried before the interval'
    Reset-State
    $badWrapper = Invoke-Helper '-Apply' @{ SCOOP = $scoopRoot; FAKE_SCOOP_EXIT = '0'; FAKE_PACKAGE_VERSION = 'unknown' }
    Assert-True ($badWrapper.ExitCode -eq 1 -and (Get-StateValue 'lastFailedVersion') -eq '1.3.2') "a failing package wrapper was treated as lag: $($badWrapper.Output)"
    Write-Receipt '1.3.1' 'archive'

    # 17. The PowerShell package entry point passes every argument to Node
    #     exactly, with no cmd.exe expansion or command injection, and returns
    #     its exit code: in Windows PowerShell, in PowerShell 7, and in
    #     PowerShell 7 with Legacy argument passing. Node's stdout reaches the
    #     caller's pipeline, so `$x = claudex ...` captures it; its stderr does
    #     not stop a caller that redirects it with Stop preferences; Node runs
    #     in the caller's current location; pipeline input reaches Node's
    #     stdin; and no command line variable outlives the call.
    $packageRoot = Join-Path $temporary 'package-entry'
    $entryWorkDirectory = Join-Path $temporary 'package-entry-work'
    [IO.Directory]::CreateDirectory((Join-Path $packageRoot 'bin')) | Out-Null
    [IO.Directory]::CreateDirectory($entryWorkDirectory) | Out-Null
    Copy-Item -LiteralPath (Join-Path $root 'bin\claudex-package.ps1') -Destination (Join-Path $packageRoot 'bin\claudex-package.ps1')
    [IO.File]::WriteAllText((Join-Path $packageRoot 'bin\claudex-package.mjs'), (@(
        "import { readFileSync, writeFileSync } from 'node:fs';",
        "const stdin = process.env.CLAUDEX_TEST_READ_STDIN ? readFileSync(0, 'utf8') : null;",
        "writeFileSync(process.env.CLAUDEX_TEST_ARGV_FILE, JSON.stringify({ argv: process.argv.slice(2), cwd: process.cwd(), stdin }));",
        "process.stderr.write('warning line\n');",
        "process.stdout.write('line one\nline two\n');",
        'process.exit(7);') -join "`n") + "`n", $utf8)
    $nonAscii = "na$([char]0x00EF)ve $([char]0x65E5)$([char]0x672C) caf$([char]0x00E9)"
    $expectedArguments = @('100%OS%', '%PATH%', 'a & echo injected & b', '" & echo injected & "', 'say "hi" now', 'with space',
        'trailing\', 'C:\dir with space\', '', 'pipe | and <redirect>', '^caret', $nonAscii, '--flag=x y', '-Login',
        '%CLAUDEX_PACKAGE_COMMAND_LINE%')
    $argumentFile = Join-Path $temporary 'package-entry-arguments.json'
    [IO.File]::WriteAllText($argumentFile, (ConvertTo-Json -InputObject $expectedArguments -Compress), $utf8)
    $driver = Join-Path $temporary 'package-entry-driver.ps1'
    # Windows PowerShell reads a script without a byte order mark as ANSI.
    [IO.File]::WriteAllText($driver, (@(
        '$ErrorActionPreference = ''Stop''',
        '$PSNativeCommandUseErrorActionPreference = $true',
        'if ($env:CLAUDEX_TEST_LEGACY) { $PSNativeCommandArgumentPassing = ''Legacy'' }',
        "`$testArguments = [string[]] ([IO.File]::ReadAllText('$argumentFile', [Text.Encoding]::UTF8) | ConvertFrom-Json)",
        "Set-Location -LiteralPath '$entryWorkDirectory'",
        "`$entry = '$(Join-Path $packageRoot 'bin\claudex-package.ps1')'",
        'if ($env:CLAUDEX_TEST_PIPE) {',
        '    $env:CLAUDEX_TEST_READ_STDIN = ''1''',
        '    $captured = ''piped one'', ''piped two'' | & $entry @testArguments 2>$null',
        '} else {',
        '    $captured = & $entry @testArguments 2>$null',
        '}',
        '$code = $LASTEXITCODE',
        '$left = @(Get-ChildItem Env: | Where-Object { $_.Name -like ''CLAUDEX_PACKAGE_COMMAND_LINE*'' }).Count',
        '[IO.File]::WriteAllText($env:CLAUDEX_TEST_CAPTURE_FILE, ((@($captured) -join ''|'') + ''#'' + $left))',
        'exit $code') -join "`r`n") + "`r`n", (New-Object Text.UTF8Encoding($true)))
    $windowsPowerShell = Get-Command powershell.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $powerShell7 = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $entryRuns = @()
    foreach ($pipe in @('', '1')) {
        $suffix = if ($pipe) { ' piped' } else { '' }
        if ($windowsPowerShell) { $entryRuns += @{ Label = "powershell.exe$suffix"; Shell = $windowsPowerShell.Source; Legacy = ''; Pipe = $pipe } }
        if ($powerShell7) {
            $entryRuns += @{ Label = "pwsh$suffix"; Shell = $powerShell7.Source; Legacy = ''; Pipe = $pipe }
            $entryRuns += @{ Label = "pwsh Legacy$suffix"; Shell = $powerShell7.Source; Legacy = '1'; Pipe = $pipe }
        }
    }
    foreach ($entryRun in $entryRuns) {
        $label = $entryRun.Label
        $observedFile = Join-Path $temporary "package-entry-$($label -replace ' ', '-').json"
        $capturedFile = Join-Path $temporary "package-entry-$($label -replace ' ', '-').captured"
        $env:CLAUDEX_TEST_ARGV_FILE = $observedFile
        $env:CLAUDEX_TEST_CAPTURE_FILE = $capturedFile
        $env:CLAUDEX_TEST_LEGACY = $entryRun.Legacy
        $env:CLAUDEX_TEST_PIPE = $entryRun.Pipe
        # Stderr that escapes the driver is a finding for the assertions
        # below, not an error that stops this suite.
        $savedPreference = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $null = & $entryRun.Shell -NoLogo -NoProfile -ExecutionPolicy Bypass -File $driver 2>&1
            $entryExit = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $savedPreference
            foreach ($name in @('CLAUDEX_TEST_ARGV_FILE', 'CLAUDEX_TEST_CAPTURE_FILE', 'CLAUDEX_TEST_LEGACY', 'CLAUDEX_TEST_PIPE')) {
                Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue
            }
            $global:LASTEXITCODE = 0
        }
        $captured = if (Test-Path -LiteralPath $capturedFile) { [IO.File]::ReadAllText($capturedFile) } else { 'none' }
        Assert-True ($captured -ceq 'line one|line two#0') "$label package entry output did not reach the caller's pipeline, or a command line variable remained: $captured"
        Assert-True ($entryExit -eq 7) "$label package entry exit code was $entryExit"
        $observed = if (Test-Path -LiteralPath $observedFile) { [IO.File]::ReadAllText($observedFile, [Text.Encoding]::UTF8) | ConvertFrom-Json } else { $null }
        $observedArguments = if ($observed) { [string[]] @($observed.argv) } else { [string[]] @() }
        $same = $observedArguments.Count -eq $expectedArguments.Count
        for ($index = 0; $same -and $index -lt $expectedArguments.Count; $index++) { $same = [string]$observedArguments[$index] -ceq $expectedArguments[$index] }
        Assert-True $same "$label package entry changed arguments: $(if (Test-Path -LiteralPath $observedFile) { [IO.File]::ReadAllText($observedFile) } else { 'none' })"
        $observedDirectory = if ($observed) { ([string] $observed.cwd).TrimEnd('\') } else { '' }
        Assert-True ($observedDirectory -ieq $entryWorkDirectory.TrimEnd('\')) "$label package entry did not start Node in the current location: $observedDirectory"
        if ($entryRun.Pipe) {
            $stdinLines = if ($observed -and $null -ne $observed.stdin) { @(([string] $observed.stdin) -split '\r?\n' | Where-Object { $_ }) } else { @() }
            Assert-True (($stdinLines -join '|') -ceq 'piped one|piped two') "$label package entry did not pass pipeline input to Node: $($stdinLines -join '|')"
        }
    }

    # Node removes the prepared command line variables before it starts
    # Claude Code, Codex or the compatibility service.
    $packageEntrySource = [IO.File]::ReadAllText((Join-Path $root 'bin\claudex-package.mjs'))
    Assert-True ($packageEntrySource.Contains("startsWith('CLAUDEX_PACKAGE_COMMAND_LINE')) delete process.env[name];")) 'the package entry leaves its command line in the environment'

    if ($script:failures -gt 0) { throw "$($script:failures) failing case(s)" }
    [Console]::WriteLine('self-update hardening regressions passed')
} finally {
    if ($null -ne $script:holder -and -not $script:holder.HasExited) { try { $script:holder.Kill() } catch { } }
    foreach ($name in $savedEnvironment.Keys) { [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name], 'Process') }
    foreach ($name in @('CLAUDEX_TEST_UPDATE_LOCK_ATTEMPTS', 'CLAUDEX_TEST_UPDATE_API_STATUS', 'CLAUDEX_TEST_UPDATE_OFFLINE',
            'CLAUDEX_TEST_UPDATE_LOCK_AFTER_PUBLISH_READY', 'CLAUDEX_TEST_UPDATE_LOCK_AFTER_PUBLISH_CONTINUE')) {
        Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue
    }
    for ($attempt = 0; $attempt -lt 50 -and (Test-Path -LiteralPath $temporary); $attempt++) {
        try { Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction Stop } catch { Start-Sleep -Milliseconds 100 }
    }
}
