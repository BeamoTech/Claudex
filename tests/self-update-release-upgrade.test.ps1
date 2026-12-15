#Requires -Version 5.1
# End to end archive update on Windows: install Claudex with the real
# installer, build a newer release zip with the real archive writer, and apply
# it with the installed updater while a claudex.cmd session is still running.
# Nothing here touches the network or the real user PATH.
#
# CLAUDEX_TEST_OLD_RELEASE_ROOT may name an extracted older release (for
# example `git archive v1.6.4`); its updater and launchers then perform the
# update, which checks that already published releases can update.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    Write-Output 'Windows release upgrade test skipped on non-Windows host'
    return
}

$root = Split-Path $PSScriptRoot -Parent
$oldRoot = if ($env:CLAUDEX_TEST_OLD_RELEASE_ROOT) { $env:CLAUDEX_TEST_OLD_RELEASE_ROOT } else { $root }
$temporary = Join-Path ([IO.Path]::GetTempPath()) ('claudex-release-upgrade-' + [guid]::NewGuid().ToString('N'))
$home_ = Join-Path $temporary 'home'
$config = Join-Path $home_ '.config\claudex'
$binDir = Join-Path $home_ '.local\bin'
$fakeBin = Join-Path $temporary 'bin'
$fixture = Join-Path $temporary 'fixture'
$utf8 = New-Object Text.UTF8Encoding($false)
$shell = (Get-Process -Id $PID).Path
$environmentKey = "Software\ClaudexTest\Environment-$([guid]::NewGuid().ToString('N'))"
$probe = $null

function Assert-True([bool] $Condition, [string] $Message) {
    if (-not $Condition) { throw "release upgrade: $Message" }
}

function Invoke-PowerShellFile([string] $Path, [string[]] $Arguments = @()) {
    $savedPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = & $shell -NoLogo -NoProfile -ExecutionPolicy Bypass -File $Path @Arguments 2>&1
        return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = (($output | ForEach-Object { [string] $_ }) -join "`n") }
    } finally { $ErrorActionPreference = $savedPreference; $global:LASTEXITCODE = 0 }
}

$savedEnvironment = @{}
$environmentNames = @('USERPROFILE', 'PATH', 'CLAUDEX_CONFIG_DIR', 'CLAUDEX_BIN_DIR', 'CLAUDEX_INSTALL_METHOD', 'CLAUDEX_SKIP_DEPENDENCY_INSTALL',
    'CLAUDEX_SKIP_SERVICE_START', 'CLAUDEX_SKIP_CLAUDE_UPDATE', 'CLAUDEX_PROXY_TOKEN', 'CLAUDEX_TEST_USER_ENVIRONMENT_KEY',
    'CLAUDEX_TEST_MODE', 'CLAUDEX_TEST_UPDATE_FIXTURE_DIR', 'CLAUDEX_TEST_UPDATE_NOTICE', 'CLAUDEX_SELF_UPDATE_HELPER',
    'CLAUDEX_CLAUDE_AUTO_UPDATE', 'CLAUDEX_SKIP_AUTO_UPDATE', 'CLAUDEX_UPDATE_BACKGROUND', 'PROBE_READY', 'PROBE_RELEASE')
foreach ($name in $environmentNames) { $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process') }
try {
    foreach ($directory in @($home_, $fakeBin, $fixture)) { [IO.Directory]::CreateDirectory($directory) | Out-Null }
    $seededKey = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($environmentKey)
    try { $seededKey.SetValue('Path', '%USERPROFILE%\claudex-existing-tool', [Microsoft.Win32.RegistryValueKind]::ExpandString) }
    finally { $seededKey.Dispose() }
    [IO.File]::WriteAllText((Join-Path $fakeBin 'claude.cmd'), @'
@echo off
if "%~1"=="--help" (
  echo Usage: claude [options]
  echo   --version
  exit /b 0
)
if "%~1"=="--version" (
  echo 2.9.0 ^(Claude Code^)
  exit /b 0
)
if "%~1"=="mcp" goto mcp
exit /b 0
:mcp
if "%PROBE_READY%"=="" goto mcp_done
echo mcp>>"%PROBE_READY%.calls"
type nul > "%PROBE_READY%"
powershell.exe -NoLogo -NoProfile -Command "for ($i = 0; $i -lt 1500 -and -not (Test-Path -LiteralPath $env:PROBE_RELEASE); $i++) { Start-Sleep -Milliseconds 20 }"
:mcp_done
echo No MCP servers configured.
exit /b 7
'@.Replace("`r`n", "`n").Replace("`n", "`r`n"), $utf8)
    [IO.File]::WriteAllText((Join-Path $fakeBin 'codex.cmd'), "@echo off`r`nexit /b 1`r`n", $utf8)
    [IO.File]::WriteAllText((Join-Path $fakeBin 'cli-proxy-api.cmd'), "@echo off`r`necho CLIProxyAPI Version: 0.0.0`r`nexit /b 0`r`n", $utf8)

    $env:USERPROFILE = $home_
    $env:PATH = "$fakeBin;$env:PATH"
    $env:CLAUDEX_CONFIG_DIR = $config
    $env:CLAUDEX_BIN_DIR = $binDir
    $env:CLAUDEX_INSTALL_METHOD = 'archive'
    $env:CLAUDEX_SKIP_DEPENDENCY_INSTALL = '1'
    $env:CLAUDEX_SKIP_SERVICE_START = '1'
    $env:CLAUDEX_SKIP_CLAUDE_UPDATE = '1'
    $env:CLAUDEX_PROXY_TOKEN = 'release-upgrade-token'
    $env:CLAUDEX_TEST_USER_ENVIRONMENT_KEY = $environmentKey

    # 1. Install the current tree with the real installer.
    $install = Invoke-PowerShellFile (Join-Path $root 'install.ps1')
    Assert-True ($install.ExitCode -eq 0) "initial install failed: $($install.Output)"
    Assert-True ((Test-Path -LiteralPath (Join-Path $binDir 'claudex.cmd')) -and (Test-Path -LiteralPath (Join-Path $config 'self-update.ps1'))) 'initial install is incomplete'
    foreach ($name in @('CLAUDEX_INSTALL_METHOD', 'CLAUDEX_BIN_DIR')) { Remove-Item -LiteralPath "Env:$name" }

    # 2. Give the install a receipt from before the move to BeamoTech, and
    #    optionally replace the updater and launchers with an older release's.
    #    Updaters from that time reject a receipt naming any other repository
    #    after they run the new installer.
    $oldVersion = [string] (Get-Content -LiteralPath (Join-Path $oldRoot 'package.json') -Raw | ConvertFrom-Json).version
    $oldRepository = 'BeamoINT/Claudex'
    if ($oldRoot -ne $root) {
        $oldUpdater = Get-Content -LiteralPath (Join-Path $oldRoot 'self-update.ps1') -Raw
        $oldRepository = [regex]::Match($oldUpdater, "(?m)^\`$script:Repository = '([^']+)'").Groups[1].Value
        Copy-Item -LiteralPath (Join-Path $oldRoot 'self-update.ps1') -Destination (Join-Path $config 'self-update.ps1') -Force
        Copy-Item -LiteralPath (Join-Path $oldRoot 'claudex.ps1') -Destination (Join-Path $binDir 'claudex.ps1') -Force
        Copy-Item -LiteralPath (Join-Path $oldRoot 'claudex.cmd') -Destination (Join-Path $binDir 'claudex.cmd') -Force
    }
    $receipt = Get-Content -LiteralPath (Join-Path $config 'install.json') -Raw | ConvertFrom-Json
    $receipt.version = $oldVersion
    $receipt.repository = $oldRepository
    [IO.File]::WriteAllText((Join-Path $config 'install.json'), (($receipt | ConvertTo-Json -Compress) + "`n"), $utf8)

    # 3. Build a newer release zip from this tree, with a changed launcher.
    $currentVersion = [string] (Get-Content -LiteralPath (Join-Path $root 'package.json') -Raw | ConvertFrom-Json).version
    $parts = $currentVersion.Split('.')
    $newVersion = "$($parts[0]).$($parts[1]).$([int]$parts[2] + 1)"
    $stage = Join-Path $temporary "stage\claudex-$newVersion"
    $buildScript = Get-Content -LiteralPath (Join-Path $root 'scripts\build-release.sh') -Raw
    $fileBlock = [regex]::Match($buildScript, '(?s)\nfiles=\((.*?)\n\)').Groups[1].Value
    $releaseFiles = @($fileBlock -split '\s+' | Where-Object { $_ })
    Assert-True ($releaseFiles.Count -gt 20) 'release file list was not found in build-release.sh'
    foreach ($file in $releaseFiles) {
        $destination = Join-Path $stage $file
        [IO.Directory]::CreateDirectory((Split-Path $destination -Parent)) | Out-Null
        Copy-Item -LiteralPath (Join-Path $root $file) -Destination $destination
    }
    $manifest = Get-Content -LiteralPath (Join-Path $stage 'package.json') -Raw | ConvertFrom-Json
    $manifest.version = $newVersion
    [IO.File]::WriteAllText((Join-Path $stage 'package.json'), (($manifest | ConvertTo-Json -Depth 20) + "`n"), $utf8)
    $launcherSource = [IO.File]::ReadAllText((Join-Path $stage 'claudex.ps1'))
    [IO.File]::WriteAllText((Join-Path $stage 'claudex.ps1'), "# Release upgrade fixture: this launcher differs from the running one.`n" + $launcherSource, $utf8)
    $zipName = "claudex-$newVersion-windows.zip"
    & node (Join-Path $root 'scripts\create-release-archives.mjs') $stage (Join-Path $fixture "claudex-$newVersion.tar.gz") (Join-Path $fixture $zipName)
    Assert-True ($LASTEXITCODE -eq 0) 'release archives were built'
    $digest = (Get-FileHash -LiteralPath (Join-Path $fixture $zipName) -Algorithm SHA256).Hash.ToLowerInvariant()
    [IO.File]::WriteAllText((Join-Path $fixture 'SHA256SUMS'), "$digest  $zipName`n", $utf8)
    $release = [ordered]@{
        tag_name = "v$newVersion"; draft = $false; prerelease = $false; published_at = '2026-12-14T00:00:00Z'
        assets = @(
            [ordered]@{ name = $zipName; url = "https://api.github.com/repos/BeamoTech/Claudex/releases/assets/1" },
            [ordered]@{ name = 'SHA256SUMS'; url = 'https://api.github.com/repos/BeamoTech/Claudex/releases/assets/2' }
        )
    }
    [IO.File]::WriteAllText((Join-Path $fixture 'latest.json'), (($release | ConvertTo-Json -Depth 10) + "`n"), $utf8)
    # The fixture transport serves files by URL leaf name.
    Copy-Item -LiteralPath (Join-Path $fixture $zipName) -Destination (Join-Path $fixture '1')
    Copy-Item -LiteralPath (Join-Path $fixture 'SHA256SUMS') -Destination (Join-Path $fixture '2')

    # 4. Start a session through claudex.cmd and keep it running while the
    #    update replaces the launchers underneath it.
    $env:CLAUDEX_SKIP_AUTO_UPDATE = '1'
    $env:PROBE_READY = Join-Path $temporary 'probe-ready'
    $env:PROBE_RELEASE = Join-Path $temporary 'probe-release'
    $probeOut = Join-Path $temporary 'probe.out'
    $probeErr = Join-Path $temporary 'probe.err'
    $probe = Start-Process -FilePath $env:ComSpec -ArgumentList @('/d', '/c', ('"' + (Join-Path $binDir 'claudex.cmd') + '" mcp list')) `
        -RedirectStandardOutput $probeOut -RedirectStandardError $probeErr -PassThru -WindowStyle Hidden
    # Windows PowerShell 5.1 reports no exit code unless the handle is opened early.
    $null = $probe.Handle
    for ($attempt = 0; $attempt -lt 1500 -and -not (Test-Path -LiteralPath $env:PROBE_READY); $attempt++) { Start-Sleep -Milliseconds 20 }
    Assert-True (Test-Path -LiteralPath $env:PROBE_READY) "running launcher probe did not start: $(if (Test-Path $probeErr) { Get-Content $probeErr -Raw })"
    Remove-Item Env:CLAUDEX_SKIP_AUTO_UPDATE, Env:PROBE_READY, Env:PROBE_RELEASE

    # 5. Apply the update with the installed updater.
    $env:CLAUDEX_TEST_MODE = '1'
    $env:CLAUDEX_TEST_UPDATE_FIXTURE_DIR = $fixture
    $apply = Invoke-PowerShellFile (Join-Path $config 'self-update.ps1') @('-Apply')
    Assert-True ($apply.ExitCode -eq 0) "update failed: $($apply.Output)"
    Assert-True ($apply.Output.Contains("Updated Claudex to $newVersion")) "update success was not reported: $($apply.Output)"
    $receipt = Get-Content -LiteralPath (Join-Path $config 'install.json') -Raw | ConvertFrom-Json
    Assert-True ($receipt.version -eq $newVersion -and $receipt.method -eq 'archive' -and $receipt.repository -ceq $oldRepository) 'receipt names the new release with its original repository spelling'
    foreach ($pair in @(@((Join-Path $binDir 'claudex.ps1'), 'claudex.ps1'), @((Join-Path $binDir 'claudex.cmd'), 'claudex.cmd'), @((Join-Path $config 'self-update.ps1'), 'self-update.ps1'))) {
        $installedHash = (Get-FileHash -LiteralPath $pair[0] -Algorithm SHA256).Hash
        $stagedHash = (Get-FileHash -LiteralPath (Join-Path $stage $pair[1]) -Algorithm SHA256).Hash
        Assert-True ($installedHash -eq $stagedHash) "$($pair[1]) was not replaced by the new release"
    }

    [IO.File]::WriteAllText((Join-Path $temporary 'probe-release'), "release`n", $utf8)
    Assert-True ($probe.WaitForExit(60000)) 'running launcher exits after the update'
    $probe.WaitForExit()
    Assert-True ($probe.ExitCode -eq 7) "running launcher kept the Claude exit code: $($probe.ExitCode) $(Get-Content $probeErr -Raw)"
    Assert-True ((Get-Content -LiteralPath $probeOut -Raw).Contains('No MCP servers configured.')) 'running launcher kept its output'
    $probeErrors = [string] (Get-Content -LiteralPath $probeErr -Raw)
    Assert-True (-not ($probeErrors -match 'is not recognized|was unexpected|syntax')) "running launcher read bytes from the new release: $probeErrors"
    Assert-True (@(Get-Content -LiteralPath (Join-Path $temporary 'probe-ready.calls')).Count -eq 1) 'running launcher started Claude exactly once'

    # 6. The updated install reports and announces the new release, and a
    #    repeat apply finds nothing newer.
    $status = Invoke-PowerShellFile (Join-Path $config 'self-update.ps1') @('-Status')
    Assert-True ($status.Output.Contains("Installed version: $newVersion") -and $status.Output.Contains("Last applied: $newVersion")) "status after update: $($status.Output)"
    $noopHelper = Join-Path $temporary 'noop-helper.ps1'
    [IO.File]::WriteAllText($noopHelper, "param([switch]`$Check, [switch]`$Apply, [switch]`$Background)`nexit 0`n", $utf8)
    $env:CLAUDEX_TEST_UPDATE_NOTICE = '1'
    $env:CLAUDEX_SELF_UPDATE_HELPER = $noopHelper
    $env:CLAUDEX_CLAUDE_AUTO_UPDATE = 'off'
    $notice = Invoke-PowerShellFile (Join-Path $binDir 'claudex.ps1') @('--version')
    Assert-True ($notice.Output.Contains("Claudex was updated to $newVersion.")) "updated launcher notice: $($notice.Output)"
    foreach ($name in @('CLAUDEX_TEST_UPDATE_NOTICE', 'CLAUDEX_SELF_UPDATE_HELPER', 'CLAUDEX_CLAUDE_AUTO_UPDATE')) { Remove-Item -LiteralPath "Env:$name" }
    $again = Invoke-PowerShellFile (Join-Path $config 'self-update.ps1') @('-Apply')
    Assert-True ($again.ExitCode -eq 0 -and $again.Output.Contains("Claudex $newVersion is up to date.")) "repeat apply: $($again.Output)"
    $leftovers = @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Filter 'claudex-update-*' -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTimeUtc -gt [DateTime]::UtcNow.AddMinutes(-2) -and (Test-Path -LiteralPath (Join-Path $_.FullName "stage\claudex-$newVersion")) })
    Assert-True ($leftovers.Count -eq 0) 'update left its staging directory'

    [Console]::WriteLine("release upgrade from $oldVersion to $newVersion passed")
} finally {
    if ($null -ne $probe -and -not $probe.HasExited) { try { $probe.Kill() } catch { } }
    foreach ($name in $savedEnvironment.Keys) { [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name], 'Process') }
    try { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($environmentKey, $false) } catch { }
    for ($attempt = 0; $attempt -lt 50 -and (Test-Path -LiteralPath $temporary); $attempt++) {
        try { Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction Stop } catch { Start-Sleep -Milliseconds 100 }
    }
}
