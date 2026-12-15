$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

# Ensure-Proxy regressions that need direct control over proxy health and the
# startup locks. The function is extracted from claudex.ps1 and run against
# stubs, so no proxy, Codex login, or network access is involved.

$root = Split-Path -Parent $PSScriptRoot
$launcherPath = Join-Path $root 'claudex.ps1'

function Assert-ProxyRecoveryTest([bool] $Condition, [string] $Message) {
    if (-not $Condition) { throw "assertion failed: $Message" }
}

function Get-LauncherFunctionText([string] $Name) {
    $tokens = $null
    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($launcherPath, [ref] $tokens, [ref] $errors)
    Assert-ProxyRecoveryTest ($errors.Count -eq 0) 'claudex.ps1 parses without errors'
    $found = @($ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name
    }, $true))
    Assert-ProxyRecoveryTest ($found.Count -eq 1) "claudex.ps1 defines $Name exactly once"
    return $found[0].Extent.Text
}

$temporary = Join-Path ([IO.Path]::GetTempPath()) ('claudex-proxy-recovery-' + [guid]::NewGuid().ToString('N'))
$mutexName = 'Local\ClaudexProxyRecoveryTest.' + [guid]::NewGuid().ToString('N')
$savedTestMode = [Environment]::GetEnvironmentVariable('CLAUDEX_TEST_MODE', 'Process')
$savedSkipAuthSync = [Environment]::GetEnvironmentVariable('CLAUDEX_TEST_SKIP_AUTH_SYNC', 'Process')
try {
    [IO.Directory]::CreateDirectory($temporary) | Out-Null
    $helper = Join-Path $temporary 'codex-session.ps1'
    [IO.File]::WriteAllText($helper, "exit 0`n")
    $env:CLAUDEX_TEST_MODE = '1'
    $env:CLAUDEX_TEST_SKIP_AUTH_SYNC = '1'

    $stubs = @'
param($ConfigDirectory, $Helper, $MutexName)
$configDir = $ConfigDirectory
$codexSessionHelper = $Helper
$model = 'gpt-6.3-astra'
$script:lastProxyModelIds = @()
$script:healthSequence = @()
$script:lockAttempts = 0
function Get-ProxyEndpointPolicy { [pscustomobject]@{ IsLoopback = $true } }
function Write-ProxyWatcherTestTrace([string] $Message) { }
function Write-ProxyRecoveryDiagnostic([string] $Message) { }
function Get-ProxyStartupMutexName { $MutexName }
function Get-ProxyHealth([int] $TimeoutMilliseconds) {
    $script:lastProxyModelIds = @('gpt-6.1-terra')
    $next = $script:healthSequence[0]
    if ($script:healthSequence.Count -gt 1) { $script:healthSequence = @($script:healthSequence[1..($script:healthSequence.Count - 1)]) }
    return $next
}
function Test-ProxyReady([int] $TimeoutMilliseconds) { $script:lastProxyModelIds = @('gpt-6.1-terra'); return $true }
function Acquire-OwnedLock { $script:lockAttempts++; return '' }
function Release-OwnedLock { throw 'no filesystem lock was acquired' }
'@
    $definitions = $stubs + "`n" + (Get-LauncherFunctionText 'Assert-ProxyModelAvailable') + "`n" +
        (Get-LauncherFunctionText 'Ensure-Proxy') + "`nExport-ModuleMember -Function Ensure-Proxy"
    $module = New-Module -Name ('ClaudexProxyRecoveryTest' + [guid]::NewGuid().ToString('N')) `
        -ScriptBlock ([scriptblock]::Create($definitions)) -ArgumentList $temporary, $helper, $mutexName

    # Recovery callers (the watcher and --doctor) pass no models. A healthy
    # proxy that does not advertise CLAUDEX_MODEL is still a recovered proxy.
    & $module { $script:healthSequence = @('healthy') }
    $defaultRecoveryError = $null
    try { & $module { Ensure-Proxy } } catch { $defaultRecoveryError = $_.Exception.Message }
    Assert-ProxyRecoveryTest ($null -eq $defaultRecoveryError) "proxy recovery without explicit models does not require CLAUDEX_MODEL: $defaultRecoveryError"

    # An explicit launch model is still enforced.
    & $module { $script:healthSequence = @('healthy') }
    $launchError = $null
    try { & $module { Ensure-Proxy @('gpt-6.3-astra') } } catch { $launchError = $_.Exception.Message }
    Assert-ProxyRecoveryTest ($null -ne $launchError -and $launchError.Contains('does not advertise any requested model route')) 'launch recovery still rejects an unadvertised selected model'

    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        # The startup mutex is acquired, the filesystem lock stays busy, and the
        # proxy then becomes ready without the requested model. The failure must
        # release the mutex, or a long lived watcher blocks every other session.
        & $module { $script:healthSequence = @('unhealthy'); $script:lockAttempts = 0 }
        $lockedError = $null
        try { & $module { Ensure-Proxy @('gpt-6.3-astra') } } catch { $lockedError = $_.Exception.Message }
        Assert-ProxyRecoveryTest ($null -ne $lockedError -and $lockedError.Contains('does not advertise any requested model route')) "busy startup lock path reports the unadvertised model: $lockedError"
        Assert-ProxyRecoveryTest ((& $module { $script:lockAttempts }) -ge 1) 'regression reached the filesystem startup lock wait'
        $shellPath = (Get-Process -Id $PID).Path
        $probe = "`$m = New-Object Threading.Mutex(`$false, '$mutexName'); try { `$owned = `$m.WaitOne(0) } catch [Threading.AbandonedMutexException] { `$owned = `$false }; if (`$owned) { `$m.ReleaseMutex() }; `$m.Dispose(); if (`$owned) { exit 0 } else { exit 1 }"
        & $shellPath -NoLogo -NoProfile -NonInteractive -Command $probe
        Assert-ProxyRecoveryTest ($LASTEXITCODE -eq 0) 'a failed recovery releases the proxy startup mutex for other sessions'
    }
    Write-Output 'PowerShell proxy recovery tests passed'
} finally {
    if ($null -eq $savedTestMode) { Remove-Item Env:CLAUDEX_TEST_MODE -ErrorAction SilentlyContinue } else { $env:CLAUDEX_TEST_MODE = $savedTestMode }
    if ($null -eq $savedSkipAuthSync) { Remove-Item Env:CLAUDEX_TEST_SKIP_AUTH_SYNC -ErrorAction SilentlyContinue } else { $env:CLAUDEX_TEST_SKIP_AUTH_SYNC = $savedSkipAuthSync }
    Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction SilentlyContinue
}
