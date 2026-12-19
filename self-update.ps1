[CmdletBinding(DefaultParameterSetName = 'Check', PositionalBinding = $false)]
param(
    [Parameter(Mandatory = $true, ParameterSetName = 'Check')]
    [switch] $Check,

    [Parameter(Mandatory = $true, ParameterSetName = 'Apply')]
    [switch] $Apply,

    [Parameter(Mandatory = $true, ParameterSetName = 'Status')]
    [switch] $Status,

    [Parameter(ParameterSetName = 'Check')]
    [Parameter(ParameterSetName = 'Apply')]
    [Parameter(ParameterSetName = 'Status')]
    [switch] $Background
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$ProgressPreference = 'SilentlyContinue'

$ps7ModulePattern = '(?:^|[\\/])(?:Documents|Program Files(?: \(x86\))?)[\\/]PowerShell(?:[\\/][^\\/;]+)?[\\/]Modules(?:[\\/]|$)|(?:^|[\\/])PowerShell[\\/][6-9][^\\/;]*[\\/]Modules(?:[\\/]|$)|[\\/]Microsoft\.PowerShell(?:Preview)?_\d'
if ($PSVersionTable.PSVersion.Major -lt 6 -and $env:PSModulePath) {
    $ps7Removed = $false
    $keptModules = New-Object 'Collections.Generic.List[string]'
    foreach ($rawEntry in ($env:PSModulePath -split ';')) {
        $entry = $rawEntry.Trim()
        if (-not $entry) { continue }
        if ([regex]::IsMatch($entry, $ps7ModulePattern, [Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [Text.RegularExpressions.RegexOptions]::CultureInvariant)) {
            $ps7Removed = $true
        } else {
            $keptModules.Add($entry)
        }
    }
    if ($ps7Removed) { $env:PSModulePath = ($keptModules -join ';') }
}

# Releases always come from the canonical repository. Receipts written before
# the move to BeamoTech name the former BeamoINT owner; accept that spelling as
# the same installation, but never resolve releases through the old name,
# which is no longer owned by the project.
$script:Repository = 'BeamoTech/Claudex'
$script:LegacyReceiptRepository = 'BeamoINT/Claudex'
$script:ConfigDir = if ($env:CLAUDEX_CONFIG_DIR) { $env:CLAUDEX_CONFIG_DIR } else { Join-Path $env:USERPROFILE '.config\claudex' }
$script:ReceiptPath = Join-Path $script:ConfigDir 'install.json'
$script:UpdateDir = Join-Path $script:ConfigDir 'update\claudex'
$script:StatePath = Join-Path $script:UpdateDir 'state.json'
$script:LockPath = Join-Path $script:UpdateDir 'lock'
$script:Utf8 = New-Object Text.UTF8Encoding($false)
$script:LockToken = $null
$script:IsBackground = $Background -or $env:CLAUDEX_UPDATE_BACKGROUND -eq '1'
$script:AllowedDownloadHosts = @(
    'api.github.com',
    'github.com',
    'objects.githubusercontent.com',
    # GitHub currently serves release objects from this dedicated host. It is
    # kept exact (not a wildcard) for the same reason as the other allowlist
    # entries.
    'release-assets.githubusercontent.com'
)

function Write-Failure([string] $Message) {
    [Console]::Error.WriteLine("claudex self-update: $Message")
}

# GITHUB_TOKEN raises the API quota. The same characters are refused as on
# Unix, where curl config quoting gives a quote or backslash a meaning and a
# line break would end the header.
$script:GitHubToken = [string] $env:GITHUB_TOKEN
if ($script:GitHubToken -match '["\\\r\n]') {
    $script:GitHubToken = ''
    if (-not $script:IsBackground) { Write-Failure 'GITHUB_TOKEN contains a quote, backslash or line break; checking without it' }
}

# The credential goes only to api.github.com, never to a release object host.
function Get-AuthorizationHeader([Uri] $Uri) {
    if ($script:GitHubToken -and $Uri.Host -eq 'api.github.com') { return "Bearer $($script:GitHubToken)" }
    return $null
}

function Write-Notice([string] $Message) {
    if (-not $script:IsBackground) { [Console]::WriteLine($Message) }
}

function Get-UnixTime {
    return [long][Math]::Floor(([DateTime]::UtcNow - [DateTime]'1970-01-01T00:00:00Z').TotalSeconds)
}

function ConvertTo-StableVersion([string] $Value, [string] $Description) {
    if ([string]::IsNullOrWhiteSpace($Value) -or
        $Value -notmatch '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$') {
        throw "$Description is not a stable semantic version: $Value"
    }
    try {
        return [pscustomobject]@{
            Text = $Value
            Major = [uint64]::Parse($Matches[1])
            Minor = [uint64]::Parse($Matches[2])
            Patch = [uint64]::Parse($Matches[3])
        }
    } catch {
        throw "$Description contains an unsupported semantic-version component: $Value"
    }
}

function Compare-StableVersion($Left, $Right) {
    foreach ($field in @('Major', 'Minor', 'Patch')) {
        if ($Left.$field -lt $Right.$field) { return -1 }
        if ($Left.$field -gt $Right.$field) { return 1 }
    }
    return 0
}

function Read-JsonFile([string] $Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    try {
        return Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    } catch {
        throw "invalid JSON in $Path"
    }
}

function Write-JsonAtomic([string] $Path, $Value) {
    $parent = Split-Path $Path -Parent
    [IO.Directory]::CreateDirectory($parent) | Out-Null
    $temporary = "$Path.tmp.$PID.$([guid]::NewGuid().ToString('N'))"
    $backup = "$Path.bak.$PID.$([guid]::NewGuid().ToString('N'))"
    try {
        [IO.File]::WriteAllText($temporary, (($Value | ConvertTo-Json -Depth 20) + "`n"), $script:Utf8)
        if (Test-Path -LiteralPath $Path -PathType Leaf) {
            # Windows PowerShell 5.1 rejects a null backup path even though
            # newer .NET runtimes accept it. A same-directory backup keeps the
            # replace atomic across every supported PowerShell generation.
            [IO.File]::Replace($temporary, $Path, $backup)
            Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue
        } else {
            [IO.File]::Move($temporary, $Path)
        }
    } finally {
        Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue
    }
}

function Get-UpdateLockField([string] $OwnerFile, [string] $Field) {
    if (-not (Test-Path -LiteralPath $OwnerFile -PathType Leaf)) { return '' }
    try {
        foreach ($line in [IO.File]::ReadAllLines($OwnerFile)) {
            if ($line.StartsWith($Field + '=', [StringComparison]::Ordinal)) {
                return $line.Substring($Field.Length + 1)
            }
        }
    } catch { }
    return ''
}

function Get-UpdateLockGeneration([string] $Directory) {
    $path = Join-Path $Directory 'generation'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return '' }
    try { return [IO.File]::ReadAllText($path).Trim() } catch { return '' }
}

function Get-UpdateLockBarriers {
    if (-not (Test-Path -LiteralPath $script:UpdateDir -PathType Container)) { return @() }
    return @(Get-ChildItem -LiteralPath $script:UpdateDir -Directory -Filter 'lock.quarantine.*' -ErrorAction SilentlyContinue | Sort-Object Name)
}

function Get-UpdateLockAge([string] $Path) {
    try { return [Math]::Max(0, ([DateTime]::UtcNow - (Get-Item -LiteralPath $Path -ErrorAction Stop).LastWriteTimeUtc).TotalSeconds) }
    catch { return 0 }
}

function Get-UpdateLockDirectoryIdentity([string] $Path) {
    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        if (-not ('Claudex.SelfUpdateDirectoryIdentity' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace Claudex
{
    public static class SelfUpdateDirectoryIdentity
    {
        [StructLayout(LayoutKind.Sequential)]
        private struct ByHandleFileInformation
        {
            public uint FileAttributes;
            public uint CreationTimeLow;
            public uint CreationTimeHigh;
            public uint LastAccessTimeLow;
            public uint LastAccessTimeHigh;
            public uint LastWriteTimeLow;
            public uint LastWriteTimeHigh;
            public uint VolumeSerialNumber;
            public uint FileSizeHigh;
            public uint FileSizeLow;
            public uint NumberOfLinks;
            public uint FileIndexHigh;
            public uint FileIndexLow;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern SafeFileHandle CreateFile(
            string fileName, uint desiredAccess, uint shareMode, IntPtr securityAttributes,
            uint creationDisposition, uint flagsAndAttributes, IntPtr templateFile);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetFileInformationByHandle(
            SafeFileHandle file, out ByHandleFileInformation information);

        public static string GetIdentity(string path)
        {
            const uint OpenExisting = 3;
            const uint BackupSemantics = 0x02000000;
            const uint ShareReadWriteDelete = 0x00000001 | 0x00000002 | 0x00000004;
            try
            {
                using (SafeFileHandle handle = CreateFile(path, 0, ShareReadWriteDelete, IntPtr.Zero, OpenExisting, BackupSemantics, IntPtr.Zero))
                {
                    if (handle.IsInvalid) return "";
                    ByHandleFileInformation information;
                    if (!GetFileInformationByHandle(handle, out information)) return "";
                    return information.VolumeSerialNumber.ToString("x8") + ":" +
                        information.FileIndexHigh.ToString("x8") + information.FileIndexLow.ToString("x8");
                }
            }
            catch { return ""; }
        }
    }
}
'@
        }
        try { return [Claudex.SelfUpdateDirectoryIdentity]::GetIdentity($Path) }
        catch { return '' }
    }

    # PowerShell is also supported on Unix-like hosts. Use the filesystem object
    # identity there instead of a mutable timestamp when a native stat is present.
    $stat = Get-Command stat -ErrorAction SilentlyContinue
    if (-not $stat) { return '' }
    $savedErrorPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        foreach ($arguments in @(@('-c', '%d:%i', '--', $Path), @('-f', '%d:%i', $Path))) {
            try {
                $result = @(& $stat.Source @arguments 2>$null)
                if ($LASTEXITCODE -eq 0 -and $result.Count -gt 0 -and ([string] $result[0]).Trim() -match '^[0-9]+:[0-9]+$') {
                    return ([string] $result[0]).Trim()
                }
            } catch { }
        }
    } finally {
        $ErrorActionPreference = $savedErrorPreference
    }
    return ''
}

function Test-UpdateLockOwnerCurrent([string] $OwnerFile) {
    $ownerPid = 0
    if (-not [int]::TryParse((Get-UpdateLockField $OwnerFile 'pid'), [ref] $ownerPid) -or $ownerPid -le 0) { return $false }
    $process = Get-Process -Id $ownerPid -ErrorAction SilentlyContinue
    if ($null -eq $process) { return $false }
    $identity = Get-UpdateLockField $OwnerFile 'identity'
    if ([string]::IsNullOrWhiteSpace($identity)) { return $true }
    try { return $identity -eq [string] $process.StartTime.ToUniversalTime().Ticks }
    catch { return $true }
}

function Test-LegacyUpdateLockOwnerAlive([string] $Directory) {
    $legacyPath = Join-Path $Directory 'owner.json'
    if (-not (Test-Path -LiteralPath $legacyPath -PathType Leaf)) { return $false }
    try {
        $legacy = Read-JsonFile $legacyPath
        $property = if ($null -ne $legacy) { $legacy.PSObject.Properties['pid'] } else { $null }
        $legacyPid = 0
        return $null -ne $property -and [int]::TryParse([string]$property.Value, [ref] $legacyPid) -and
            $legacyPid -gt 0 -and $null -ne (Get-Process -Id $legacyPid -ErrorAction SilentlyContinue)
    } catch { return $false }
}

function Test-LegacyUpdateLockOwnerValid([string] $Directory) {
    $legacyPath = Join-Path $Directory 'owner.json'
    if (-not (Test-Path -LiteralPath $legacyPath -PathType Leaf)) { return $false }
    try {
        $legacy = Read-JsonFile $legacyPath
        $pidProperty = if ($null -ne $legacy) { $legacy.PSObject.Properties['pid'] } else { $null }
        $tokenProperty = if ($null -ne $legacy) { $legacy.PSObject.Properties['token'] } else { $null }
        $legacyPid = 0
        return $null -ne $pidProperty -and [int]::TryParse([string]$pidProperty.Value, [ref] $legacyPid) -and
            $legacyPid -gt 0 -and $null -ne $tokenProperty -and -not [string]::IsNullOrWhiteSpace([string]$tokenProperty.Value)
    } catch { return $false }
}

function Get-UpdateCompatibilityOwnerToken([string] $Directory) {
    $path = Join-Path $Directory 'owner.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return '' }
    try {
        $owner = Read-JsonFile $path
        $property = if ($null -ne $owner) { $owner.PSObject.Properties['token'] } else { $null }
        if ($null -ne $property) { return [string] $property.Value }
    } catch { }
    return ''
}

function Invoke-UpdateLockTestPause([string] $Stage) {
    if ($env:CLAUDEX_TEST_MODE -ne '1') { return }
    $ready = [Environment]::GetEnvironmentVariable("CLAUDEX_TEST_UPDATE_LOCK_${Stage}_READY", 'Process')
    $continue = [Environment]::GetEnvironmentVariable("CLAUDEX_TEST_UPDATE_LOCK_${Stage}_CONTINUE", 'Process')
    if (-not $ready -or -not $continue) { return }
    [IO.File]::WriteAllText($ready, "ready`n", $script:Utf8)
    while (-not (Test-Path -LiteralPath $continue -PathType Leaf)) { Start-Sleep -Milliseconds 20 }
}

function Remove-UpdateLockDirectory([string] $Directory) {
    Remove-Item -LiteralPath (Join-Path $Directory 'owner') -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath (Join-Path $Directory 'owner.json') -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath (Join-Path $Directory 'generation') -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $Directory -Force -ErrorAction SilentlyContinue
}

function Publish-UpdateLockFile([string] $Source, [string] $Destination) {
    if ($env:CLAUDEX_TEST_MODE -eq '1' -and $env:CLAUDEX_TEST_FORCE_PUBLICATION_FAILURE -eq '1') {
        throw 'forced update lock publication failure'
    }
    if ($env:CLAUDEX_TEST_MODE -ne '1' -or $env:CLAUDEX_TEST_FORCE_HARDLINK_FAILURE -ne '1') {
        try {
            New-Item -ItemType HardLink -Path $Destination -Target $Source -ErrorAction Stop | Out-Null
            return
        } catch { }
    }
    $input = $null
    $output = $null
    try {
        $input = [IO.File]::Open($Source, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        $output = [IO.FileStream]::new($Destination, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        $input.CopyTo($output)
        $output.Flush($true)
    } finally {
        if ($output) { $output.Dispose() }
        if ($input) { $input.Dispose() }
    }
}

function Restore-UpdateLockBarrier([string] $Barrier) {
    foreach ($attempt in 1..250) {
        if (-not (Test-Path -LiteralPath $script:LockPath)) {
            try { Move-Item -LiteralPath $Barrier -Destination $script:LockPath -ErrorAction Stop; return $true }
            catch { }
        }
        Start-Sleep -Milliseconds 20
    }
    return $false
}

function Remove-IncompleteUpdateLock {
    if (-not (Test-Path -LiteralPath $script:LockPath -PathType Container)) { return $true }
    $quarantine = "$($script:LockPath).quarantine.incomplete.$PID.$([guid]::NewGuid().ToString('N'))"
    try { Move-Item -LiteralPath $script:LockPath -Destination $quarantine -ErrorAction Stop }
    catch { return $false }
    $generationNonce = Get-UpdateLockGeneration $quarantine
    $ownerNonce = Get-UpdateLockField (Join-Path $quarantine 'owner') 'nonce'
    if ($generationNonce -or $ownerNonce -or (Test-Path -LiteralPath (Join-Path $quarantine 'owner.json') -PathType Leaf)) {
        [void] (Restore-UpdateLockBarrier $quarantine)
        return $false
    }
    Remove-UpdateLockDirectory $quarantine
    return -not (Test-Path -LiteralPath $quarantine)
}

function Recover-UpdateLockBarriers {
    foreach ($barrierInfo in @(Get-UpdateLockBarriers)) {
        $barrier = $barrierInfo.FullName
        $ownerFile = Join-Path $barrier 'owner'
        $ownerNonce = Get-UpdateLockField $ownerFile 'nonce'
        $compatibilityToken = Get-UpdateCompatibilityOwnerToken $barrier
        $generationNonce = Get-UpdateLockGeneration $barrier
        $age = Get-UpdateLockAge $barrier
        if ($ownerNonce -and $compatibilityToken -eq $ownerNonce -and (Test-UpdateLockOwnerCurrent $ownerFile)) {
            if (-not (Test-Path -LiteralPath $script:LockPath)) {
                try { Move-Item -LiteralPath $barrier -Destination $script:LockPath -ErrorAction Stop } catch { }
            }
        } elseif (Test-LegacyUpdateLockOwnerAlive $barrier) {
            # A crashed new creator can leave its generation beside a live
            # prior owner.json record. Quarantine makes this exact cleanup safe.
            if ($generationNonce) { Remove-Item -LiteralPath (Join-Path $barrier 'generation') -Force -ErrorAction SilentlyContinue }
            if ($ownerNonce -and $ownerNonce -eq $generationNonce) {
                Remove-Item -LiteralPath $ownerFile -Force -ErrorAction SilentlyContinue
            }
            if (-not (Test-Path -LiteralPath $script:LockPath)) {
                try { Move-Item -LiteralPath $barrier -Destination $script:LockPath -ErrorAction Stop } catch { }
            }
        } elseif ($ownerNonce -and (Test-UpdateLockOwnerCurrent $ownerFile)) {
            if (-not (Test-Path -LiteralPath $script:LockPath)) {
                try { Move-Item -LiteralPath $barrier -Destination $script:LockPath -ErrorAction Stop } catch { }
            }
        } elseif ($ownerNonce -and $age -ge 2) {
            Remove-UpdateLockDirectory $barrier
        } elseif ($generationNonce -and $age -ge 2) {
            Remove-UpdateLockDirectory $barrier
        } elseif (-not $generationNonce -and $age -ge 300 -and -not (Test-LegacyUpdateLockOwnerAlive $barrier)) {
            Remove-UpdateLockDirectory $barrier
        }
    }
}

function Remove-UpdateLockGeneration([string] $ExpectedNonce) {
    if ([string]::IsNullOrWhiteSpace($ExpectedNonce)) { return $false }
    $currentNonce = Get-UpdateLockGeneration $script:LockPath
    if (-not $currentNonce) { $currentNonce = Get-UpdateLockField (Join-Path $script:LockPath 'owner') 'nonce' }
    if ($currentNonce -ne $ExpectedNonce) { return $false }
    $quarantine = "$($script:LockPath).quarantine.$PID.$([guid]::NewGuid().ToString('N'))"
    Invoke-UpdateLockTestPause 'BEFORE_RENAME'
    try { Move-Item -LiteralPath $script:LockPath -Destination $quarantine -ErrorAction Stop }
    catch { return $false }
    Invoke-UpdateLockTestPause 'AFTER_RENAME'
    if (-not (Test-Path -LiteralPath $quarantine -PathType Container)) { return $false }
    $movedGeneration = Get-UpdateLockGeneration $quarantine
    $movedOwnerNonce = Get-UpdateLockField (Join-Path $quarantine 'owner') 'nonce'
    $compatibilityToken = Get-UpdateCompatibilityOwnerToken $quarantine
    if ($movedGeneration -eq $ExpectedNonce -and
            (Test-Path -LiteralPath (Join-Path $quarantine 'owner.json') -PathType Leaf) -and
            $compatibilityToken -ne $ExpectedNonce) {
        # A paused creator may resume in a replacement lock from the previous
        # release. Withdraw only A's injected generation and restore B intact.
        Remove-Item -LiteralPath (Join-Path $quarantine 'generation') -Force -ErrorAction SilentlyContinue
        if ($movedOwnerNonce -eq $ExpectedNonce) {
            Remove-Item -LiteralPath (Join-Path $quarantine 'owner') -Force -ErrorAction SilentlyContinue
        }
        [void] (Restore-UpdateLockBarrier $quarantine)
        return $false
    }
    if ($movedGeneration -eq $ExpectedNonce -and
            ([string]::IsNullOrWhiteSpace($movedOwnerNonce) -or $movedOwnerNonce -eq $ExpectedNonce) -and
            (-not $compatibilityToken -or $compatibilityToken -eq $ExpectedNonce)) {
        Remove-UpdateLockDirectory $quarantine
        return $true
    }
    [void] (Restore-UpdateLockBarrier $quarantine)
    return $false
}

function Recover-OwnedUpdateLock([string] $ExpectedNonce) {
    foreach ($barrierInfo in @(Get-UpdateLockBarriers)) {
        $barrier = $barrierInfo.FullName
        $movedNonce = Get-UpdateLockGeneration $barrier
        if (-not $movedNonce) { $movedNonce = Get-UpdateLockField (Join-Path $barrier 'owner') 'nonce' }
        if ($movedNonce -ne $ExpectedNonce) { continue }
        if ((Test-Path -LiteralPath (Join-Path $barrier 'owner.json') -PathType Leaf) -and
                (Get-UpdateCompatibilityOwnerToken $barrier) -ne $ExpectedNonce) {
            Remove-Item -LiteralPath (Join-Path $barrier 'generation') -Force -ErrorAction SilentlyContinue
            if ((Get-UpdateLockField (Join-Path $barrier 'owner') 'nonce') -eq $ExpectedNonce) {
                Remove-Item -LiteralPath (Join-Path $barrier 'owner') -Force -ErrorAction SilentlyContinue
            }
        }
        if (-not (Test-Path -LiteralPath $script:LockPath)) {
            try { Move-Item -LiteralPath $barrier -Destination $script:LockPath -ErrorAction Stop } catch { }
        }
    }
    $currentNonce = Get-UpdateLockGeneration $script:LockPath
    if (-not $currentNonce) { $currentNonce = Get-UpdateLockField (Join-Path $script:LockPath 'owner') 'nonce' }
    if ((Test-Path -LiteralPath (Join-Path $script:LockPath 'owner.json') -PathType Leaf) -and
            (Get-UpdateCompatibilityOwnerToken $script:LockPath) -ne $ExpectedNonce) {
        if ($currentNonce -eq $ExpectedNonce) {
            Remove-Item -LiteralPath (Join-Path $script:LockPath 'generation') -Force -ErrorAction SilentlyContinue
            if ((Get-UpdateLockField (Join-Path $script:LockPath 'owner') 'nonce') -eq $ExpectedNonce) {
                Remove-Item -LiteralPath (Join-Path $script:LockPath 'owner') -Force -ErrorAction SilentlyContinue
            }
        }
        return $false
    }
    if ($currentNonce -eq $ExpectedNonce -and @(Get-UpdateLockBarriers).Count -eq 0) {
        if ($env:CLAUDEX_TEST_MODE -eq '1' -and $env:CLAUDEX_TEST_UPDATE_LOCK_SELF_RECOVERED_FILE) {
            [IO.File]::WriteAllText($env:CLAUDEX_TEST_UPDATE_LOCK_SELF_RECOVERED_FILE, "recovered`n", $script:Utf8)
        }
        return $true
    }
    if ($currentNonce -eq $ExpectedNonce) { [void] (Remove-UpdateLockGeneration $ExpectedNonce) }
    foreach ($barrierInfo in @(Get-UpdateLockBarriers)) {
        $barrier = $barrierInfo.FullName
        $movedNonce = Get-UpdateLockGeneration $barrier
        if (-not $movedNonce) { $movedNonce = Get-UpdateLockField (Join-Path $barrier 'owner') 'nonce' }
        if ($movedNonce -eq $ExpectedNonce) { Remove-UpdateLockDirectory $barrier }
    }
    return $false
}

function Acquire-UpdateLock {
    [IO.Directory]::CreateDirectory($script:UpdateDir) | Out-Null
    $ownerFile = Join-Path $script:LockPath 'owner'
    $attemptLimit = 100
    $testAttempts = 0
    if ($env:CLAUDEX_TEST_MODE -eq '1' -and [int]::TryParse($env:CLAUDEX_TEST_UPDATE_LOCK_ATTEMPTS, [ref] $testAttempts) -and
            $testAttempts -ge 1 -and $testAttempts -le 100) { $attemptLimit = $testAttempts }
    $identity = [string] (Get-Process -Id $PID -ErrorAction Stop).StartTime.ToUniversalTime().Ticks
    for ($attempt = 0; $attempt -lt $attemptLimit; $attempt++) {
        Recover-UpdateLockBarriers
        if (@(Get-UpdateLockBarriers).Count -gt 0) { Start-Sleep -Milliseconds 20; continue }
        if (-not [IO.Directory]::Exists($script:LockPath)) {
            $created = $false
            $createdIdentity = ''
            $ownerTemporary = Join-Path $script:UpdateDir ('.lock-owner.' + [guid]::NewGuid().ToString('N') + '.tmp')
            $generationTemporary = Join-Path $script:UpdateDir ('.lock-generation.' + [guid]::NewGuid().ToString('N') + '.tmp')
            $compatibilityTemporary = Join-Path $script:UpdateDir ('.lock-compatibility-owner.' + [guid]::NewGuid().ToString('N') + '.tmp')
            $nonce = [guid]::NewGuid().ToString('N')
            [IO.File]::WriteAllText($ownerTemporary, "pid=$PID`nidentity=$identity`nnonce=$nonce`n", $script:Utf8)
            [IO.File]::WriteAllText($generationTemporary, "$nonce`n", $script:Utf8)
            $compatibilityOwner = [ordered]@{ pid = $PID; token = $nonce; startedAt = [DateTimeOffset]::UtcNow.ToString('o') }
            [IO.File]::WriteAllText($compatibilityTemporary, (($compatibilityOwner | ConvertTo-Json -Compress) + "`n"), $script:Utf8)
            try {
                New-Item -ItemType Directory -Path $script:LockPath -ErrorAction Stop | Out-Null
                $created = $true
                $createdIdentity = Get-UpdateLockDirectoryIdentity $script:LockPath
                Invoke-UpdateLockTestPause 'AFTER_MKDIR'
                if (-not $createdIdentity -or (Get-UpdateLockDirectoryIdentity $script:LockPath) -ne $createdIdentity) {
                    throw 'update lock directory changed during publication'
                }
                if (Test-Path -LiteralPath (Join-Path $script:LockPath 'owner.json') -PathType Leaf) {
                    throw 'legacy update lock owner appeared during publication'
                }
                Publish-UpdateLockFile $generationTemporary (Join-Path $script:LockPath 'generation')
                if ((Get-UpdateLockDirectoryIdentity $script:LockPath) -ne $createdIdentity -or
                        (Get-UpdateLockGeneration $script:LockPath) -ne $nonce) { throw 'update lock generation publication changed' }
                Publish-UpdateLockFile $ownerTemporary $ownerFile
                Publish-UpdateLockFile $compatibilityTemporary (Join-Path $script:LockPath 'owner.json')
                if ((Get-UpdateLockDirectoryIdentity $script:LockPath) -ne $createdIdentity -or
                        (Get-UpdateLockField $ownerFile 'nonce') -ne $nonce -or
                        (Get-UpdateCompatibilityOwnerToken $script:LockPath) -ne $nonce -or
                        @(Get-UpdateLockBarriers).Count -gt 0) {
                    throw 'update lock ownership publication changed'
                }
                Remove-Item -LiteralPath $ownerTemporary, $generationTemporary, $compatibilityTemporary -Force -ErrorAction SilentlyContinue
                $script:LockToken = $nonce
                Invoke-UpdateLockTestPause 'AFTER_PUBLISH'
                if ((Get-UpdateLockDirectoryIdentity $script:LockPath) -ne $createdIdentity -or
                        (Get-UpdateLockGeneration $script:LockPath) -ne $nonce -or
                        (Get-UpdateCompatibilityOwnerToken $script:LockPath) -ne $nonce -or
                        @(Get-UpdateLockBarriers).Count -gt 0) {
                    if (Recover-OwnedUpdateLock $nonce) { return }
                    $script:LockToken = $null
                    Start-Sleep -Milliseconds 20
                    continue
                }
                return
            } catch {
                if ($created -and $createdIdentity -and
                        (Get-UpdateLockDirectoryIdentity $script:LockPath) -eq $createdIdentity) {
                    if (-not (Remove-UpdateLockGeneration $nonce)) { [void] (Remove-IncompleteUpdateLock) }
                }
            } finally {
                Remove-Item -LiteralPath $ownerTemporary, $generationTemporary, $compatibilityTemporary -Force -ErrorAction SilentlyContinue
            }
        }
        $age = Get-UpdateLockAge $script:LockPath
        $observedNonce = Get-UpdateLockField $ownerFile 'nonce'
        if ($observedNonce) {
            if ($age -ge 2 -and -not (Test-UpdateLockOwnerCurrent $ownerFile)) { [void] (Remove-UpdateLockGeneration $observedNonce) }
        } elseif ((Get-UpdateLockGeneration $script:LockPath) -and $age -ge 2) {
            [void] (Remove-UpdateLockGeneration (Get-UpdateLockGeneration $script:LockPath))
        } elseif ($age -ge 300 -and -not (Test-LegacyUpdateLockOwnerAlive $script:LockPath) -and
                (Test-Path -LiteralPath $script:LockPath -PathType Container)) {
            $legacy = "$($script:LockPath).quarantine.legacy.$PID.$([guid]::NewGuid().ToString('N'))"
            try { Move-Item -LiteralPath $script:LockPath -Destination $legacy -ErrorAction Stop }
            catch { $legacy = '' }
            if ($legacy) {
                if ((Get-UpdateLockGeneration $legacy) -or (Get-UpdateLockField (Join-Path $legacy 'owner') 'nonce')) {
                    [void] (Restore-UpdateLockBarrier $legacy)
                } else { Remove-UpdateLockDirectory $legacy }
            }
        }
        Start-Sleep -Milliseconds 20
    }
    throw 'another Claudex update is already running; try again when it finishes'
}

function Release-UpdateLock {
    $nonce = $script:LockToken
    if (-not $nonce) { return }
    [void] (Remove-UpdateLockGeneration $nonce)
    $script:LockToken = $null
}

function Assert-AllowedUri([Uri] $Uri) {
    if ($Uri.Scheme -ne 'https') { throw "refusing non-HTTPS update URL: $Uri" }
    if ($Uri.IsDefaultPort -eq $false -and $Uri.Port -ne 443) { throw "refusing non-standard update URL port: $Uri" }
    if ($Uri.UserInfo) { throw "refusing update URL containing credentials: $Uri" }
    if ($Uri.Host.ToLowerInvariant() -notin $script:AllowedDownloadHosts) {
        throw "refusing update URL outside the GitHub allowlist: $($Uri.Host)"
    }
}

function Receive-HttpsFile(
    [Uri] $Uri,
    [string] $Destination,
    [long] $MaximumBytes,
    [int] $TimeoutSeconds,
    [string] $Accept = 'application/octet-stream'
) {
    if ($env:CLAUDEX_TEST_MODE -eq '1' -and $env:CLAUDEX_TEST_UPDATE_FIXTURE_DIR) {
        Assert-AllowedUri $Uri
        if ($env:CLAUDEX_TEST_UPDATE_REQUEST_LOG) {
            $authorized = if (Get-AuthorizationHeader $Uri) { 'authorized ' } else { '' }
            [IO.File]::AppendAllText($env:CLAUDEX_TEST_UPDATE_REQUEST_LOG, "$authorized$($Uri.AbsoluteUri)`n", $script:Utf8)
        }
        if ($env:CLAUDEX_TEST_UPDATE_OFFLINE -eq '1') { throw 'No such host is known.' }
        if ($Uri.Host -eq 'api.github.com' -and $env:CLAUDEX_TEST_UPDATE_API_STATUS) {
            throw "GitHub returned HTTP $($env:CLAUDEX_TEST_UPDATE_API_STATUS) for $Uri"
        }
        $leaf = [IO.Path]::GetFileName($Uri.AbsolutePath)
        if ($leaf -eq 'latest') { $leaf = 'latest.json' }
        $source = Join-Path $env:CLAUDEX_TEST_UPDATE_FIXTURE_DIR $leaf
        if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "update test fixture is missing $leaf" }
        if ((Get-Item -LiteralPath $source).Length -gt $MaximumBytes) { throw "update download exceeds the $MaximumBytes byte limit" }
        Copy-Item -LiteralPath $source -Destination $Destination -ErrorAction Stop
        return
    }
    Add-Type -AssemblyName System.Net.Http
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $current = $Uri
    for ($redirect = 0; $redirect -le 5; $redirect++) {
        Assert-AllowedUri $current
        $handler = New-Object Net.Http.HttpClientHandler
        $handler.AllowAutoRedirect = $false
        $client = New-Object Net.Http.HttpClient($handler)
        $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSeconds)
        $request = New-Object Net.Http.HttpRequestMessage([Net.Http.HttpMethod]::Get, $current)
        $cancellation = New-Object Threading.CancellationTokenSource
        $cancellation.CancelAfter([TimeSpan]::FromSeconds($TimeoutSeconds))
        [void]$request.Headers.TryAddWithoutValidation('User-Agent', 'Claudex-Self-Updater/1')
        [void]$request.Headers.TryAddWithoutValidation('Accept', $Accept)
        # Never forward an API credential to a release-object redirect host.
        $authorization = Get-AuthorizationHeader $current
        if ($authorization) { [void]$request.Headers.TryAddWithoutValidation('Authorization', $authorization) }
        $response = $null
        try {
            $response = $client.SendAsync($request, [Net.Http.HttpCompletionOption]::ResponseHeadersRead, $cancellation.Token).GetAwaiter().GetResult()
            $statusCode = [int]$response.StatusCode
            if ($statusCode -in @(301, 302, 303, 307, 308)) {
                if ($redirect -eq 5 -or $null -eq $response.Headers.Location) { throw 'too many or invalid update download redirects' }
                $current = [Uri]::new($current, $response.Headers.Location)
                continue
            }
            if (-not $response.IsSuccessStatusCode) { throw "GitHub returned HTTP $statusCode for $current" }
            if ($response.Content.Headers.ContentLength -and [long]$response.Content.Headers.ContentLength -gt $MaximumBytes) {
                throw "update download exceeds the $MaximumBytes byte limit"
            }
            $inputStream = $response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
            $outputStream = $null
            try {
                $outputStream = New-Object IO.FileStream($Destination, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
                $buffer = New-Object byte[] 65536
                [long]$total = 0
                while (($read = $inputStream.ReadAsync($buffer, 0, $buffer.Length, $cancellation.Token).GetAwaiter().GetResult()) -gt 0) {
                    $total += $read
                    if ($total -gt $MaximumBytes) { throw "update download exceeds the $MaximumBytes byte limit" }
                    $outputStream.Write($buffer, 0, $read)
                }
                $outputStream.Flush()
            } finally {
                if ($null -ne $outputStream) { $outputStream.Dispose() }
                if ($null -ne $inputStream) { $inputStream.Dispose() }
            }
            return
        } finally {
            if ($null -ne $response) { $response.Dispose() }
            $cancellation.Dispose()
            $request.Dispose()
            $client.Dispose()
            $handler.Dispose()
        }
    }
    throw 'too many update download redirects'
}

# Return the absolute target of one HTTPS redirect without following it.
function Get-HttpsRedirectLocation([Uri] $Uri, [int] $TimeoutSeconds) {
    Assert-AllowedUri $Uri
    if ($env:CLAUDEX_TEST_MODE -eq '1' -and $env:CLAUDEX_TEST_UPDATE_FIXTURE_DIR) {
        if ($env:CLAUDEX_TEST_UPDATE_REQUEST_LOG) {
            [IO.File]::AppendAllText($env:CLAUDEX_TEST_UPDATE_REQUEST_LOG, "$($Uri.AbsoluteUri)`n", $script:Utf8)
        }
        if ($env:CLAUDEX_TEST_UPDATE_OFFLINE -eq '1') { throw 'No such host is known.' }
        $source = Join-Path $env:CLAUDEX_TEST_UPDATE_FIXTURE_DIR 'latest-redirect.txt'
        if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "GitHub returned HTTP 404 for $Uri" }
        return ([IO.File]::ReadAllText($source)).Trim()
    }
    Add-Type -AssemblyName System.Net.Http
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $handler = New-Object Net.Http.HttpClientHandler
    $handler.AllowAutoRedirect = $false
    $client = New-Object Net.Http.HttpClient($handler)
    $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSeconds)
    $request = New-Object Net.Http.HttpRequestMessage([Net.Http.HttpMethod]::Get, $Uri)
    [void]$request.Headers.TryAddWithoutValidation('User-Agent', 'Claudex-Self-Updater/1')
    $response = $null
    try {
        $response = $client.SendAsync($request, [Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        $statusCode = [int]$response.StatusCode
        if ($statusCode -notin @(301, 302, 303, 307, 308) -or $null -eq $response.Headers.Location) {
            throw "GitHub returned HTTP $statusCode for $Uri"
        }
        return ([Uri]::new($Uri, $response.Headers.Location)).AbsoluteUri
    } finally {
        if ($null -ne $response) { $response.Dispose() }
        $request.Dispose()
        $client.Dispose()
        $handler.Dispose()
    }
}

function Get-Receipt {
    $receipt = Read-JsonFile $script:ReceiptPath
    if ($null -eq $receipt) { throw "installation receipt is missing: $($script:ReceiptPath)" }
    $repository = Get-PropertyValue $receipt @('repository')
    if ([string]$repository -cne $script:Repository -and [string]$repository -cne $script:LegacyReceiptRepository) {
        throw 'installation receipt names an untrusted release repository'
    }
    $binDir = Get-PropertyValue $receipt @('binDir')
    if ([string]::IsNullOrWhiteSpace([string]$binDir) -or -not [IO.Path]::IsPathRooted([string]$binDir)) {
        throw 'installation receipt does not contain a valid absolute launcher directory'
    }
    return $receipt
}

function Get-PropertyValue($Object, [string[]] $Names) {
    if ($null -eq $Object) { return $null }
    foreach ($name in $Names) {
        $property = $Object.PSObject.Properties[$name]
        if ($null -ne $property -and -not [string]::IsNullOrWhiteSpace([string]$property.Value)) { return $property.Value }
    }
    return $null
}

function Get-InstalledVersion($Receipt) {
    $value = Get-PropertyValue $Receipt @('version', 'currentVersion', 'installedVersion')
    if ($null -eq $value) { throw 'installation receipt does not contain an installed version' }
    return ConvertTo-StableVersion ([string]$value) 'installed version'
}

function Get-ReceiptManager($Receipt) {
    $candidate = Get-PropertyValue $Receipt @('packageManager', 'manager', 'installMethod', 'method', 'distribution')
    if ($candidate -isnot [string]) {
        $candidate = Get-PropertyValue $candidate @('manager', 'type', 'name')
    }
    if ($null -eq $candidate) { throw 'installation receipt does not contain an install method' }
    switch -Regex (([string]$candidate).Trim().ToLowerInvariant()) {
        '^(brew|homebrew)$' { return 'homebrew' }
        '^scoop$' { return 'scoop' }
        '^(winget|windows-package-manager)$' { return 'winget' }
        '^git$' { return 'git' }
        '^(archive|source|direct|release)$' { return 'archive' }
        default { throw "unsupported install method in receipt: $candidate" }
    }
}

# The public release page redirect names the same latest stable release and is
# not subject to the unauthenticated API quota (HTTP 403 or 429). It is only a
# fallback: assets are still verified against the release SHA256SUMS.
function Get-LatestReleaseFromRedirect {
    $prefix = "https://github.com/$($script:Repository)/releases/tag/"
    try {
        $location = Get-HttpsRedirectLocation ([Uri]"https://github.com/$($script:Repository)/releases/latest") 20
    } catch {
        throw 'could not reach GitHub to check for a stable release (offline or rate limited); will retry later'
    }
    if (-not $location.StartsWith($prefix, [StringComparison]::Ordinal)) { throw 'GitHub latest release redirect did not name a release tag' }
    $tag = $location.Substring($prefix.Length)
    if (-not $tag.StartsWith('v', [StringComparison]::Ordinal)) { throw "latest release tag is not a stable semantic version: $tag" }
    $version = ConvertTo-StableVersion $tag.Substring(1) 'latest release tag'
    $zipName = "claudex-$($version.Text)-windows.zip"
    $base = "https://github.com/$($script:Repository)/releases/download/v$($version.Text)/"
    return [pscustomobject]@{
        Version = $version
        ZipName = $zipName
        ZipUri = [Uri]($base + $zipName)
        ChecksumsUri = [Uri]($base + 'SHA256SUMS')
        PublishedAt = ''
    }
}

function Get-LatestRelease {
    $temporary = Join-Path ([IO.Path]::GetTempPath()) ('claudex-release-' + [guid]::NewGuid().ToString('N') + '.json')
    $release = $null
    $apiReached = $false
    try {
        try {
            Receive-HttpsFile ([Uri]"https://api.github.com/repos/$($script:Repository)/releases/latest") $temporary 2097152 20 'application/vnd.github+json'
            $apiReached = $true
        } catch { $apiReached = $false }
        if ($apiReached) { $release = Get-Content -LiteralPath $temporary -Raw | ConvertFrom-Json }
    } finally {
        Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue
    }
    if (-not $apiReached) { return Get-LatestReleaseFromRedirect }
    if ($null -eq $release -or $release.draft -eq $true -or $release.prerelease -eq $true) {
        throw 'GitHub latest release is not a published stable release'
    }
    $tag = [string]$release.tag_name
    if ($tag.StartsWith('v')) { $tag = $tag.Substring(1) }
    $version = ConvertTo-StableVersion $tag 'latest release tag'
    $zipName = "claudex-$($version.Text)-windows.zip"
    $requiredNames = @($zipName, 'SHA256SUMS')
    $seenNames = @{}
    foreach ($asset in @($release.assets)) {
        $name = [string]$asset.name
        if ($name -in $requiredNames) {
            if ($seenNames.ContainsKey($name)) { throw "release contains duplicate asset: $name" }
            $seenNames[$name] = $true
        }
    }
    foreach ($name in $requiredNames) {
        if (-not $seenNames.ContainsKey($name)) { throw "release is missing required asset: $name" }
    }
    # Download through the public release URLs, as Unix does. API asset URLs
    # spend the rate limited API quota on every download. Every hop is still
    # checked against the allowlist and the archive against SHA256SUMS.
    $base = "https://github.com/$($script:Repository)/releases/download/v$($version.Text)/"
    return [pscustomobject]@{
        Version = $version
        ZipName = $zipName
        ZipUri = [Uri]($base + $zipName)
        ChecksumsUri = [Uri]($base + 'SHA256SUMS')
        PublishedAt = [string]$release.published_at
    }
}

function New-State($OldState, [hashtable] $Changes) {
    $result = [ordered]@{}
    if ($null -ne $OldState) {
        foreach ($property in $OldState.PSObject.Properties) { $result[$property.Name] = $property.Value }
    }
    foreach ($name in $Changes.Keys) { $result[$name] = $Changes[$name] }
    return $result
}

# A failed release stays recorded while it and the latest release are newer
# than the installed version, so the launcher can still report it after a
# later check; otherwise it is settled.
function Get-UpdateInterval {
    $interval = 86400
    if ($env:CLAUDEX_UPDATE_INTERVAL_SECONDS) {
        $parsed = 0
        if (-not [int]::TryParse($env:CLAUDEX_UPDATE_INTERVAL_SECONDS, [ref]$parsed) -or $parsed -lt 3600 -or $parsed -gt 2592000) {
            throw 'CLAUDEX_UPDATE_INTERVAL_SECONDS must be from 3600 to 2592000'
        }
        $interval = $parsed
    }
    return $interval
}

# pendingVersion names a release the package manager did not offer yet. It
# is kept while that release is still the newest one and retried at the
# normal interval instead of at every launch.
function Record-CheckSuccess($State, $CurrentVersion, $Release, [string] $PendingVersion = '', [hashtable] $ExtraChanges = $null) {
    $now = Get-UnixTime
    $interval = Get-UpdateInterval
    $pending = $PendingVersion
    if (-not $pending -and (Compare-StableVersion $Release.Version $CurrentVersion) -gt 0 -and
            [string](Get-PropertyValue $State @('pendingVersion')) -ceq $Release.Version.Text) {
        $pending = $Release.Version.Text
    }
    $changes = @{
        schemaVersion = 1
        currentVersion = $CurrentVersion.Text
        latestVersion = $Release.Version.Text
        lastCheckAt = $now
        nextCheckAt = $now + $interval
        consecutiveFailures = 0
        lastError = $null
        pendingVersion = $(if ($pending) { $pending } else { $null })
    }
    $keepFailed = $false
    $failedText = [string] (Get-PropertyValue $State @('lastFailedVersion'))
    if ($failedText -and (Compare-StableVersion $Release.Version $CurrentVersion) -gt 0) {
        try { $keepFailed = (Compare-StableVersion (ConvertTo-StableVersion $failedText 'failed version') $CurrentVersion) -gt 0 }
        catch { $keepFailed = $false }
    }
    if (-not $keepFailed) {
        $changes.lastFailedVersion = $null
        $changes.lastFailedError = $null
    }
    if ($null -ne $ExtraChanges) {
        foreach ($key in $ExtraChanges.Keys) { $changes[$key] = $ExtraChanges[$key] }
    }
    Write-JsonAtomic $script:StatePath (New-State $State $changes)
}

# A failure while applying a known release also records that version and its
# reason, so the launcher can tell the user which update failed and why. Check
# failures keep any earlier failed version and reason; lastError may then
# describe an unrelated check failure.
function Record-CheckFailure($State, [string] $Message, [string] $FailedVersion = '') {
    $now = Get-UnixTime
    $failures = 1
    $failureProperty = if ($null -ne $State) { $State.PSObject.Properties['consecutiveFailures'] } else { $null }
    if ($null -ne $failureProperty) {
        [void][int]::TryParse([string]$failureProperty.Value, [ref]$failures)
        $failures = [Math]::Min(16, [Math]::Max(0, $failures) + 1)
    }
    $power = [Math]::Min(5, $failures - 1)
    $delay = [Math]::Min(86400, 3600 * [Math]::Pow(2, $power)) + (Get-Random -Minimum 0 -Maximum 301)
    $changes = @{
        schemaVersion = 1
        lastCheckAt = $now
        nextCheckAt = $now + [int]$delay
        consecutiveFailures = $failures
        lastError = $Message
    }
    if ($FailedVersion) {
        $changes.lastFailedVersion = $FailedVersion
        $changes.lastFailedError = $Message
    }
    Write-JsonAtomic $script:StatePath (New-State $State $changes)
}

function Test-BackgroundCheckDeferred($State, [switch] $ApplyMode) {
    if (-not $script:IsBackground -or $null -eq $State) { return $false }
    $now = Get-UnixTime
    [long]$failures = 0
    $failureProperty = $State.PSObject.Properties['consecutiveFailures']
    if ($null -ne $failureProperty) { [void][long]::TryParse([string]$failureProperty.Value, [ref]$failures) }
    if ($failures -gt 0) {
        # After a failure the backoff deadline alone decides the retry.
        $nextProperty = $State.PSObject.Properties['nextCheckAt']
        if ($null -eq $nextProperty) { return $false }
        [long]$next = 0
        return [long]::TryParse([string]$nextProperty.Value, [ref]$next) -and $next -gt $now
    }
    if ($ApplyMode) {
        # A newer release that a notify mode check recorded is installed at
        # once after switching to on, unless the package manager did not
        # offer it yet.
        $known = [string](Get-PropertyValue $State @('latestVersion'))
        $pending = [string](Get-PropertyValue $State @('pendingVersion'))
        if ($known -and $known -cne $pending) {
            try {
                $installed = Get-InstalledVersion (Get-Receipt)
                if ((Compare-StableVersion (ConvertTo-StableVersion $known 'recorded release') $installed) -gt 0) { return $false }
            } catch { }
        }
    }
    # Otherwise the current interval counts from the last check, so a
    # shortened CLAUDEX_UPDATE_INTERVAL_SECONDS applies without waiting out a
    # stored next check time.
    $lastProperty = $State.PSObject.Properties['lastCheckAt']
    [long]$last = 0
    if ($null -eq $lastProperty -or -not [long]::TryParse([string]$lastProperty.Value, [ref]$last)) { return $false }
    return ($now - $last) -lt (Get-UpdateInterval)
}

function Get-ExpectedChecksum([string] $ChecksumPath, [string] $AssetName) {
    $escaped = [regex]::Escape($AssetName)
    $matches = [regex]::Matches([IO.File]::ReadAllText($ChecksumPath), "(?m)^([0-9A-Fa-f]{64})[ `t]+[*]?$escaped`r?$")
    if ($matches.Count -ne 1) { throw "SHA256SUMS must contain exactly one checksum for $AssetName" }
    return $matches[0].Groups[1].Value.ToLowerInvariant()
}

function Assert-SafeZip([string] $Archive, [string] $ExpectedRoot) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::OpenRead($Archive)
    try {
        if ($zip.Entries.Count -lt 1 -or $zip.Entries.Count -gt 10000) { throw 'release archive has an unsafe entry count' }
        [long]$expandedBytes = 0
        $seenPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($entry in $zip.Entries) {
            $name = $entry.FullName.Replace('\', '/')
            if (-not $name -or $name.StartsWith('/') -or $name.StartsWith('\') -or $name.Contains([char]0) -or $name -cmatch '^[A-Za-z]:' -or $name.Contains(':')) {
                throw "release archive contains an unsafe path: $name"
            }
            $segments = @($name.TrimEnd('/').Split('/'))
            if ($segments.Count -lt 1 -or $segments[0] -cne $ExpectedRoot -or $segments -contains '' -or $segments -contains '..' -or $segments -contains '.') {
                throw "release archive escapes its expected root: $name"
            }
            foreach ($segment in $segments) {
                if ($segment.EndsWith('.') -or $segment.EndsWith(' ')) { throw "release archive contains a Windows-ambiguous path: $name" }
                $deviceStem = $segment.Split('.')[0]
                if ([regex]::IsMatch($deviceStem, '^(?:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$', [Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [Text.RegularExpressions.RegexOptions]::CultureInvariant)) { throw "release archive contains a reserved Windows path: $name" }
            }
            $collisionKey = $name.TrimEnd('/')
            if (-not $seenPaths.Add($collisionKey)) { throw "release archive contains a duplicate or case-colliding path: $name" }
            [uint32]$attributes = [BitConverter]::ToUInt32([BitConverter]::GetBytes([int]$entry.ExternalAttributes), 0)
            $unixType = (($attributes -shr 16) -band 0xF000)
            if ($unixType -eq 0xA000) { throw "release archive contains a symbolic link: $name" }
            if ($unixType -notin @(0, 0x4000, 0x8000)) { throw "release archive contains an unsupported Unix file type: $name" }
            $expandedBytes += [long]$entry.Length
            if ($expandedBytes -gt 1073741824) { throw 'release archive expands beyond the 1 GiB safety limit' }
        }
    } finally {
        $zip.Dispose()
    }
}

function ConvertTo-NativeArgument([string] $Value) {
    if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') { return $Value }
    $builder = New-Object Text.StringBuilder
    [void]$builder.Append('"')
    $slashes = 0
    foreach ($character in $Value.ToCharArray()) {
        if ($character -eq '\') { $slashes++; continue }
        if ($character -eq '"') {
            [void]$builder.Append(('\' * (($slashes * 2) + 1)))
            [void]$builder.Append('"')
        } else {
            if ($slashes) { [void]$builder.Append(('\' * $slashes)) }
            [void]$builder.Append($character)
        }
        $slashes = 0
    }
    if ($slashes) { [void]$builder.Append(('\' * ($slashes * 2))) }
    [void]$builder.Append('"')
    return $builder.ToString()
}

function ConvertTo-CmdArgument([string] $Value) {
    if ($null -eq $Value) { $Value = '' }
    # Preserve ordinary batch arguments exactly as direct invocation would;
    # some portable shims compare %1 rather than %~1. Values outside this
    # deliberately narrow safe alphabet remain quoted, with percent expansion
    # neutralized and delayed expansion disabled by the caller. On a command
    # line cmd does not collapse %%, so write a literal percent as %%cd:~,%:
    # the first % stays literal and the empty substring of %cd% expands to
    # nothing, which also stops a following %NAME% from expanding. This
    # matches the launcher's ConvertTo-CmdArgument.
    if ($Value -cmatch '^[A-Za-z0-9_@.+,=/:\-]+$') { return $Value }
    return '"' + $Value.Replace('%', '%%cd:~,%').Replace('"', '""') + '"'
}

function Invoke-BoundedProcess([string] $Executable, [string[]] $Arguments, [int] $TimeoutSeconds, [switch] $CaptureOutput) {
    $nativeArguments = @($Arguments | ForEach-Object { ConvertTo-NativeArgument ([string] $_) })
    $argumentLine = $nativeArguments -join ' '
    $fileName = $Executable
    if ([IO.Path]::GetExtension($Executable) -in @('.cmd', '.bat')) {
        $fileName = if ($env:ComSpec) { $env:ComSpec } else { 'cmd.exe' }
        $cmdArguments = @($Arguments | ForEach-Object { ConvertTo-CmdArgument ([string] $_) }) -join ' '
        $inner = (ConvertTo-CmdArgument $Executable) + $(if ($cmdArguments) { " $cmdArguments" } else { '' })
        # cmd /S requires one additional pair of quotes around a command whose
        # executable path is itself quoted.
        $argumentLine = '/d /s /v:off /c "' + $inner + '"'
    }
    $startInfo = New-Object Diagnostics.ProcessStartInfo
    $startInfo.FileName = $fileName
    $startInfo.Arguments = $argumentLine
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $process = New-Object Diagnostics.Process
    $process.StartInfo = $startInfo
    try {
        if (-not $process.Start()) { throw 'update command could not be started' }
        try { $process.StandardInput.Close() } catch { }
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            if ($env:OS -eq 'Windows_NT') {
                try { & "$env:SystemRoot\System32\taskkill.exe" /PID $process.Id /T /F *> $null } catch { }
            }
            try { $process.Kill() } catch { }
            throw "update command timed out after $TimeoutSeconds seconds"
        }
        $process.WaitForExit()
        $output = $stdoutTask.GetAwaiter().GetResult()
        $errorOutput = $stderrTask.GetAwaiter().GetResult()
        if (-not $CaptureOutput -and -not $script:IsBackground -and $output) { [Console]::Out.Write($output) }
        if (-not $CaptureOutput -and -not $script:IsBackground -and $errorOutput) { [Console]::Error.Write($errorOutput) }
        if ($process.ExitCode -ne 0) {
            $firstErr = ''
            if ($errorOutput) {
                $firstErr = ($errorOutput -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
                if ($firstErr -and $firstErr.Length -gt 240) { $firstErr = $firstErr.Substring(0, 240) }
            }
            if ($firstErr) { throw "update command exited with code $($process.ExitCode): $firstErr" }
            throw "update command exited with code $($process.ExitCode)"
        }
        if ($CaptureOutput) { return $output.Trim() }
    } finally {
        $process.Dispose()
    }
}

function Test-PathWithin([string] $Path, [string] $Directory) {
    $fullPath = [IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
    $fullDirectory = [IO.Path]::GetFullPath($Directory).TrimEnd('\', '/')
    $comparison = if ($env:OS -eq 'Windows_NT') { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    return $fullPath.Equals($fullDirectory, $comparison) -or
        $fullPath.StartsWith(($fullDirectory + [IO.Path]::DirectorySeparatorChar), $comparison)
}

function Find-ManagerWrapper($Receipt) {
    $excluded = @(
        [string](Get-PropertyValue $Receipt @('binDir')),
        (Join-Path $script:ConfigDir 'package-bin')
    )
    foreach ($command in @(Get-Command claudex -All -ErrorAction SilentlyContinue)) {
        $source = [string]$command.Source
        if (-not $source -or -not (Test-Path -LiteralPath $source -PathType Leaf)) { continue }
        $isExcluded = $false
        foreach ($directory in $excluded) { if ($directory -and (Test-PathWithin $source $directory)) { $isExcluded = $true; break } }
        if (-not $isExcluded) { return $source }
    }
    throw 'the package manager completed but its public Claudex wrapper was not found in PATH'
}

function Invoke-PackageWrapper([string] $Wrapper, [string[]] $Arguments, [switch] $CaptureOutput) {
    if ([IO.Path]::GetExtension($Wrapper) -eq '.ps1') {
        $powerShell = if (Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue) { (Get-Command pwsh -CommandType Application).Source } else { (Get-Command powershell.exe -CommandType Application -ErrorAction Stop).Source }
        $allArguments = @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Wrapper) + $Arguments
        return Invoke-BoundedProcess $powerShell $allArguments 600 -CaptureOutput:$CaptureOutput
    }
    return Invoke-BoundedProcess $Wrapper $Arguments 600 -CaptureOutput:$CaptureOutput
}

function Get-NativeCommand([string[]] $Names) {
    foreach ($name in $Names) {
        $command = Get-Command $name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($command) { return $command.Source }
    }
    return $null
}

function Get-PowerShellScriptCommand([string] $Name) {
    $command = Get-Command $Name -CommandType ExternalScript -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($command -and [IO.Path]::GetExtension($command.Source) -eq '.ps1') { return $command.Source }
    return $null
}

function Get-ManagerPackage($Receipt, [string] $Default) {
    $candidate = Get-PropertyValue $Receipt @('packageName', 'formula', 'bucketPackage', 'wingetId', 'id')
    $packageProperty = $Receipt.PSObject.Properties['package']
    if ($null -eq $candidate -and $null -ne $packageProperty) {
        if ($packageProperty.Value -is [string]) { $candidate = $packageProperty.Value }
        else { $candidate = Get-PropertyValue $packageProperty.Value @('name', 'id') }
    }
    if ([string]::IsNullOrWhiteSpace([string]$candidate)) { return $Default }
    $candidate = [string]$candidate
    if ($candidate -cnotmatch '^[A-Za-z0-9@._/+:-]+$') { throw 'installation receipt contains an unsafe package name' }
    return $candidate
}

# A tap or bucket added before the move to BeamoTech may still fetch from the
# former BeamoINT owner, a GitHub name the project no longer controls. Refuse
# to update through it and name the documented repair, as on Unix.
function Get-GitOriginUrl([string] $Directory) {
    $git = Get-NativeCommand @('git')
    if (-not $git -or -not (Test-Path -LiteralPath $Directory -PathType Container)) { return '' }
    try { return [string](Invoke-BoundedProcess $git @('-C', $Directory, 'config', '--get', 'remote.origin.url') 60 -CaptureOutput) }
    catch { return '' }
}

function Test-LegacyOrigin([string] $Url) {
    return [regex]::IsMatch($Url, 'github\.com[/:]beamoint/', [Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [Text.RegularExpressions.RegexOptions]::CultureInvariant)
}

function Assert-HomebrewTapsTrusted([string] $Brew) {
    $taps = ''
    try { $taps = [string](Invoke-BoundedProcess $Brew @('tap') 60 -CaptureOutput) } catch { $taps = '' }
    foreach ($tap in @($taps -split '\s+' | Where-Object { $_ -in @('beamotech/tap', 'beamoint/tap') })) {
        $directory = ''
        try { $directory = [string](Invoke-BoundedProcess $Brew @('--repo', $tap) 60 -CaptureOutput) } catch { $directory = '' }
        $origin = if ($directory) { Get-GitOriginUrl $directory } else { '' }
        if (-not $origin -and $tap -eq 'beamoint/tap') {
            throw 'could not read the remote of the Homebrew tap beamoint/tap, which may still point at the former BeamoINT owner. Run: brew tap --custom-remote beamoint/tap https://github.com/BeamoTech/homebrew-tap'
        }
        if (Test-LegacyOrigin $origin) {
            throw "the Homebrew tap $tap still fetches from the former BeamoINT owner, which the project no longer controls. Run: brew tap --custom-remote $tap https://github.com/BeamoTech/homebrew-tap"
        }
    }
}

function Assert-ScoopBucketsTrusted {
    $scoopRoot = if ($env:SCOOP) { $env:SCOOP } else { Join-Path $env:USERPROFILE 'scoop' }
    $buckets = Join-Path $scoopRoot 'buckets'
    if (-not (Test-Path -LiteralPath $buckets -PathType Container)) { return }
    foreach ($bucket in @(Get-ChildItem -LiteralPath $buckets -Directory -Force -ErrorAction SilentlyContinue)) {
        $origin = Get-GitOriginUrl $bucket.FullName
        if (-not $origin -and $bucket.Name -ieq 'beamoint') {
            throw "could not read the remote of the Scoop bucket $($bucket.Name), which may still point at the former BeamoINT owner. Run: git -C `"$($bucket.FullName)`" remote set-url origin https://github.com/BeamoTech/scoop-bucket"
        }
        if (Test-LegacyOrigin $origin) {
            throw "the Scoop bucket $($bucket.Name) still fetches from the former BeamoINT owner, which the project no longer controls. Run: git -C `"$($bucket.FullName)`" remote set-url origin https://github.com/BeamoTech/scoop-bucket"
        }
    }
}

# Returns the manager name when the manager does not offer the release yet,
# which is recorded as pending rather than as a failed update.
function Invoke-ManagerUpdate([string] $Manager, $Receipt, $Release) {
    switch ($Manager) {
        'homebrew' {
            $managerName = 'Homebrew'
            $command = Get-NativeCommand @('brew.exe', 'brew')
            if (-not $command) { throw 'Homebrew-managed install cannot update because brew is not in PATH' }
            Assert-HomebrewTapsTrusted $command
            $formula = Get-ManagerPackage $Receipt 'beamotech/tap/claudex'
            Invoke-BoundedProcess $command @('upgrade', $formula) 900
        }
        'scoop' {
            $managerName = 'Scoop'
            $command = Get-NativeCommand @('scoop.cmd', 'scoop.exe', 'scoop')
            $scriptCommand = if (-not $command) { Get-PowerShellScriptCommand 'scoop' } else { $null }
            if (-not $command -and -not $scriptCommand) { throw 'Scoop-managed install cannot update because scoop is not in PATH' }
            Assert-ScoopBucketsTrusted
            $package = Get-ManagerPackage $Receipt 'claudex'
            if ($command) { Invoke-BoundedProcess $command @('update', $package) 900 }
            else { Invoke-PackageWrapper $scriptCommand @('update', $package) }
        }
        'winget' {
            # WinGet is not a published Claudex channel. Never invoke it with a
            # package ID the project does not control.
            throw 'WinGet is not a supported Claudex update channel; reinstall Claudex with its bootstrap installer'
        }
        default { throw "unsupported package manager: $Manager" }
    }
    $wrapper = Find-ManagerWrapper $Receipt
    $installedText = Invoke-PackageWrapper $wrapper @('--package-version') -CaptureOutput
    $installedPackageVersion = ConvertTo-StableVersion $installedText 'package-manager wrapper version'
    $packageComparison = Compare-StableVersion $installedPackageVersion $Release.Version
    # Between a GitHub release and the tap or bucket update the manager has
    # nothing newer to install; only that case is pending.
    if ($packageComparison -lt 0) { return $managerName }
    if ($packageComparison -ne 0) {
        throw "package manager reported Claudex $($installedPackageVersion.Text) instead of $($Release.Version.Text); current managed installation was retained"
    }
    Invoke-PackageWrapper $wrapper @('--package-setup')
    $updatedReceipt = Get-Receipt
    $installedReceiptVersion = Get-InstalledVersion $updatedReceipt
    if ((Compare-StableVersion $installedReceiptVersion $Release.Version) -ne 0) {
        throw "package setup receipt reports $($installedReceiptVersion.Text), expected $($Release.Version.Text)"
    }
}

function Invoke-ArchiveUpdate($Receipt, $Release) {
    $temporary = Join-Path ([IO.Path]::GetTempPath()) ('claudex-update-' + [guid]::NewGuid().ToString('N'))
    [IO.Directory]::CreateDirectory($temporary) | Out-Null
    try {
        $archive = Join-Path $temporary $Release.ZipName
        $checksums = Join-Path $temporary 'SHA256SUMS'
        Receive-HttpsFile $Release.ChecksumsUri $checksums 1048576 30
        Receive-HttpsFile $Release.ZipUri $archive 536870912 180
        $expected = Get-ExpectedChecksum $checksums $Release.ZipName
        $actual = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actual -ne $expected) { throw "checksum mismatch for $($Release.ZipName)" }
        $rootName = "claudex-$($Release.Version.Text)"
        Assert-SafeZip $archive $rootName
        $stage = Join-Path $temporary 'stage'
        [IO.Directory]::CreateDirectory($stage) | Out-Null
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [IO.Compression.ZipFile]::ExtractToDirectory($archive, $stage)
        $stagedRoot = Join-Path $stage $rootName
        $installer = Join-Path $stagedRoot 'install.ps1'
        if (-not (Test-Path -LiteralPath $installer -PathType Leaf)) { throw 'verified release archive does not contain install.ps1' }
        if (-not (Test-Path -LiteralPath (Join-Path $stagedRoot 'skill-bridge.cjs') -PathType Leaf)) {
            throw 'verified release archive does not contain skill-bridge.cjs'
        }
        foreach ($psScript in @('install.ps1', 'claudex.ps1', 'codex-session.ps1', 'self-update.ps1', 'statusline.ps1', 'usage-limit.ps1')) {
            $scriptPath = Join-Path $stagedRoot $psScript
            if (Test-Path -LiteralPath $scriptPath -PathType Leaf) {
                $parseTokens = $null
                $parseErrors = $null
                [void] [Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref] $parseTokens, [ref] $parseErrors)
                if ($parseErrors -and $parseErrors.Count -gt 0) {
                    throw "verified release archive script failed syntax validation: $psScript"
                }
            }
        }
        $children = @(Get-ChildItem -LiteralPath $stage -Force)
        if ($children.Count -ne 1 -or -not $children[0].PSIsContainer -or $children[0].Name -ne $rootName) {
            throw 'verified release archive has an unexpected top-level layout'
        }
        foreach ($stagedItem in @(Get-ChildItem -LiteralPath $stagedRoot -Recurse -Force)) {
            if (($stagedItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "verified release archive created a reparse point: $($stagedItem.FullName)"
            }
        }
        $manifestPath = Join-Path $stagedRoot 'package.json'
        if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { throw 'verified release archive does not contain package.json' }
        $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
        if ([string]$manifest.version -cne $Release.Version.Text) { throw 'release archive version does not match its release tag' }
        $powerShell = if (Get-Command pwsh -ErrorAction SilentlyContinue) { (Get-Command pwsh).Source } else { (Get-Command powershell.exe -ErrorAction Stop).Source }
        $binDir = [string](Get-PropertyValue $Receipt @('binDir'))
        $managedPaths = @(
            (Join-Path $binDir 'claudex.ps1'),
            (Join-Path $binDir 'claudex.cmd'),
            (Join-Path $script:ConfigDir 'env'),
            (Join-Path $script:ConfigDir 'cliproxyapi.yaml'),
            (Join-Path $script:ConfigDir 'settings.json'),
            (Join-Path $script:ConfigDir 'statusline.ps1'),
            (Join-Path $script:ConfigDir 'usage-limit.ps1'),
            (Join-Path $script:ConfigDir 'codex-session.ps1'),
            (Join-Path $script:ConfigDir 'preload.cjs'),
            (Join-Path $script:ConfigDir 'skill-bridge.cjs'),
            (Join-Path $script:ConfigDir 'self-update.ps1'),
            (Join-Path $script:ConfigDir 'skills\usage-limit\SKILL.md'),
            $script:ReceiptPath
        )
        $rollbackRoot = Join-Path $temporary 'rollback'
        [IO.Directory]::CreateDirectory($rollbackRoot) | Out-Null
        $rollbackEntries = @()
        $rollbackIndex = 0
        foreach ($managedPath in $managedPaths) {
            $backupPath = Join-Path $rollbackRoot ([string]$rollbackIndex)
            $existed = Test-Path -LiteralPath $managedPath -PathType Leaf
            if ($existed) { Copy-Item -LiteralPath $managedPath -Destination $backupPath -Force }
            $rollbackEntries += [pscustomobject]@{ Path = $managedPath; Backup = $backupPath; Existed = $existed }
            $rollbackIndex++
        }
        # The child inherits every caller-provided variable; these scoped
        # overrides merely select the installer's noninteractive update path.
        # Archive updates remain barred from changing unrelated dependencies,
        # but may install or upgrade Node for the newly required skill bridge.
        $updateEnvironment = @{
            CLAUDEX_INSTALL_METHOD = 'archive'
            CLAUDEX_BIN_DIR = $binDir
            CLAUDEX_SKIP_DEPENDENCY_INSTALL = '1'
            CLAUDEX_ALLOW_NODE_INSTALL = '1'
            CLAUDEX_SKIP_SERVICE_START = '1'
            CLAUDEX_SKIP_CLAUDE_UPDATE = '1'
        }
        $savedEnvironment = @{}
        foreach ($name in $updateEnvironment.Keys) {
            $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
            [Environment]::SetEnvironmentVariable($name, $updateEnvironment[$name], 'Process')
        }
        try {
            try {
                Invoke-BoundedProcess $powerShell @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $installer) 1200
                $updatedReceipt = Get-Receipt
                $installedReceiptVersion = Get-InstalledVersion $updatedReceipt
                if ((Compare-StableVersion $installedReceiptVersion $Release.Version) -ne 0) {
                    throw "installer receipt reports $($installedReceiptVersion.Text), expected $($Release.Version.Text)"
                }
            } catch {
                $installError = $_.Exception.Message
                $rollbackErrors = @()
                foreach ($entry in $rollbackEntries) {
                    try {
                        if ($entry.Existed) {
                            $entryParent = Split-Path $entry.Path -Parent
                            [IO.Directory]::CreateDirectory($entryParent) | Out-Null
                            $stagedRestore = Join-Path $entryParent ('.' + (Split-Path $entry.Path -Leaf) + '.' + [guid]::NewGuid().ToString('N') + '.restore')
                            $restoreBackup = Join-Path $entryParent ('.' + (Split-Path $entry.Path -Leaf) + '.' + [guid]::NewGuid().ToString('N') + '.restore-bak')
                            try {
                                [IO.File]::Copy($entry.Backup, $stagedRestore, $true)
                                if ([IO.File]::Exists($entry.Path)) {
                                    [IO.File]::Replace($stagedRestore, $entry.Path, $restoreBackup, $true)
                                } else {
                                    [IO.File]::Move($stagedRestore, $entry.Path)
                                }
                            } finally {
                                if ([IO.File]::Exists($stagedRestore)) { Remove-Item -LiteralPath $stagedRestore -Force -ErrorAction SilentlyContinue }
                                if ([IO.File]::Exists($restoreBackup)) { Remove-Item -LiteralPath $restoreBackup -Force -ErrorAction SilentlyContinue }
                            }
                        } else {
                            Remove-Item -LiteralPath $entry.Path -Force -ErrorAction SilentlyContinue
                        }
                    } catch { $rollbackErrors += $_.Exception.Message }
                }
                if ($rollbackErrors.Count -gt 0) { throw "$installError; rollback was incomplete: $($rollbackErrors -join '; ')" }
                throw "$installError; restored the previous managed installation"
            }
        } finally {
            foreach ($name in $savedEnvironment.Keys) { [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name], 'Process') }
        }
    } finally {
        Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# An older stable release is never installed; a source checkout ahead of the
# latest release is simply reported as such.
function Get-CheckSummary($Current, $Release) {
    $comparison = Compare-StableVersion $Release.Version $Current
    if ($comparison -gt 0) { return "Claudex $($Release.Version.Text) is available (installed: $($Current.Text)). Run: claudex self-update --apply" }
    if ($comparison -lt 0) { return "Claudex $($Current.Text) is newer than the latest stable release $($Release.Version.Text); nothing to install." }
    return "Claudex $($Current.Text) is up to date."
}

function Invoke-Check {
    if ($script:IsBackground) {
        $preState = $null
        try { $preState = Read-JsonFile $script:StatePath } catch { $preState = $null }
        if (Test-BackgroundCheckDeferred $preState) { return }
    }
    Acquire-UpdateLock
    try {
        $state = $null
        try { $state = Read-JsonFile $script:StatePath } catch { $state = $null }
        if (Test-BackgroundCheckDeferred $state) { return }
        try {
            $receipt = Get-Receipt
            $current = Get-InstalledVersion $receipt
            $release = Get-LatestRelease
            Record-CheckSuccess $state $current $release
            Write-Notice (Get-CheckSummary $current $release)
        } catch {
            # Checks are deliberately quiet while offline or while GitHub is
            # unavailable. The diagnostic and retry deadline remain available
            # through --status without producing a recurring red startup error.
            try { Record-CheckFailure $state $_.Exception.Message } catch { }
            if (-not $script:IsBackground) { throw }
        }
    } finally {
        Release-UpdateLock
    }
}

function Invoke-Apply {
    if ($script:IsBackground) {
        $preState = $null
        try { $preState = Read-JsonFile $script:StatePath } catch { $preState = $null }
        if (Test-BackgroundCheckDeferred $preState -ApplyMode) { return }
    }
    Acquire-UpdateLock
    try {
        $state = $null
        try { $state = Read-JsonFile $script:StatePath } catch { $state = $null }
        if (Test-BackgroundCheckDeferred $state -ApplyMode) { return }
        $applyingVersion = ''
        try {
            $receipt = Get-Receipt
            $current = Get-InstalledVersion $receipt
            $release = Get-LatestRelease
            $comparison = Compare-StableVersion $release.Version $current
            if ($comparison -le 0) {
                Record-CheckSuccess $state $current $release
                Write-Notice (Get-CheckSummary $current $release)
                return
            }
            $applyingVersion = $release.Version.Text
            $manager = Get-ReceiptManager $receipt
            if ($manager -in @('homebrew', 'scoop', 'winget')) {
                $pendingManager = Invoke-ManagerUpdate $manager $receipt $release
                if ($pendingManager) {
                    Record-CheckSuccess $state $current $release $release.Version.Text
                    Write-Notice "$pendingManager does not offer Claudex $($release.Version.Text) yet; Claudex $($current.Text) stays installed and the update will be retried."
                    return
                }
            } else {
                Invoke-ArchiveUpdate $receipt $release
            }
            $appliedAt = Get-UnixTime
            Record-CheckSuccess $state $release.Version $release '' @{
                lastAppliedAt = $appliedAt
                lastAppliedVersion = $release.Version.Text
            }
            Write-Notice "Updated Claudex to $($release.Version.Text). New sessions will use the updated release."
        } catch {
            try { Record-CheckFailure $state $_.Exception.Message $applyingVersion } catch { }
            throw
        }
    } finally {
        Release-UpdateLock
    }
}

function Show-Status {
    $receipt = $null
    $state = $null
    try { $receipt = Read-JsonFile $script:ReceiptPath } catch { }
    try { $state = Read-JsonFile $script:StatePath } catch { }
    $installed = if ($null -ne $receipt) { Get-PropertyValue $receipt @('version', 'currentVersion', 'installedVersion') } else { $null }
    $manager = if ($null -ne $receipt) { Get-ReceiptManager $receipt } else { 'unknown' }
    $latest = Get-PropertyValue $state @('latestVersion')
    $applied = Get-PropertyValue $state @('lastAppliedVersion')
    $failed = Get-PropertyValue $state @('lastFailedVersion')
    $lastCheck = Get-PropertyValue $state @('lastCheckAt')
    $nextCheck = Get-PropertyValue $state @('nextCheckAt')
    $lastError = Get-PropertyValue $state @('lastError')
    $failedError = Get-PropertyValue $state @('lastFailedError')
    [Console]::WriteLine("Installed version: $(if ($installed) { $installed } else { 'unknown' })")
    [Console]::WriteLine("Install method: $manager")
    [Console]::WriteLine("Latest known version: $(if ($latest) { $latest } else { 'unknown' })")
    if ($applied) { [Console]::WriteLine("Last applied: $applied") }
    $pending = Get-PropertyValue $state @('pendingVersion')
    if ($pending -and $pending -eq $latest) { [Console]::WriteLine("Waiting for the package manager to offer: $pending") }
    [Console]::WriteLine("Last checked: $(if ($lastCheck) { Format-UnixTime $lastCheck } else { 'never' })")
    [Console]::WriteLine("Next check: $(if ($nextCheck) { Format-UnixTime $nextCheck } else { 'now' })")
    if ($failed -and $failedError) { [Console]::WriteLine("Last update error ($failed): $failedError") }
    elseif ($lastError -and $failed) { [Console]::WriteLine("Last update error ($failed): $lastError") }
    if ($lastError -and (-not $failed -or ($failedError -and $lastError -ne $failedError))) {
        [Console]::WriteLine("Last update error: $lastError")
    }
}

function Format-UnixTime($Seconds) {
    [long]$value = 0
    if (-not [long]::TryParse([string]$Seconds, [ref]$value) -or $value -le 0) { return [string]$Seconds }
    return ([DateTime]'1970-01-01T00:00:00Z').ToUniversalTime().AddSeconds($value).ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
}

try {
    switch ($PSCmdlet.ParameterSetName) {
        'Check' { Invoke-Check }
        'Apply' { Invoke-Apply }
        'Status' { Show-Status }
        default { throw 'specify exactly one of --check, --apply, or --status' }
    }
} catch {
    if ($script:IsBackground) { exit 0 }
    Write-Failure $_.Exception.Message
    exit 1
}
