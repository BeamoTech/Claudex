# Windows installer hardening regressions: bounded backup retention, exact
# stale install lock reclaim, the pinned managed Node download, and Claude
# Code installer download checks. Every case runs even when an earlier one
# fails, so one run reports all regressions. Keep this file ASCII only.
$ErrorActionPreference = 'Continue'
Set-StrictMode -Version 2.0

if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    Write-Output 'Windows installer hardening regressions skipped on non-Windows host'
    return
}

$root = Split-Path -Parent $PSScriptRoot
$installer = Join-Path $root 'install.ps1'
$installSource = [IO.File]::ReadAllText($installer)
$shell = (Get-Process -Id $PID).Path
$utf8 = New-Object Text.UTF8Encoding($false)
$temporary = Join-Path ([IO.Path]::GetTempPath()) ('claudex-installer-hardening-' + [guid]::NewGuid().ToString('N'))
$fakeBin = Join-Path $temporary 'bin'
[IO.Directory]::CreateDirectory($fakeBin) | Out-Null
$script:failures = 0
$script:startedProcesses = @()
$environmentKey = "Software\ClaudexTest\Hardening-$([guid]::NewGuid().ToString('N'))"
$managedVariables = @(
    'USERPROFILE', 'PATH', 'CLAUDEX_CONFIG_DIR', 'CLAUDEX_BIN_DIR', 'CLAUDEX_PROXY_TOKEN', 'CLAUDEX_SKIP_DEPENDENCY_INSTALL',
    'CLAUDEX_SKIP_SERVICE_START', 'CLAUDEX_SKIP_CLAUDE_UPDATE', 'CLAUDEX_INSTALL_METHOD', 'CLAUDEX_ALLOW_NODE_INSTALL',
    'CLAUDEX_TEST_MODE', 'CLAUDEX_TEST_USER_ENVIRONMENT_KEY', 'CLAUDEX_TEST_INSTALL_LOCK_RECLAIM_READY',
    'CLAUDEX_TEST_INSTALL_LOCK_RECLAIM_CONTINUE', 'CLAUDEX_TEST_INSTALL_LOCK_HELD_READY', 'CLAUDEX_TEST_INSTALL_LOCK_HELD_CONTINUE',
    'FAKE_DOWNLOAD_LOG', 'FAKE_DOWNLOAD_MODE', 'FAKE_NODE_FIXTURE', 'CODEX_HOME', 'PSModuleAnalysisCachePath'
)
$savedEnvironment = @{}
foreach ($name in $managedVariables) { $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process') }
$originalPath = $env:PATH
# Seed a private module analysis cache from the caller's (see test.ps1).
$moduleAnalysisCache = ''
$moduleAnalysisCacheSource = $env:PSModuleAnalysisCachePath
if (-not $moduleAnalysisCacheSource) {
    $localApplicationData = [Environment]::GetFolderPath('LocalApplicationData')
    if ($localApplicationData) { $moduleAnalysisCacheSource = Join-Path $localApplicationData 'Microsoft\Windows\PowerShell\ModuleAnalysisCache' }
}
if ($moduleAnalysisCacheSource -and (Test-Path -LiteralPath $moduleAnalysisCacheSource -PathType Leaf)) {
    $moduleAnalysisCache = Join-Path $temporary 'ModuleAnalysisCache'
    Copy-Item -LiteralPath $moduleAnalysisCacheSource -Destination $moduleAnalysisCache
}

[IO.File]::WriteAllText((Join-Path $fakeBin 'codex.cmd'), "@exit /b 0`r`n", $utf8)
[IO.File]::WriteAllText((Join-Path $fakeBin 'codex.ps1'), "exit 0`r`n", $utf8)
[IO.File]::WriteAllText((Join-Path $fakeBin 'claude.cmd'), "@exit /b 0`r`n", $utf8)
[IO.File]::WriteAllText((Join-Path $fakeBin 'cliproxyapi.cmd'), "@echo Version: 0.0.0`r`n", $utf8)

function Write-Pass([string] $Name) { Write-Output "ok   $Name" }
function Write-Fail([string] $Name, [string] $Message) {
    [Console]::Error.WriteLine("FAIL ${Name}: $Message")
    $script:failures++
}

function Wait-TestPath([string] $Path, [int] $Milliseconds = 30000) {
    $deadline = [DateTime]::UtcNow.AddMilliseconds($Milliseconds)
    while (-not (Test-Path -LiteralPath $Path) -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 20 }
    return (Test-Path -LiteralPath $Path)
}

function Use-InstallHome([string] $Name, [string] $Path = '') {
    foreach ($variable in $managedVariables) { Remove-Item -LiteralPath "Env:$variable" -ErrorAction SilentlyContinue }
    $caseHome = Join-Path $temporary $Name
    [IO.Directory]::CreateDirectory((Join-Path $caseHome '.codex')) | Out-Null
    $env:USERPROFILE = $caseHome
    $env:CODEX_HOME = Join-Path $caseHome '.codex'
    $env:CLAUDEX_CONFIG_DIR = Join-Path $caseHome '.config\claudex'
    $env:CLAUDEX_BIN_DIR = Join-Path $caseHome '.local\bin'
    $env:CLAUDEX_PROXY_TOKEN = 'hardening-token'
    $env:CLAUDEX_SKIP_DEPENDENCY_INSTALL = '1'
    $env:CLAUDEX_SKIP_SERVICE_START = '1'
    $env:CLAUDEX_TEST_USER_ENVIRONMENT_KEY = $environmentKey
    # With USERPROFILE overridden, Windows PowerShell resolves the local
    # application data folder to an empty path and would write its module
    # analysis cache into the current directory. A path without a cache slows
    # every child shell, so only a seeded copy is used.
    if ($moduleAnalysisCache) { $env:PSModuleAnalysisCachePath = $moduleAnalysisCache }
    $env:PATH = if ($Path) { $Path } else { $fakeBin + [IO.Path]::PathSeparator + $originalPath }
    return $env:CLAUDEX_CONFIG_DIR
}

function Invoke-Installer([string] $Script = $installer) {
    $output = & $shell -NoLogo -NoProfile -ExecutionPolicy Bypass -File $Script 2>&1 | Out-String
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
}

function Start-Installer([string] $Label) {
    $process = Start-Process -FilePath $shell -ArgumentList @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$installer`"") `
        -PassThru -WindowStyle Hidden -RedirectStandardOutput (Join-Path $temporary "$Label.out") -RedirectStandardError (Join-Path $temporary "$Label.err")
    # Reading the handle now keeps ExitCode available after the process exits.
    $null = $process.Handle
    $script:startedProcesses += $process
    return $process
}

# Writes a wrapper that replaces Invoke-WebRequest for one installer run.
function New-DownloadWrapper([string] $Name) {
    $wrapper = Join-Path $temporary "$Name-wrapper.ps1"
    $escapedInstaller = $installer.Replace("'", "''")
    [IO.File]::WriteAllText($wrapper, @"
function Invoke-WebRequest {
    param([switch] `$UseBasicParsing, [string] `$Uri, [string] `$OutFile, [int] `$TimeoutSec, [switch] `$PassThru, [hashtable] `$Headers)
    [IO.File]::AppendAllText(`$env:FAKE_DOWNLOAD_LOG, `$Uri + "``n")
    `$final = `$Uri
    switch (`$env:FAKE_DOWNLOAD_MODE) {
        'node' {
            if (`$Uri.EndsWith('/SHASUMS256.txt')) { Copy-Item -LiteralPath (Join-Path `$env:FAKE_NODE_FIXTURE 'SHASUMS256.txt') -Destination `$OutFile }
            else { Copy-Item -LiteralPath (Join-Path `$env:FAKE_NODE_FIXTURE 'archive.zip') -Destination `$OutFile }
        }
        'claude-download' { throw (New-Object Net.WebException('fixture refused the download', [Net.WebExceptionStatus]::TrustFailure)) }
        'claude-installer' { [IO.File]::WriteAllText(`$OutFile, 'exit 7') }
        'claude-redirect' { [IO.File]::WriteAllText(`$OutFile, 'exit 0'); `$final = 'http://downloads.example.invalid/install.ps1' }
        default { [IO.File]::WriteAllText(`$OutFile, 'unexpected download') }
    }
    if (`$PassThru) { return [pscustomobject]@{ BaseResponse = [pscustomobject]@{ ResponseUri = [Uri] `$final } } }
}
& '$escapedInstaller'
exit `$LASTEXITCODE
"@, $utf8)
    return $wrapper
}

try {
    # 1. Successful reinstalls keep a bounded number of backup generations.
    $name = 'install backups are pruned to the newest five generations'
    try {
        $config = Use-InstallHome 'backups'
        $first = Invoke-Installer
        if ($first.ExitCode -ne 0) { throw "initial install failed: $($first.Output)" }
        $backups = Join-Path $config 'backups'
        foreach ($day in @('01', '02', '03', '04', '05', '06', '07')) {
            [IO.Directory]::CreateDirectory((Join-Path $backups "install-202001$day-000000-1\backup")) | Out-Null
        }
        [IO.Directory]::CreateDirectory((Join-Path $backups 'notes')) | Out-Null
        [IO.File]::WriteAllText((Join-Path $backups 'install-manual'), '', $utf8)
        $junctionTarget = Join-Path $temporary 'backup-junction-target'
        [IO.Directory]::CreateDirectory($junctionTarget) | Out-Null
        New-Item -ItemType Junction -Path (Join-Path $backups 'install-20200100-000000-9') -Value $junctionTarget | Out-Null
        $second = Invoke-Installer
        $current = ([regex]::Match($second.Output, 'Backed up the previous managed files to (.+?)\r?\n')).Groups[1].Value
        $generations = @(Get-ChildItem -LiteralPath $backups -Directory -Filter 'install-*' |
            Where-Object { -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) })
        # The first install found no managed files, so the newest five are this
        # reinstall's generation and the seeded 04 to 07.
        if ($second.ExitCode -ne 0) { Write-Fail $name "reinstall failed: $($second.Output)" }
        elseif (-not $current -or -not (Test-Path -LiteralPath $current -PathType Container)) { Write-Fail $name "current backup missing: $current" }
        elseif ($generations.Count -ne 5) { Write-Fail $name "expected 5 generations, found $($generations.Count)" }
        elseif ((Test-Path -LiteralPath (Join-Path $backups 'install-20200101-000000-1')) -or (Test-Path -LiteralPath (Join-Path $backups 'install-20200103-000000-1'))) {
            Write-Fail $name 'oldest generations were kept'
        } elseif (-not (Test-Path -LiteralPath (Join-Path $backups 'install-20200104-000000-1')) -or -not (Test-Path -LiteralPath (Join-Path $backups 'install-20200107-000000-1'))) {
            Write-Fail $name 'a recent generation was removed'
        } elseif (-not (Test-Path -LiteralPath (Join-Path $backups 'notes')) -or -not (Test-Path -LiteralPath (Join-Path $backups 'install-manual')) -or
            -not (Test-Path -LiteralPath (Join-Path $backups 'install-20200100-000000-9')) -or -not (Test-Path -LiteralPath $junctionTarget)) {
            Write-Fail $name 'an entry the installer does not own was removed'
        } else { Write-Pass $name }
    } catch { Write-Fail $name $_.Exception.Message }

    # 2. Two installers can both judge the same dead lock stale. The slower one
    # must not remove the lock the faster one acquired in between.
    $name = 'stale install lock reclaim cannot remove a newer live lock'
    try {
        $config = Use-InstallHome 'lock-race'
        $first = Invoke-Installer
        if ($first.ExitCode -ne 0) { throw "initial install failed: $($first.Output)" }
        $signals = Join-Path $temporary 'lock-race-signals'
        [IO.Directory]::CreateDirectory($signals) | Out-Null
        $lock = Join-Path $config 'run\install.lock'
        [IO.Directory]::CreateDirectory($lock) | Out-Null
        [IO.File]::WriteAllText((Join-Path $lock 'owner.json'), '{"pid":2147483000,"nonce":"abandoned-installer"}', $utf8)
        [IO.Directory]::SetLastWriteTimeUtc($lock, [DateTime]::UtcNow.AddDays(-30))
        $env:CLAUDEX_TEST_MODE = '1'
        $env:CLAUDEX_TEST_INSTALL_LOCK_RECLAIM_READY = Join-Path $signals 'b-reclaim'
        $env:CLAUDEX_TEST_INSTALL_LOCK_RECLAIM_CONTINUE = Join-Path $signals 'b-reclaim-continue'
        $env:CLAUDEX_TEST_INSTALL_LOCK_HELD_READY = Join-Path $signals 'b-held'
        $installerB = Start-Installer 'lock-race-b'
        Remove-Item Env:CLAUDEX_TEST_INSTALL_LOCK_RECLAIM_READY, Env:CLAUDEX_TEST_INSTALL_LOCK_RECLAIM_CONTINUE
        if (-not (Wait-TestPath (Join-Path $signals 'b-reclaim'))) { throw 'second installer never judged the lock stale' }
        $env:CLAUDEX_TEST_INSTALL_LOCK_HELD_READY = Join-Path $signals 'a-held'
        $env:CLAUDEX_TEST_INSTALL_LOCK_HELD_CONTINUE = Join-Path $signals 'a-continue'
        $installerA = Start-Installer 'lock-race-a'
        Remove-Item Env:CLAUDEX_TEST_INSTALL_LOCK_HELD_READY, Env:CLAUDEX_TEST_INSTALL_LOCK_HELD_CONTINUE
        if (-not (Wait-TestPath (Join-Path $signals 'a-held'))) { throw 'first installer never acquired the lock' }
        [IO.File]::WriteAllText((Join-Path $signals 'b-reclaim-continue'), '', $utf8)
        $caseFailed = $false
        if (Wait-TestPath (Join-Path $signals 'b-held') 3000) { Write-Fail $name 'both installers held the install lock at once'; $caseFailed = $true }
        $ownerPid = 0
        try { $ownerPid = [int] ((Get-Content -LiteralPath (Join-Path $lock 'owner.json') -Raw | ConvertFrom-Json).pid) } catch { }
        if ($ownerPid -ne $installerA.Id) { Write-Fail $name "live lock owner changed to '$ownerPid'"; $caseFailed = $true }
        [IO.File]::WriteAllText((Join-Path $signals 'a-continue'), '', $utf8)
        if (-not $installerA.WaitForExit(120000)) { throw 'first installer did not finish' }
        if (-not (Wait-TestPath (Join-Path $signals 'b-held') 60000)) { Write-Fail $name 'waiting installer never acquired the released lock'; $caseFailed = $true }
        if (-not $installerB.WaitForExit(120000)) { throw 'second installer did not finish' }
        $leftovers = @(Get-ChildItem -LiteralPath (Join-Path $config 'run') -Force -Filter 'install.lock*' -ErrorAction SilentlyContinue)
        if ($installerA.ExitCode -ne 0 -or $installerB.ExitCode -ne 0) {
            Write-Fail $name ("installer exit codes $($installerA.ExitCode) and $($installerB.ExitCode): " +
                [IO.File]::ReadAllText((Join-Path $temporary 'lock-race-a.err')) + [IO.File]::ReadAllText((Join-Path $temporary 'lock-race-b.err')))
        } elseif ($leftovers.Count -gt 0) { Write-Fail $name "lock state left behind: $($leftovers.Name -join ', ')" }
        elseif (-not $caseFailed) { Write-Pass $name }
    } catch { Write-Fail $name $_.Exception.Message }

    # An abandoned lock and the barriers a crashed reclaimer leaves behind are
    # recovered without waiting for the lock timeout.
    $name = 'abandoned install locks and reclaim barriers are recovered'
    try {
        $config = Use-InstallHome 'abandoned-lock'
        $first = Invoke-Installer
        if ($first.ExitCode -ne 0) { throw "initial install failed: $($first.Output)" }
        $run = Join-Path $config 'run'
        $entries = @(
            @{ Path = (Join-Path $run 'install.lock'); Owner = $null },
            @{ Path = (Join-Path $run 'install.lock.quarantine.stale.1.dead'); Owner = '{"pid":2147483000,"nonce":"dead-barrier"}' },
            @{ Path = (Join-Path $run 'install.lock.quarantine.stale.2.broken'); Owner = 'not json' }
        )
        foreach ($entry in $entries) {
            [IO.Directory]::CreateDirectory($entry.Path) | Out-Null
            if ($entry.Owner) { [IO.File]::WriteAllText((Join-Path $entry.Path 'owner.json'), $entry.Owner, $utf8) }
            [IO.Directory]::SetLastWriteTimeUtc($entry.Path, [DateTime]::UtcNow.AddDays(-30))
        }
        $started = [DateTime]::UtcNow
        $result = Invoke-Installer
        $elapsed = ([DateTime]::UtcNow - $started).TotalSeconds
        $leftovers = @(Get-ChildItem -LiteralPath $run -Force -Filter 'install.lock*' -ErrorAction SilentlyContinue)
        if ($result.ExitCode -ne 0) { Write-Fail $name "install failed: $($result.Output)" }
        elseif ($elapsed -gt 90) { Write-Fail $name "recovery took $elapsed seconds" }
        elseif ($leftovers.Count -gt 0) { Write-Fail $name "lock state left behind: $($leftovers.Name -join ', ')" }
        else { Write-Pass $name }
    } catch { Write-Fail $name $_.Exception.Message }

    # 3. The managed Node fallback verifies its archive against a digest pinned
    # in the installer. A checksum file served beside the archive cannot vouch
    # for it.
    $name = 'managed Node download is verified against the pinned digest'
    try {
        $nodeBin = Join-Path $temporary 'node-pin-bin'
        [IO.Directory]::CreateDirectory($nodeBin) | Out-Null
        Copy-Item -LiteralPath (Join-Path $fakeBin '*') -Destination $nodeBin
        [IO.File]::WriteAllText((Join-Path $nodeBin 'node.cmd'), "@echo v16.20.2`r`n", $utf8)
        $system = [Environment]::GetFolderPath('System')
        $config = Use-InstallHome 'node-pin' ($nodeBin + ';' + $system + ';' + (Split-Path $system -Parent) + ';' + (Join-Path $system 'WindowsPowerShell\v1.0'))
        $env:CLAUDEX_ALLOW_NODE_INSTALL = '1'
        $env:CLAUDEX_INSTALL_METHOD = 'archive'
        $fixture = Join-Path $temporary 'node-pin-fixture'
        $arch = if ([Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString() -eq 'Arm64') { 'arm64' } else { 'x64' }
        $fixtureRoot = Join-Path $fixture "source\node-v22.99.0-win-$arch"
        [IO.Directory]::CreateDirectory($fixtureRoot) | Out-Null
        [IO.File]::WriteAllText((Join-Path $fixtureRoot 'node.exe'), 'not node', $utf8)
        [IO.File]::WriteAllText((Join-Path $fixtureRoot 'npm.cmd'), "@exit /b 0`r`n", $utf8)
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [IO.Compression.ZipFile]::CreateFromDirectory((Join-Path $fixture 'source'), (Join-Path $fixture 'archive.zip'))
        $digest = (Get-FileHash -LiteralPath (Join-Path $fixture 'archive.zip') -Algorithm SHA256).Hash.ToLowerInvariant()
        [IO.File]::WriteAllText((Join-Path $fixture 'SHASUMS256.txt'), "$digest  node-v22.99.0-win-$arch.zip`n", $utf8)
        $env:FAKE_NODE_FIXTURE = $fixture
        $env:FAKE_DOWNLOAD_MODE = 'node'
        $env:FAKE_DOWNLOAD_LOG = Join-Path $temporary 'node-pin-downloads.log'
        $result = Invoke-Installer (New-DownloadWrapper 'node-pin')
        $pinnedVersion = ([regex]::Match($installSource, "(?m)^\`$managedNodeVersion = '([0-9.]+)'")).Groups[1].Value
        $expectedUri = "https://nodejs.org/dist/v$pinnedVersion/node-v$pinnedVersion-win-$arch.zip"
        $requests = @(if (Test-Path -LiteralPath $env:FAKE_DOWNLOAD_LOG) { [IO.File]::ReadAllLines($env:FAKE_DOWNLOAD_LOG) | Where-Object { $_ } })
        if ($result.ExitCode -eq 0) { Write-Fail $name 'an archive that does not match the pinned digest was installed' }
        elseif (Test-Path -LiteralPath (Join-Path $config 'node')) { Write-Fail $name 'unverified Node.js runtime was activated' }
        elseif (-not $result.Output.Contains('Node.js archive checksum mismatch')) { Write-Fail $name "unexpected failure: $($result.Output)" }
        elseif ($pinnedVersion -notmatch '^22\.\d+\.\d+$' -or $requests.Count -ne 1 -or $requests[0] -cne $expectedUri) {
            Write-Fail $name "expected one request for $expectedUri, got: $($requests -join ', ')"
        } else { Write-Pass $name }
    } catch { Write-Fail $name $_.Exception.Message }

    # 4. Claude Code's native installer is downloaded only over HTTPS from the
    # official host, and failures name the step that failed.
    $nodeDirectory = Split-Path -Parent ((Get-Command node -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source)
    foreach ($case in @(
        @{ Mode = 'claude-download'; Name = 'a failed Claude Code installer download is reported clearly'; Expected = "could not download Claude Code's native installer from https://claude.ai/install.ps1" },
        @{ Mode = 'claude-installer'; Name = 'a failing Claude Code native installer is reported clearly'; Expected = "Claude Code's native installer failed with exit code 7" },
        @{ Mode = 'claude-redirect'; Name = 'a Claude Code installer redirected away from HTTPS is refused'; Expected = 'did not stay on HTTPS' }
    )) {
        $name = $case.Name
        try {
            $claudeBin = Join-Path $temporary "$($case.Mode)-bin"
            [IO.Directory]::CreateDirectory($claudeBin) | Out-Null
            Copy-Item -LiteralPath (Join-Path $fakeBin 'codex.cmd'), (Join-Path $fakeBin 'codex.ps1'), (Join-Path $fakeBin 'cliproxyapi.cmd') -Destination $claudeBin
            $system = [Environment]::GetFolderPath('System')
            $null = Use-InstallHome $case.Mode ($claudeBin + ';' + $nodeDirectory + ';' + $system + ';' + (Split-Path $system -Parent) + ';' + (Join-Path $system 'WindowsPowerShell\v1.0'))
            Remove-Item Env:CLAUDEX_SKIP_DEPENDENCY_INSTALL
            $env:FAKE_DOWNLOAD_MODE = $case.Mode
            $env:FAKE_DOWNLOAD_LOG = Join-Path $temporary "$($case.Mode)-downloads.log"
            $result = Invoke-Installer (New-DownloadWrapper $case.Mode)
            $requests = @(if (Test-Path -LiteralPath $env:FAKE_DOWNLOAD_LOG) { [IO.File]::ReadAllLines($env:FAKE_DOWNLOAD_LOG) | Where-Object { $_ } })
            if ($result.ExitCode -eq 0) { Write-Fail $name 'installer succeeded without Claude Code' }
            elseif (-not $result.Output.Contains($case.Expected)) { Write-Fail $name "missing '$($case.Expected)' in: $($result.Output)" }
            elseif ($requests.Count -lt 1 -or $requests[0] -cne 'https://claude.ai/install.ps1') { Write-Fail $name "unexpected requests: $($requests -join ', ')" }
            else { Write-Pass $name }
        } catch { Write-Fail $name $_.Exception.Message }
    }
    # 5. Only the default launcher directory or one the installer creates is
    # made private. An existing custom directory keeps its ACL, and one that
    # other accounts can write is refused before anything is installed.
    $name = 'an existing custom launcher directory keeps its ACL and an unsafe one is refused'
    try {
        $null = Use-InstallHome 'custom-bin'
        $caseHome = $env:USERPROFILE
        $caseFailed = $false
        $env:CLAUDEX_BIN_DIR = Join-Path $caseHome 'tools\new\bin'
        $created = Invoke-Installer
        if ($created.ExitCode -ne 0) { throw "install into a new custom directory failed: $($created.Output)" }
        if (-not (Get-Acl -LiteralPath $env:CLAUDEX_BIN_DIR).AreAccessRulesProtected) { Write-Fail $name 'a newly created custom directory was not made private'; $caseFailed = $true }
        $shared = Join-Path $caseHome 'shared-bin'
        [IO.Directory]::CreateDirectory($shared) | Out-Null
        $sharedBefore = (Get-Acl -LiteralPath $shared).Sddl
        $env:CLAUDEX_BIN_DIR = $shared
        $kept = Invoke-Installer
        if ($kept.ExitCode -ne 0) { Write-Fail $name "install into an existing custom directory failed: $($kept.Output)"; $caseFailed = $true }
        elseif ((Get-Acl -LiteralPath $shared).Sddl -cne $sharedBefore) { Write-Fail $name 'the ACL of an existing custom directory was replaced'; $caseFailed = $true }
        elseif (-not (Test-Path -LiteralPath (Join-Path $shared 'claudex.cmd') -PathType Leaf)) { Write-Fail $name 'no launcher in the existing custom directory'; $caseFailed = $true }
        $unsafe = Join-Path $caseHome 'unsafe-bin'
        [IO.Directory]::CreateDirectory($unsafe) | Out-Null
        $null = & icacls.exe $unsafe /grant '*S-1-1-0:(OI)(CI)M' 2>&1
        if ($LASTEXITCODE -ne 0) { throw 'could not grant Everyone write access to the fixture directory' }
        $unsafeBefore = (Get-Acl -LiteralPath $unsafe).Sddl
        $env:CLAUDEX_BIN_DIR = $unsafe
        $refused = Invoke-Installer
        if ($refused.ExitCode -eq 0 -or -not $refused.Output.Contains('is writable by other accounts')) { Write-Fail $name "an unsafe custom directory was accepted: $($refused.Output)"; $caseFailed = $true }
        elseif ((Get-Acl -LiteralPath $unsafe).Sddl -cne $unsafeBefore) { Write-Fail $name 'the ACL of a refused directory changed'; $caseFailed = $true }
        elseif (Test-Path -LiteralPath (Join-Path $unsafe 'claudex.cmd')) { Write-Fail $name 'a launcher was written into a refused directory'; $caseFailed = $true }
        if (-not $caseFailed) { Write-Pass $name }
    } catch { Write-Fail $name $_.Exception.Message }

    # 6. A failed install removes only the user PATH entries it added. A PATH
    # change another program makes while the installer runs survives.
    $name = 'a failed install removes only its own user PATH entries'
    try {
        $null = Use-InstallHome 'path-rollback'
        $failingCodex = Join-Path $temporary 'path-rollback-bin'
        [IO.Directory]::CreateDirectory($failingCodex) | Out-Null
        Copy-Item -Path (Join-Path $fakeBin '*') -Destination $failingCodex
        [IO.File]::WriteAllText((Join-Path $failingCodex 'codex.cmd'), "@exit /b 3`r`n", $utf8)
        [IO.File]::WriteAllText((Join-Path $failingCodex 'codex.ps1'), "exit 3`r`n", $utf8)
        $env:PATH = $failingCodex + [IO.Path]::PathSeparator + $originalPath
        $seedKey = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($environmentKey)
        try { $seedKey.SetValue('Path', '%USERPROFILE%\seed-tool', [Microsoft.Win32.RegistryValueKind]::ExpandString) } finally { $seedKey.Dispose() }
        $signals = Join-Path $temporary 'path-rollback-signals'
        [IO.Directory]::CreateDirectory($signals) | Out-Null
        $env:CLAUDEX_TEST_MODE = '1'
        $env:CLAUDEX_TEST_INSTALL_LOCK_PATH_READY = Join-Path $signals 'path-written'
        $env:CLAUDEX_TEST_INSTALL_LOCK_PATH_CONTINUE = Join-Path $signals 'path-continue'
        $process = Start-Process -FilePath $shell -ArgumentList @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$installer`"", '-Login') `
            -PassThru -WindowStyle Hidden -RedirectStandardOutput (Join-Path $temporary 'path-rollback.out') -RedirectStandardError (Join-Path $temporary 'path-rollback.err')
        $null = $process.Handle
        $script:startedProcesses += $process
        Remove-Item Env:CLAUDEX_TEST_INSTALL_LOCK_PATH_READY, Env:CLAUDEX_TEST_INSTALL_LOCK_PATH_CONTINUE
        if (-not (Wait-TestPath (Join-Path $signals 'path-written') 120000)) { throw "the installer never updated the user PATH: $(Get-Content -Raw -LiteralPath (Join-Path $temporary 'path-rollback.err') -ErrorAction SilentlyContinue) $(Get-Content -Raw -LiteralPath (Join-Path $temporary 'path-rollback.out') -ErrorAction SilentlyContinue)" }
        $concurrentKey = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($environmentKey)
        try {
            $written = [string] $concurrentKey.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            $concurrentKey.SetValue('Path', "C:\concurrent-tool;$written", [Microsoft.Win32.RegistryValueKind]::ExpandString)
        } finally { $concurrentKey.Dispose() }
        [IO.File]::WriteAllText((Join-Path $signals 'path-continue'), '', $utf8)
        if (-not $process.WaitForExit(120000)) { throw 'the installer did not finish' }
        $finalKey = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($environmentKey, $false)
        try {
            $finalPath = [string] $finalKey.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            $finalKind = $finalKey.GetValueKind('Path')
        } finally { $finalKey.Dispose() }
        if ($process.ExitCode -eq 0) { Write-Fail $name 'the install with a failing Codex login succeeded' }
        elseif ($finalPath -cne 'C:\concurrent-tool;%USERPROFILE%\seed-tool') { Write-Fail $name "user PATH after rollback: '$finalPath'" }
        elseif ($finalKind -ne [Microsoft.Win32.RegistryValueKind]::ExpandString) { Write-Fail $name "user PATH kind after rollback: $finalKind" }
        else { Write-Pass $name }
    } catch { Write-Fail $name $_.Exception.Message }

    # 7. A successful install removes superseded managed compatibility service
    # copies and keeps the pinned one and any proxy the env file uses.
    $name = 'superseded managed compatibility service copies are removed'
    try {
        $config = Use-InstallHome 'proxy-cleanup'
        $managedBin = Join-Path $config 'bin'
        [IO.Directory]::CreateDirectory($managedBin) | Out-Null
        $pinnedVersion = [regex]::Match($installSource, "\`$proxyVersion = '([0-9.]+)'").Groups[1].Value
        if (-not $pinnedVersion) { throw 'could not read the pinned proxy version' }
        # The pinned copy must answer -version so the installer keeps it.
        Add-Type -TypeDefinition ("public static class ClaudexPinnedProxy { public static int Main(string[] arguments) { " +
            "System.Console.WriteLine(`"CLIProxyAPI Version: $pinnedVersion`"); return 0; } }") `
            -OutputAssembly (Join-Path $managedBin "cliproxyapi-$pinnedVersion.exe") -OutputType ConsoleApplication
        foreach ($leaf in @('cliproxyapi-0.0.1.exe', 'cliproxyapi.exe', 'cliproxyapi-notes.txt')) {
            [IO.File]::WriteAllText((Join-Path $managedBin $leaf), 'fixture', $utf8)
        }
        $result = Invoke-Installer
        $left = @(Get-ChildItem -LiteralPath $managedBin -File | ForEach-Object { $_.Name } | Sort-Object)
        if ($result.ExitCode -ne 0) { Write-Fail $name "install failed: $($result.Output)" }
        elseif (($left -join ',') -cne ((@("cliproxyapi-$pinnedVersion.exe", 'cliproxyapi-notes.txt') | Sort-Object) -join ',')) { Write-Fail $name "managed bin holds: $($left -join ', ')" }
        else { Write-Pass $name }
    } catch { Write-Fail $name $_.Exception.Message }
} finally {
    foreach ($process in $script:startedProcesses) { try { if (-not $process.HasExited) { $process.Kill() } } catch { } }
    foreach ($name in $managedVariables) { [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name], 'Process') }
    try { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($environmentKey, $false) } catch { }
    Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:failures -gt 0) { throw "$($script:failures) Windows installer hardening regression(s) failed" }
Write-Output 'Windows installer hardening regressions passed'
