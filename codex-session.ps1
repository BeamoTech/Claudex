param(
    [ValidateSet('sync', 'watch', 'login', 'logout', 'status')]
    [string] $Action = 'sync',
    [int] $ParentProcessId = 0,
    [string] $ParentProcessIdentity = '',
    [switch] $BackgroundWatch
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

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

$configDir = if ($env:CLAUDEX_CONFIG_DIR) { $env:CLAUDEX_CONFIG_DIR } else { Join-Path $env:USERPROFILE '.config\claudex' }
$codexHome = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $env:USERPROFILE '.codex' }
$codexAuthFile = if ($env:CLAUDEX_CODEX_SOURCE_AUTH_FILE) { $env:CLAUDEX_CODEX_SOURCE_AUTH_FILE } else { Join-Path $codexHome 'auth.json' }
$bridgeAuthDir = if ($env:CLAUDEX_CODEX_AUTH_DIR) { $env:CLAUDEX_CODEX_AUTH_DIR } else { Join-Path $configDir 'codex-accounts' }
$bridgeAuthFile = Join-Path $bridgeAuthDir 'codex-claudex-managed.json'
$usageCacheDir = Join-Path $configDir 'usage-cache'
$usageAccountFile = Join-Path $configDir 'codex-usage-account'
$usageGenerationFile = Join-Path $configDir 'usage-generation'
$sessionSyncLock = Join-Path $bridgeAuthDir '.codex-session-sync.lock'
# Codex alone refreshes the shared login. The bridge carries no refresh token,
# so Claudex asks Codex to refresh an access token that expires within this
# window, and retries a refresh that did not help only after the retry delay.
$tokenRefreshLock = Join-Path $bridgeAuthDir '.codex-token-refresh.lock'
$tokenRefreshAttemptFile = Join-Path $configDir 'codex-token-refresh-attempt'
$tokenRefreshWindowSeconds = 172800
$tokenRefreshRetrySeconds = 1800
$tokenRefreshTimeoutSeconds = 30
$utf8 = New-Object Text.UTF8Encoding($false)
$isWindowsPlatform = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT
$script:sessionTemporary = ''
$script:sessionSyncToken = ''
$script:sessionSyncOwned = $false
$script:lastSessionSyncFingerprint = ''

function Test-PrivatePathSecurity([string] $Path, [Security.Principal.SecurityIdentifier] $Owner, [Security.AccessControl.InheritanceFlags] $Inheritance) {
    try { $acl = Get-Acl -LiteralPath $Path } catch { return $false }
    if (-not $acl.AreAccessRulesProtected) { return $false }
    if (-not $Owner.Equals($acl.GetOwner([Security.Principal.SecurityIdentifier]))) { return $false }
    $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
    if ($rules.Count -ne 3) { return $false }
    $expected = @{ $Owner.Value = $false; 'S-1-5-18' = $false; 'S-1-5-32-544' = $false }
    foreach ($rule in $rules) {
        $sid = $rule.IdentityReference.Value
        if (-not $expected.ContainsKey($sid) -or $expected[$sid] -or $rule.IsInherited -or
            $rule.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow -or
            $rule.FileSystemRights -ne [Security.AccessControl.FileSystemRights]::FullControl -or
            $rule.InheritanceFlags -ne $Inheritance -or
            $rule.PropagationFlags -ne [Security.AccessControl.PropagationFlags]::None) { return $false }
        $expected[$sid] = $true
    }
    return $true
}

function Protect-PrivatePath([string] $Path, [bool] $Directory) {
    if (-not $isWindowsPlatform) { return }
    $currentSid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $inheritance = if ($Directory) {
        [Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [Security.AccessControl.InheritanceFlags]::ObjectInherit
    } else { [Security.AccessControl.InheritanceFlags]::None }
    # Set-Acl and .NET's SetAccessControl request more than the owner and DACL:
    # once a path already has a protected DACL, which this function creates,
    # they fail with SeSecurityPrivilege for a non elevated user. Leave an
    # already private path untouched, and otherwise apply only the owner and
    # protected DACL with one Win32 call.
    $resolvedPath = (Get-Item -LiteralPath $Path -Force).FullName
    if (Test-PrivatePathSecurity $resolvedPath $currentSid $inheritance) { return }
    $security = if ($Directory) { New-Object Security.AccessControl.DirectorySecurity } else { New-Object Security.AccessControl.FileSecurity }
    $security.SetOwner($currentSid)
    $security.SetAccessRuleProtection($true, $false)
    foreach ($sidValue in @($currentSid.Value, 'S-1-5-18', 'S-1-5-32-544')) {
        $sid = New-Object Security.Principal.SecurityIdentifier($sidValue)
        $rule = New-Object Security.AccessControl.FileSystemAccessRule(
            $sid,
            [Security.AccessControl.FileSystemRights]::FullControl,
            $inheritance,
            [Security.AccessControl.PropagationFlags]::None,
            [Security.AccessControl.AccessControlType]::Allow
        )
        [void] $security.AddAccessRule($rule)
    }
    if (-not ('Claudex.PrivateAcl' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

namespace Claudex
{
    public static class PrivateAcl
    {
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool ConvertStringSecurityDescriptorToSecurityDescriptorW(string sddl, uint revision, out IntPtr descriptor, out uint size);
        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool GetSecurityDescriptorOwner(IntPtr descriptor, out IntPtr owner, out bool defaulted);
        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool GetSecurityDescriptorDacl(IntPtr descriptor, out bool present, out IntPtr dacl, out bool defaulted);
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
        private static extern uint SetNamedSecurityInfoW(string name, int objectType, uint information, IntPtr owner, IntPtr group, IntPtr dacl, IntPtr sacl);
        [DllImport("kernel32.dll")]
        private static extern IntPtr LocalFree(IntPtr memory);

        public static void Apply(string path, string sddl)
        {
            IntPtr descriptor;
            uint size;
            if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl, 1, out descriptor, out size)) throw new Win32Exception(Marshal.GetLastWin32Error());
            try
            {
                IntPtr owner;
                IntPtr dacl;
                bool defaulted;
                bool present;
                if (!GetSecurityDescriptorOwner(descriptor, out owner, out defaulted) || owner == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
                if (!GetSecurityDescriptorDacl(descriptor, out present, out dacl, out defaulted) || !present || dacl == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
                const uint OwnerSecurityInformation = 0x1;
                const uint DaclSecurityInformation = 0x4;
                const uint ProtectedDaclSecurityInformation = 0x80000000;
                uint status = SetNamedSecurityInfoW(path, 1, OwnerSecurityInformation | DaclSecurityInformation | ProtectedDaclSecurityInformation, owner, IntPtr.Zero, dacl, IntPtr.Zero);
                if (status != 0) throw new Win32Exception((int) status);
            }
            finally
            {
                LocalFree(descriptor);
            }
        }
    }
}
'@
    }
    $sections = [Security.AccessControl.AccessControlSections]::Owner -bor [Security.AccessControl.AccessControlSections]::Access
    [Claudex.PrivateAcl]::Apply($resolvedPath, $security.GetSecurityDescriptorSddlForm($sections))
}

function Write-Failure([string] $Message) {
    [Console]::Error.WriteLine("claudex: $Message")
}

# PowerShell finally blocks cover ordinary failures and Ctrl+C unwinding. A
# process-exit hook also removes the tracked secret temp and owned lock when the
# host receives a terminating console/POSIX signal before script cleanup runs.
# Compiled lazily on first lock/temp operation so read-only commands (such as
# `status`) avoid csc.exe startup overhead.
function Initialize-CredentialSyncCleanup {
    if ('Claudex.CredentialSyncCleanup' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using Microsoft.Win32.SafeHandles;
using System.Runtime.InteropServices;

namespace Claudex
{
    public static class CredentialSyncCleanup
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

        private static readonly object Gate = new object();
        private static string temporaryPath = "";
        private static string lockPath = "";
        private static string lockToken = "";

        static CredentialSyncCleanup()
        {
            AppDomain.CurrentDomain.ProcessExit += delegate { Cleanup(); };
            Console.CancelKeyPress += delegate { Cleanup(); };
        }

        public static void TrackTemporary(string path) { lock (Gate) { temporaryPath = path ?? ""; } }
        public static void ClearTemporaryTracking() { lock (Gate) { temporaryPath = ""; } }
        public static void TrackLock(string path, string token) { lock (Gate) { lockPath = path ?? ""; lockToken = token ?? ""; } }
        public static void ClearLockTracking() { lock (Gate) { lockPath = ""; lockToken = ""; } }

        public static string GetDirectoryIdentity(string path)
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

        private static string ReadNonce(string directory)
        {
            try
            {
                string generation = Path.Combine(directory, "generation");
                if (File.Exists(generation))
                {
                    string value = File.ReadAllText(generation).Trim();
                    if (!String.IsNullOrEmpty(value)) return value;
                }
                string owner = Path.Combine(directory, "owner");
                if (!File.Exists(owner)) return "";
                foreach (string line in File.ReadAllLines(owner))
                {
                    if (line.StartsWith("nonce=", StringComparison.Ordinal)) return line.Substring(6);
                }
            }
            catch { }
            return "";
        }

        private static void ReleaseExactGeneration(string path, string nonce)
        {
            if (String.IsNullOrEmpty(path) || String.IsNullOrEmpty(nonce)) return;
            if (!String.Equals(ReadNonce(path), nonce, StringComparison.Ordinal)) return;
            // A release barrier tells contenders not to restore this live
            // owner's generation; the fresh time ages it if the owner dies.
            try { Directory.SetLastWriteTimeUtc(path, DateTime.UtcNow); } catch { }
            string quarantine = path + ".quarantine.release.exit." + Guid.NewGuid().ToString("N");
            try { Directory.Move(path, quarantine); } catch { return; }
            string movedNonce = ReadNonce(quarantine);
            if (String.Equals(movedNonce, nonce, StringComparison.Ordinal))
            {
                try { File.Delete(Path.Combine(quarantine, "owner")); } catch { }
                try { File.Delete(Path.Combine(quarantine, "generation")); } catch { }
                try { Directory.Delete(quarantine, false); } catch { }
                return;
            }
            // Never delete a generation that replaced the exiting process. The
            // quarantine sibling remains an acquisition barrier until the moved
            // generation is restored or recovered by a later contender.
            try { if (!Directory.Exists(path)) Directory.Move(quarantine, path); } catch { }
        }

        public static void Cleanup()
        {
            lock (Gate)
            {
                if (!String.IsNullOrEmpty(temporaryPath))
                {
                    try { File.Delete(temporaryPath); } catch { }
                    temporaryPath = "";
                }
                ReleaseExactGeneration(lockPath, lockToken);
                lockPath = "";
                lockToken = "";
            }
        }
    }
}
'@
}

function Get-LockDirectoryIdentity([string] $Path) {
    if ($isWindowsPlatform) {
        Initialize-CredentialSyncCleanup
        return [Claudex.CredentialSyncCleanup]::GetDirectoryIdentity($Path)
    }
    $stat = Get-Command stat -ErrorAction SilentlyContinue
    if (-not $stat) { return '' }
    $savedErrorPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        foreach ($arguments in @(@('-f', '%d:%i', $Path), @('-c', '%d:%i', $Path))) {
            try {
                $result = @(& $stat.Source @arguments 2>$null)
                if ($LASTEXITCODE -eq 0 -and $result.Count -gt 0 -and -not [string]::IsNullOrWhiteSpace([string] $result[0])) {
                    return ([string] $result[0]).Trim()
                }
            } catch { }
        }
    } finally {
        $ErrorActionPreference = $savedErrorPreference
    }
    return ''
}

function Get-TextFingerprint([string] $Text) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $utf8.GetBytes($Text)
        return [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '').ToLowerInvariant()
    } finally { $sha.Dispose() }
}

function Get-OwnedLockField([string] $OwnerFile, [string] $Field) {
    if (-not (Test-Path -LiteralPath $OwnerFile -PathType Leaf)) { return '' }
    try {
        foreach ($line in [IO.File]::ReadAllLines($OwnerFile)) {
            if ($line.StartsWith($Field + '=', [StringComparison]::Ordinal)) { return $line.Substring($Field.Length + 1) }
        }
    } catch { }
    return ''
}

function Get-LockGenerationNonce([string] $LockDirectory) {
    $generationFile = Join-Path $LockDirectory 'generation'
    if (-not (Test-Path -LiteralPath $generationFile -PathType Leaf)) { return '' }
    try { return [IO.File]::ReadAllText($generationFile).Trim() } catch { return '' }
}

function Get-LegacyLockOwner([string] $OwnerFile) {
    if (-not (Test-Path -LiteralPath $OwnerFile -PathType Leaf)) { return '' }
    try {
        $owner = ([IO.File]::ReadAllText($OwnerFile) -split "`r?`n", 2)[0].Trim()
        if ($owner -match '^\d+\s+\S+$') { return $owner }
    } catch { }
    return ''
}

function Test-LegacyLockOwnerCurrent([string] $OwnerFile) {
    $owner = Get-LegacyLockOwner $OwnerFile
    if (-not $owner) { return $false }
    $ownerPid = 0
    if (-not [int]::TryParse(($owner -split '\s+', 2)[0], [ref] $ownerPid) -or $ownerPid -le 0) { return $false }
    return $null -ne (Get-Process -Id $ownerPid -ErrorAction SilentlyContinue)
}

function Get-LockBarriers([string] $LockDirectory) {
    $parent = Split-Path $LockDirectory -Parent
    $leaf = Split-Path $LockDirectory -Leaf
    if (-not (Test-Path -LiteralPath $parent -PathType Container)) { return @() }
    return @(Get-ChildItem -LiteralPath $parent -Directory -Filter ($leaf + '.quarantine.*') -ErrorAction SilentlyContinue | Sort-Object Name)
}

function Invoke-LockTestPause([string] $Stage, [string] $LockDirectory) {
    if ($env:CLAUDEX_TEST_MODE -ne '1') { return }
    $match = [Environment]::GetEnvironmentVariable('CLAUDEX_TEST_LOCK_MATCH', 'Process')
    if ($match -and -not $LockDirectory.Contains($match)) { return }
    $ready = [Environment]::GetEnvironmentVariable("CLAUDEX_TEST_LOCK_${Stage}_READY", 'Process')
    $continue = [Environment]::GetEnvironmentVariable("CLAUDEX_TEST_LOCK_${Stage}_CONTINUE", 'Process')
    if (-not $ready -or -not $continue) { return }
    [IO.File]::WriteAllText($ready, "ready`n", $utf8)
    while (-not (Test-Path -LiteralPath $continue -PathType Leaf)) { Start-Sleep -Milliseconds 20 }
}

# Test only: hold a synchronization after its source check and before it
# publishes the bridge, to reproduce a sync stalled while a logout runs.
function Invoke-SessionPublishTestPause {
    if ($env:CLAUDEX_TEST_MODE -ne '1') { return }
    $ready = $env:CLAUDEX_TEST_SESSION_PUBLISH_READY_FILE
    $continue = $env:CLAUDEX_TEST_SESSION_PUBLISH_CONTINUE_FILE
    if (-not $ready -or -not $continue) { return }
    [IO.File]::WriteAllText($ready, "ready`n", $utf8)
    while (-not (Test-Path -LiteralPath $continue -PathType Leaf)) { Start-Sleep -Milliseconds 20 }
}

function Remove-LockDirectoryFiles([string] $Directory) {
    Remove-Item -LiteralPath (Join-Path $Directory 'owner') -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath (Join-Path $Directory 'generation') -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $Directory -Force -ErrorAction SilentlyContinue
}

function Publish-LockFile([string] $Source, [string] $Destination) {
    if ($env:CLAUDEX_TEST_MODE -eq '1' -and $env:CLAUDEX_TEST_FORCE_PUBLICATION_FAILURE -eq '1') { throw 'forced lock publication failure' }
    if ($env:CLAUDEX_TEST_MODE -ne '1' -or $env:CLAUDEX_TEST_FORCE_HARDLINK_FAILURE -ne '1') {
        try { New-Item -ItemType HardLink -Path $Destination -Target $Source -ErrorAction Stop | Out-Null; return } catch { }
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

function Restore-LockBarrier([string] $LockDirectory, [string] $Barrier) {
    foreach ($attempt in 1..250) {
        if (-not (Test-Path -LiteralPath $LockDirectory)) {
            try { Move-Item -LiteralPath $Barrier -Destination $LockDirectory -ErrorAction Stop; return $true } catch { }
        }
        Start-Sleep -Milliseconds 20
    }
    return $false
}

function Remove-LegacyLockGeneration([string] $LockDirectory, [string] $ExpectedOwner) {
    if ([string]::IsNullOrWhiteSpace($ExpectedOwner) -or (Get-LegacyLockOwner (Join-Path $LockDirectory 'owner')) -ne $ExpectedOwner) { return $false }
    $quarantine = $LockDirectory + '.quarantine.legacy.' + $PID + '.' + [guid]::NewGuid().ToString('N')
    Invoke-LockTestPause 'BEFORE_RENAME' $LockDirectory
    try { Move-Item -LiteralPath $LockDirectory -Destination $quarantine -ErrorAction Stop } catch { return $false }
    Invoke-LockTestPause 'AFTER_RENAME' $LockDirectory
    $movedOwner = Get-LegacyLockOwner (Join-Path $quarantine 'owner')
    if ($movedOwner -eq $ExpectedOwner -and -not (Get-LockGenerationNonce $quarantine) -and -not (Get-OwnedLockField (Join-Path $quarantine 'owner') 'nonce')) {
        Remove-LockDirectoryFiles $quarantine
        return $true
    }
    [void] (Restore-LockBarrier $LockDirectory $quarantine)
    return $false
}

function Remove-LegacyLockBarrier([string] $Barrier, [string] $ExpectedOwner) {
    if ([string]::IsNullOrWhiteSpace($ExpectedOwner) -or (Get-LegacyLockOwner (Join-Path $Barrier 'owner')) -ne $ExpectedOwner) { return $false }
    $disposal = $Barrier + '.dispose.' + $PID + '.' + [guid]::NewGuid().ToString('N')
    try { Move-Item -LiteralPath $Barrier -Destination $disposal -ErrorAction Stop } catch { return $false }
    $movedOwner = Get-LegacyLockOwner (Join-Path $disposal 'owner')
    if ($movedOwner -eq $ExpectedOwner -and -not (Get-LockGenerationNonce $disposal) -and -not (Get-OwnedLockField (Join-Path $disposal 'owner') 'nonce')) {
        Remove-LockDirectoryFiles $disposal
        return $true
    }
    [void] (Restore-LockBarrier $Barrier $disposal)
    return $false
}

function Withdraw-LegacyLockGeneration([string] $LockDirectory, [string] $ExpectedOwner, [string] $ExpectedGeneration) {
    if (-not $ExpectedOwner -or -not $ExpectedGeneration) { return $false }
    if ((Get-LegacyLockOwner (Join-Path $LockDirectory 'owner')) -ne $ExpectedOwner -or (Get-LockGenerationNonce $LockDirectory) -ne $ExpectedGeneration) { return $false }
    $quarantine = $LockDirectory + '.quarantine.legacy-generation.' + $PID + '.' + [guid]::NewGuid().ToString('N')
    try { Move-Item -LiteralPath $LockDirectory -Destination $quarantine -ErrorAction Stop } catch { return $false }
    $movedOwner = Get-LegacyLockOwner (Join-Path $quarantine 'owner')
    $movedGeneration = Get-LockGenerationNonce $quarantine
    if ($movedOwner -eq $ExpectedOwner -and $movedGeneration -eq $ExpectedGeneration) {
        Remove-Item -LiteralPath (Join-Path $quarantine 'generation') -Force -ErrorAction SilentlyContinue
        [void] (Restore-LockBarrier $LockDirectory $quarantine)
        return $true
    }
    [void] (Restore-LockBarrier $LockDirectory $quarantine)
    return $false
}

function Withdraw-LegacyBarrierGeneration([string] $Barrier, [string] $ExpectedOwner, [string] $ExpectedGeneration) {
    if (-not $ExpectedOwner -or -not $ExpectedGeneration) { return $false }
    if ((Get-LegacyLockOwner (Join-Path $Barrier 'owner')) -ne $ExpectedOwner -or (Get-LockGenerationNonce $Barrier) -ne $ExpectedGeneration) { return $false }
    $disposal = $Barrier + '.withdraw.' + $PID + '.' + [guid]::NewGuid().ToString('N')
    try { Move-Item -LiteralPath $Barrier -Destination $disposal -ErrorAction Stop } catch { return $false }
    $movedOwner = Get-LegacyLockOwner (Join-Path $disposal 'owner')
    $movedGeneration = Get-LockGenerationNonce $disposal
    if ($movedOwner -eq $ExpectedOwner -and $movedGeneration -eq $ExpectedGeneration) {
        Remove-Item -LiteralPath (Join-Path $disposal 'generation') -Force -ErrorAction SilentlyContinue
        [void] (Restore-LockBarrier $Barrier $disposal)
        return $true
    }
    [void] (Restore-LockBarrier $Barrier $disposal)
    return $false
}

function Remove-IncompleteLockDirectory([string] $LockDirectory) {
    if (-not (Test-Path -LiteralPath $LockDirectory -PathType Container)) { return $true }
    $quarantine = $LockDirectory + '.quarantine.incomplete.' + $PID + '.' + [guid]::NewGuid().ToString('N')
    try { Move-Item -LiteralPath $LockDirectory -Destination $quarantine -ErrorAction Stop } catch { return $false }
    $movedNonce = Get-LockGenerationNonce $quarantine
    if (-not $movedNonce) { $movedNonce = Get-OwnedLockField (Join-Path $quarantine 'owner') 'nonce' }
    $movedLegacyOwner = Get-LegacyLockOwner (Join-Path $quarantine 'owner')
    if ($movedNonce -or $movedLegacyOwner) { [void] (Restore-LockBarrier $LockDirectory $quarantine); return $false }
    Remove-LockDirectoryFiles $quarantine
    return -not (Test-Path -LiteralPath $quarantine)
}

function Get-OwnedLockAgeSeconds([string] $LockDirectory) {
    try { return [math]::Max(0, ([DateTime]::UtcNow - (Get-Item -LiteralPath $LockDirectory -ErrorAction Stop).LastWriteTimeUtc).TotalSeconds) }
    catch { return 0 }
}

function Get-ProcessIdentity([int] $ProcessId) {
    if ($env:CLAUDEX_TEST_MODE -eq '1' -and $env:CLAUDEX_TEST_PROCESS_IDENTITY) { return $env:CLAUDEX_TEST_PROCESS_IDENTITY }
    try { return [string] (Get-Process -Id $ProcessId -ErrorAction Stop).StartTime.ToUniversalTime().Ticks } catch { return '' }
}

function Test-OwnedLockOwnerCurrent([string] $OwnerFile) {
    $ownerPid = 0
    if (-not [int]::TryParse((Get-OwnedLockField $OwnerFile 'pid'), [ref] $ownerPid) -or $ownerPid -le 0) { return $false }
    $process = Get-Process -Id $ownerPid -ErrorAction SilentlyContinue
    if ($null -eq $process) { return $false }
    $recordedIdentity = Get-OwnedLockField $OwnerFile 'identity'
    if ([string]::IsNullOrWhiteSpace($recordedIdentity)) { return $true }
    $currentIdentity = Get-ProcessIdentity $ownerPid
    return -not $currentIdentity -or $recordedIdentity -eq $currentIdentity
}

function Recover-LockBarriers([string] $LockDirectory, [int] $LegacyOwnerlessSeconds, [int] $LegacyOwnerSeconds) {
    foreach ($barrierInfo in @(Get-LockBarriers $LockDirectory)) {
        $barrier = $barrierInfo.FullName
        $ownerFile = Join-Path $barrier 'owner'
        $ownerNonce = Get-OwnedLockField $ownerFile 'nonce'
        $legacyOwner = Get-LegacyLockOwner $ownerFile
        $generationNonce = Get-LockGenerationNonce $barrier
        $age = Get-OwnedLockAgeSeconds $barrier
        # A live owner releasing its own generation renames it to a release
        # barrier and then deletes or restores it itself. Restoring it here,
        # even after a stall, would race that cleanup and could leave that
        # owner holding the lock for the rest of its life.
        if ($barrierInfo.Name.StartsWith((Split-Path $LockDirectory -Leaf) + '.quarantine.release.', [StringComparison]::Ordinal) -and
            $ownerNonce -and (Test-OwnedLockOwnerCurrent $ownerFile)) { continue }
        if ($legacyOwner -and $generationNonce) {
            if (-not (Withdraw-LegacyBarrierGeneration $barrier $legacyOwner $generationNonce)) { continue }
            $generationNonce = ''
        }
        if ($ownerNonce -and (Test-OwnedLockOwnerCurrent $ownerFile)) {
            if (-not (Test-Path -LiteralPath $LockDirectory)) { try { Move-Item -LiteralPath $barrier -Destination $LockDirectory -ErrorAction Stop } catch { } }
        } elseif ($ownerNonce -and $age -ge 2) { Remove-LockDirectoryFiles $barrier
        } elseif ($legacyOwner -and (Test-LegacyLockOwnerCurrent $ownerFile)) {
            if (-not (Test-Path -LiteralPath $LockDirectory)) { try { Move-Item -LiteralPath $barrier -Destination $LockDirectory -ErrorAction Stop } catch { } }
        } elseif ($legacyOwner -and $age -ge $LegacyOwnerSeconds) { [void] (Remove-LegacyLockBarrier $barrier $legacyOwner)
        } elseif ($generationNonce -and $age -ge 2) { Remove-LockDirectoryFiles $barrier
        } elseif (-not $generationNonce -and $age -ge $LegacyOwnerlessSeconds) { Remove-LockDirectoryFiles $barrier }
    }
}

function Remove-OwnedLockGeneration([string] $LockDirectory, [string] $ExpectedNonce, [string] $Purpose = '') {
    if ([string]::IsNullOrWhiteSpace($ExpectedNonce)) { return $false }
    $ownerFile = Join-Path $LockDirectory 'owner'
    $currentNonce = Get-LockGenerationNonce $LockDirectory
    if (-not $currentNonce) { $currentNonce = Get-OwnedLockField $ownerFile 'nonce' }
    if ($currentNonce -ne $ExpectedNonce) { return $false }
    if ($Purpose -eq 'release') {
        # Renaming keeps the directory time, so refresh it first: if this
        # owner dies mid release, contenders age the barrier from now.
        try { [IO.Directory]::SetLastWriteTimeUtc($LockDirectory, [DateTime]::UtcNow) } catch { }
        $quarantine = $LockDirectory + '.quarantine.release.' + $PID + '.' + [guid]::NewGuid().ToString('N')
    } else {
        $quarantine = $LockDirectory + '.quarantine.' + $PID + '.' + [guid]::NewGuid().ToString('N')
    }
    Invoke-LockTestPause 'BEFORE_RENAME' $LockDirectory
    try { Move-Item -LiteralPath $LockDirectory -Destination $quarantine -ErrorAction Stop } catch { return $false }
    Invoke-LockTestPause 'AFTER_RENAME' $LockDirectory
    if (-not (Test-Path -LiteralPath $quarantine -PathType Container)) { return $false }
    $movedGeneration = Get-LockGenerationNonce $quarantine
    $movedOwnerNonce = Get-OwnedLockField (Join-Path $quarantine 'owner') 'nonce'
    $movedLegacyOwner = Get-LegacyLockOwner (Join-Path $quarantine 'owner')
    if ($movedGeneration -eq $ExpectedNonce) {
        if ($movedOwnerNonce -eq $ExpectedNonce -or (-not $movedOwnerNonce -and -not $movedLegacyOwner)) {
            Remove-LockDirectoryFiles $quarantine
            return $true
        }
        # A prior-version owner replaced the directory between mkdir and our
        # publication. Remove only our partial generation and restore it.
        Remove-Item -LiteralPath (Join-Path $quarantine 'generation') -Force -ErrorAction SilentlyContinue
        [void] (Restore-LockBarrier $LockDirectory $quarantine)
        return $false
    }
    if (-not $movedGeneration -and $movedOwnerNonce -eq $ExpectedNonce) { Remove-LockDirectoryFiles $quarantine; return $true }
    [void] (Restore-LockBarrier $LockDirectory $quarantine)
    return $false
}

function Recover-OwnedLockGeneration([string] $LockDirectory, [string] $ExpectedNonce, [string] $ExpectedDirectoryIdentity = '') {
    foreach ($barrierInfo in @(Get-LockBarriers $LockDirectory)) {
        $barrier = $barrierInfo.FullName
        $movedNonce = Get-LockGenerationNonce $barrier
        if (-not $movedNonce) { $movedNonce = Get-OwnedLockField (Join-Path $barrier 'owner') 'nonce' }
        if ($movedNonce -ne $ExpectedNonce) { continue }
        if ($ExpectedDirectoryIdentity -and (Get-LockDirectoryIdentity $barrier) -ne $ExpectedDirectoryIdentity) { continue }
        if (-not (Test-Path -LiteralPath $LockDirectory)) { try { Move-Item -LiteralPath $barrier -Destination $LockDirectory -ErrorAction Stop } catch { } }
    }
    $currentNonce = Get-LockGenerationNonce $LockDirectory
    if (-not $currentNonce) { $currentNonce = Get-OwnedLockField (Join-Path $LockDirectory 'owner') 'nonce' }
    $currentDirectoryIdentity = Get-LockDirectoryIdentity $LockDirectory
    if ($currentNonce -eq $ExpectedNonce -and (-not $ExpectedDirectoryIdentity -or $currentDirectoryIdentity -eq $ExpectedDirectoryIdentity) -and @(Get-LockBarriers $LockDirectory).Count -eq 0) {
        if ($env:CLAUDEX_TEST_MODE -eq '1' -and $env:CLAUDEX_TEST_LOCK_SELF_RECOVERED_FILE) { [IO.File]::WriteAllText($env:CLAUDEX_TEST_LOCK_SELF_RECOVERED_FILE, "recovered`n", $utf8) }
        return $true
    }
    if ($currentNonce -eq $ExpectedNonce -and (-not $ExpectedDirectoryIdentity -or $currentDirectoryIdentity -eq $ExpectedDirectoryIdentity)) { [void] (Remove-OwnedLockGeneration $LockDirectory $ExpectedNonce) }
    foreach ($barrierInfo in @(Get-LockBarriers $LockDirectory)) {
        $barrier = $barrierInfo.FullName
        $movedNonce = Get-LockGenerationNonce $barrier
        if (-not $movedNonce) { $movedNonce = Get-OwnedLockField (Join-Path $barrier 'owner') 'nonce' }
        if ($movedNonce -eq $ExpectedNonce -and (-not $ExpectedDirectoryIdentity -or (Get-LockDirectoryIdentity $barrier) -eq $ExpectedDirectoryIdentity)) { Remove-LockDirectoryFiles $barrier }
    }
    return $false
}

function Acquire-OwnedLock([string] $LockDirectory, [int] $Attempts = 100, [int] $DelayMilliseconds = 20, [int] $LegacyOwnerlessSeconds = 60, [int] $LegacyOwnerSeconds = 60) {
    $parent = Split-Path $LockDirectory -Parent
    if (-not [IO.Directory]::Exists($parent)) { [IO.Directory]::CreateDirectory($parent) | Out-Null }
    $ownerFile = Join-Path $LockDirectory 'owner'
    $identity = Get-ProcessIdentity $PID
    for ($attempt = 0; $attempt -lt $Attempts; $attempt++) {
        Recover-LockBarriers $LockDirectory $LegacyOwnerlessSeconds $LegacyOwnerSeconds
        if (@(Get-LockBarriers $LockDirectory).Count -gt 0) { Start-Sleep -Milliseconds $DelayMilliseconds; continue }
        if (-not [IO.Directory]::Exists($LockDirectory)) {
            $created = $false
            $createdDirectoryIdentity = ''
            $ownerTemporary = Join-Path $parent ('.lock-owner.' + [guid]::NewGuid().ToString('N') + '.tmp')
            $generationTemporary = Join-Path $parent ('.lock-generation.' + [guid]::NewGuid().ToString('N') + '.tmp')
            $nonce = [guid]::NewGuid().ToString('N')
            [IO.File]::WriteAllText($ownerTemporary, "pid=$PID`nidentity=$identity`nnonce=$nonce`n", $utf8)
            [IO.File]::WriteAllText($generationTemporary, "$nonce`n", $utf8)
            try {
                New-Item -Path $LockDirectory -ItemType Directory -ErrorAction Stop | Out-Null
                $created = $true
                $createdDirectoryIdentity = Get-LockDirectoryIdentity $LockDirectory
                if (-not $createdDirectoryIdentity) { throw 'could not identify created lock directory' }
                Invoke-LockTestPause 'AFTER_MKDIR' $LockDirectory
                if ((Get-LockDirectoryIdentity $LockDirectory) -ne $createdDirectoryIdentity) { throw 'lock directory changed before generation publication' }
                Publish-LockFile $generationTemporary (Join-Path $LockDirectory 'generation')
                if ((Get-LockDirectoryIdentity $LockDirectory) -ne $createdDirectoryIdentity -or (Get-LockGenerationNonce $LockDirectory) -ne $nonce) { throw 'lock generation publication changed' }
                if ((Get-LockDirectoryIdentity $LockDirectory) -ne $createdDirectoryIdentity) { throw 'lock directory changed before owner publication' }
                Publish-LockFile $ownerTemporary $ownerFile
                if ((Get-LockDirectoryIdentity $LockDirectory) -ne $createdDirectoryIdentity -or (Get-OwnedLockField $ownerFile 'nonce') -ne $nonce -or @(Get-LockBarriers $LockDirectory).Count -gt 0) { throw 'lock ownership publication changed' }
                Remove-Item -LiteralPath $ownerTemporary, $generationTemporary -Force -ErrorAction SilentlyContinue
                Invoke-LockTestPause 'AFTER_PUBLISH' $LockDirectory
                $currentDirectoryIdentity = Get-LockDirectoryIdentity $LockDirectory
                if ($currentDirectoryIdentity -ne $createdDirectoryIdentity -or (Get-LockGenerationNonce $LockDirectory) -ne $nonce -or @(Get-LockBarriers $LockDirectory).Count -gt 0) {
                    if (Recover-OwnedLockGeneration $LockDirectory $nonce $createdDirectoryIdentity) { return $nonce }
                    Start-Sleep -Milliseconds $DelayMilliseconds
                    continue
                }
                return $nonce
            } catch {
                if ($created -and $createdDirectoryIdentity -and (Get-LockDirectoryIdentity $LockDirectory) -eq $createdDirectoryIdentity) {
                    if (-not (Remove-OwnedLockGeneration $LockDirectory $nonce)) { [void] (Remove-IncompleteLockDirectory $LockDirectory) }
                }
            }
            Remove-Item -LiteralPath $ownerTemporary, $generationTemporary -Force -ErrorAction SilentlyContinue
        }
        $age = Get-OwnedLockAgeSeconds $LockDirectory
        $observedNonce = Get-OwnedLockField $ownerFile 'nonce'
        $legacyOwner = Get-LegacyLockOwner $ownerFile
        if ($observedNonce) {
            if ($age -ge 2 -and -not (Test-OwnedLockOwnerCurrent $ownerFile)) { [void] (Remove-OwnedLockGeneration $LockDirectory $observedNonce) }
        } elseif ($legacyOwner) {
            $legacyGeneration = Get-LockGenerationNonce $LockDirectory
            if ($legacyGeneration) { [void] (Withdraw-LegacyLockGeneration $LockDirectory $legacyOwner $legacyGeneration) }
            if ($age -ge $LegacyOwnerSeconds -and -not (Test-LegacyLockOwnerCurrent $ownerFile)) { [void] (Remove-LegacyLockGeneration $LockDirectory $legacyOwner) }
        } elseif ((Get-LockGenerationNonce $LockDirectory) -and $age -ge 2) {
            [void] (Remove-OwnedLockGeneration $LockDirectory (Get-LockGenerationNonce $LockDirectory))
        } elseif ($age -ge $LegacyOwnerlessSeconds -and (Test-Path -LiteralPath $LockDirectory -PathType Container)) {
            $legacyQuarantine = $LockDirectory + '.quarantine.legacy.' + $PID + '.' + [guid]::NewGuid().ToString('N')
            try { Move-Item -LiteralPath $LockDirectory -Destination $legacyQuarantine -ErrorAction Stop } catch { $legacyQuarantine = '' }
            if ($legacyQuarantine) {
                if ((Get-LockGenerationNonce $legacyQuarantine) -or (Get-OwnedLockField (Join-Path $legacyQuarantine 'owner') 'nonce')) { [void] (Restore-LockBarrier $LockDirectory $legacyQuarantine) }
                else { Remove-LockDirectoryFiles $legacyQuarantine }
            }
        }
        Start-Sleep -Milliseconds $DelayMilliseconds
    }
    return ''
}

function Release-OwnedLock([string] $LockDirectory, [string] $Nonce) {
    if (-not $LockDirectory -or -not $Nonce) { return }
    foreach ($attempt in 1..50) {
        if (Remove-OwnedLockGeneration $LockDirectory $Nonce 'release') { return }
        # A contender from an older release can still restore this live
        # owner's release barrier as the canonical lock. Release again only
        # while the canonical generation is still exactly this one.
        $currentNonce = Get-LockGenerationNonce $LockDirectory
        if (-not $currentNonce) { $currentNonce = Get-OwnedLockField (Join-Path $LockDirectory 'owner') 'nonce' }
        if ($currentNonce -ne $Nonce) { return }
        Start-Sleep -Milliseconds 20
    }
}

function Release-SessionSyncLock {
    if (-not $script:sessionSyncOwned) { return }
    Release-OwnedLock $sessionSyncLock $script:sessionSyncToken
    $script:sessionSyncOwned = $false
    $script:sessionSyncToken = ''
    if ('Claudex.CredentialSyncCleanup' -as [type]) { [Claudex.CredentialSyncCleanup]::ClearLockTracking() }
}

function Clear-SensitiveSessionState {
    if ($script:sessionTemporary) {
        Remove-Item -LiteralPath $script:sessionTemporary -Force -ErrorAction SilentlyContinue
        $script:sessionTemporary = ''
        if ('Claudex.CredentialSyncCleanup' -as [type]) { [Claudex.CredentialSyncCleanup]::ClearTemporaryTracking() }
    }
    Release-SessionSyncLock
}

function Acquire-SessionSyncLock {
    [IO.Directory]::CreateDirectory($bridgeAuthDir) | Out-Null
    Protect-PrivatePath $bridgeAuthDir $true
    if ($env:CLAUDEX_TEST_MODE -eq '1' -and $env:CLAUDEX_TEST_SESSION_SYNC_LOCK_WAIT_READY_FILE) {
        [IO.File]::WriteAllText($env:CLAUDEX_TEST_SESSION_SYNC_LOCK_WAIT_READY_FILE, "ready`n", $utf8)
    }
    $nonce = Acquire-OwnedLock $sessionSyncLock 250 20 2 60
    if (-not $nonce) { throw 'timed out waiting for another Codex credential synchronization.' }
    $script:sessionSyncToken = $nonce
    $script:sessionSyncOwned = $true
    Initialize-CredentialSyncCleanup
    [Claudex.CredentialSyncCleanup]::TrackLock($sessionSyncLock, $nonce)
}

function Clear-BridgeSession {
    if (-not $script:sessionSyncOwned) { throw 'internal error: bridge mutation requires credential synchronization ownership.' }
    Remove-BridgeSession
}

function Remove-BridgeSession {
    Remove-Item -LiteralPath $bridgeAuthFile -Force -ErrorAction SilentlyContinue
}

function Clear-AccountScopedState {
    if (-not $script:sessionSyncOwned) { throw 'internal error: account-state mutation requires credential synchronization ownership.' }
    Remove-AccountScopedState
}

function Remove-AccountScopedState {
    Remove-Item -LiteralPath $usageAccountFile -Force -ErrorAction SilentlyContinue
    foreach ($name in @('limits.json', 'summary', 'last-attempt', 'last-success')) {
        Remove-Item -LiteralPath (Join-Path $usageCacheDir $name) -Force -ErrorAction SilentlyContinue
    }
    [IO.Directory]::CreateDirectory($configDir) | Out-Null
    Protect-PrivatePath $configDir $true
    $generationTemporary = Join-Path $configDir ('.usage-generation-' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [IO.File]::WriteAllText($generationTemporary, ([guid]::NewGuid().ToString('N') + "`n"), $utf8)
        Protect-PrivatePath $generationTemporary $false
        Move-Item -LiteralPath $generationTemporary -Destination $usageGenerationFile -Force
        Protect-PrivatePath $usageGenerationFile $false
    } finally {
        Remove-Item -LiteralPath $generationTemporary -Force -ErrorAction SilentlyContinue
    }
}

function Clear-OwnedSessionState {
    Clear-BridgeSession
    Clear-AccountScopedState
}

function Get-JsonProperty($Object, [string] $Name, $Default = $null) {
    if ($null -eq $Object -or $null -eq $Object.PSObject.Properties[$Name]) { return $Default }
    $value = $Object.$Name
    if ($null -eq $value) { return $Default }
    return $value
}

function Get-RawJsonString([string] $Json, [string] $Name) {
    # PowerShell 7 ConvertFrom-Json turns ISO 8601 strings such as
    # last_refresh into DateTime values whose text depends on the culture.
    # Read the original top level string instead. Windows PowerShell 5.1
    # keeps strings intact, so its parsed value is already the original.
    if ($PSVersionTable.PSVersion.Major -lt 6) { return $null }
    try {
        $document = [Text.Json.JsonDocument]::Parse($Json)
        try {
            if ($document.RootElement.ValueKind -ne [Text.Json.JsonValueKind]::Object) { return $null }
            foreach ($property in $document.RootElement.EnumerateObject()) {
                if ($property.Name -cne $Name) { continue }
                if ($property.Value.ValueKind -eq [Text.Json.JsonValueKind]::String) { return $property.Value.GetString() }
                return $null
            }
        } finally { $document.Dispose() }
    } catch { }
    return $null
}

function Get-JsonStringField([string] $Json, $Object, [string] $Name) {
    $raw = Get-RawJsonString $Json $Name
    if ($null -ne $raw) { return $raw }
    $value = Get-JsonProperty $Object $Name ''
    if ($value -is [DateTime]) { return $value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss.FFFFFFF'Z'", [Globalization.CultureInfo]::InvariantCulture) }
    return [string] $value
}

function Get-IdTokenClaims($IdToken) {
    # The unverified claims only identify the account and member locally.
    if ($IdToken -isnot [string] -or [string]::IsNullOrWhiteSpace($IdToken)) { return $null }
    try {
        $parts = $IdToken.Split('.')
        if ($parts.Count -lt 2) { return $null }
        $body = $parts[1].Replace('-', '+').Replace('_', '/')
        switch ($body.Length % 4) {
            0 { }
            2 { $body += '==' }
            3 { $body += '=' }
            default { return $null }
        }
        $payload = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($body)) | ConvertFrom-Json
        if ($payload -isnot [Management.Automation.PSCustomObject]) { return $null }
        return $payload
    } catch { return $null }
}

function Get-IdTokenAuthClaims($IdToken) {
    $auth = Get-JsonProperty (Get-IdTokenClaims $IdToken) 'https://api.openai.com/auth' $null
    if ($auth -is [Management.Automation.PSCustomObject]) { return $auth }
    return $null
}

# The account and member a managed credential belongs to. Members of one
# ChatGPT workspace share account_id, so the ID token user claim (or the
# email when no claim exists) distinguishes them.
function Get-ManagedIdentityKey([string] $AccountId, [string] $IdToken, [string] $Email) {
    $auth = Get-IdTokenAuthClaims $IdToken
    $user = Get-JsonProperty $auth 'chatgpt_user_id' $null
    if ($null -eq $user) { $user = Get-JsonProperty $auth 'user_id' $null }
    if ($null -eq $user) { $user = Get-JsonProperty (Get-IdTokenClaims $IdToken) 'sub' $null }
    if ($null -eq $user) { $user = $Email }
    # A credential missing either part has no known identity, so every change
    # to it is treated as an account change.
    if ([string]::IsNullOrEmpty($AccountId) -or [string]::IsNullOrEmpty([string] $user)) { return '' }
    return "$AccountId|$user"
}

function Get-SafeEmailFromIdToken($IdToken) {
    try {
        $payload = Get-IdTokenClaims $IdToken
        if ($null -eq $payload) { return '' }
        $emailValue = Get-JsonProperty $payload 'email' $null
        if ($emailValue -isnot [string]) { return '' }
        $email = [string] $emailValue
        if ($email.Length -eq 0 -or $email.Length -gt 320) { return '' }
        if ($email -notmatch '^[^@\s\x00-\x1F\x7F]+@[^@\s\x00-\x1F\x7F]+$') { return '' }
        return $email
    } catch {
        return ''
    }
}

function Get-CodexSourceSnapshot {
    try {
        $raw = [IO.File]::ReadAllText($codexAuthFile)
        $source = $raw | ConvertFrom-Json
    } catch {
        return [pscustomobject]@{ Valid = $false; Raw = ''; Source = $null }
    }
    # Codex itself requires only the token pair for a ChatGPT session: current
    # auth files may omit auth_mode (an API key then selects API key mode)
    # and tokens.account_id (the ID token carries it). The account must come
    # from one of them, because proxied requests name it.
    $isObject = $source -is [Management.Automation.PSCustomObject]
    $tokens = if ($isObject) { Get-JsonProperty $source 'tokens' $null } else { $null }
    $authMode = if ($isObject) { Get-JsonProperty $source 'auth_mode' $null } else { $null }
    $apiKey = if ($isObject) { Get-JsonProperty $source 'OPENAI_API_KEY' $null } else { $null }
    $tokensAreObject = $tokens -is [Management.Automation.PSCustomObject]
    $accessToken = if ($tokensAreObject) { Get-JsonProperty $tokens 'access_token' $null } else { $null }
    $refreshToken = if ($tokensAreObject) { Get-JsonProperty $tokens 'refresh_token' $null } else { $null }
    $accountId = if ($tokensAreObject) { Get-JsonProperty $tokens 'account_id' $null } else { $null }
    $idToken = if ($tokensAreObject) { Get-JsonProperty $tokens 'id_token' $null } else { $null }
    $claimAccountId = if ($idToken -is [string]) { Get-JsonProperty (Get-IdTokenAuthClaims $idToken) 'chatgpt_account_id' $null } else { $null }
    $modeIsChatGpt = if ($null -ne $authMode) {
        $authMode -is [string] -and ($authMode -ceq 'chatgpt' -or $authMode -ceq 'chatgptAuthTokens')
    } else { $null -eq $apiKey -or ($apiKey -is [string] -and $apiKey.Length -eq 0) }
    $valid = $isObject -and $modeIsChatGpt -and $tokensAreObject -and
        $accessToken -is [string] -and $accessToken.Length -gt 0 -and
        $refreshToken -is [string] -and $refreshToken.Length -gt 0 -and
        ($null -eq $accountId -or $accountId -is [string]) -and
        ($null -eq $idToken -or $idToken -is [string]) -and
        (($accountId -is [string] -and $accountId.Length -gt 0) -or
         ($claimAccountId -is [string] -and $claimAccountId.Length -gt 0))
    return [pscustomobject]@{ Valid = [bool] $valid; Raw = $raw; Source = $source }
}

$script:lastCodexCommandExitCode = 1
$script:codexResolutionFailure = ''
function Resolve-CodexCommand {
    $script:codexResolutionFailure = ''
    $command = Get-Command codex -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $command -or -not $command.Source) { return $command }
    $extension = [IO.Path]::GetExtension([string] $command.Source).ToLowerInvariant()
    if ($extension -notin @('.cmd', '.bat')) { return $command }
    $powerShellShim = [IO.Path]::ChangeExtension([string] $command.Source, '.ps1')
    if (-not (Test-Path -LiteralPath $powerShellShim -PathType Leaf)) {
        $script:codexResolutionFailure = 'The Codex Windows installation is incomplete: codex.ps1 is missing beside the selected batch shim. Reinstall Codex and retry.'
        return $null
    }
    # Windows PowerShell 5.1 may refuse Get-Command on an exact script path
    # under its process execution policy. The sibling is already inside the
    # selected Codex installation directory and the child host applies Bypass.
    return [pscustomobject]@{ Source = $powerShellShim; CommandType = 'ExternalScript' }
}

function Invoke-CodexCommand($Codex, [string[]] $Arguments, [switch] $DiscardOutput) {
    $commandPath = [string] $Codex.Source
    $extension = [IO.Path]::GetExtension($commandPath).ToLowerInvariant()
    $global:LASTEXITCODE = $null
    # Windows PowerShell 5 promotes redirected native stderr to a terminating
    # NativeCommandError under Stop; `codex login status` writes its normal
    # status line to stderr with exit code 0.
    $savedErrorPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        if ($Codex.CommandType -eq 'ExternalScript' -or $extension -eq '.ps1') {
            # A script shim can call exit, so run it outside this process. Passing a
            # base64 encoded JSON payload keeps paths and argv as data even when
            # they contain percent signs, metacharacters, quotes, or whitespace.
            $payload = @{ Path = $commandPath; Arguments = @($Arguments) } | ConvertTo-Json -Compress
            $payloadBase64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($payload))
            $bootstrap = @'
$ErrorActionPreference = 'Continue'
$payloadJson = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__CLAUDEX_PAYLOAD__'))
$payload = $payloadJson | ConvertFrom-Json
$commandArguments = @($payload.Arguments | ForEach-Object { [string] $_ })
$global:LASTEXITCODE = $null
& ([string] $payload.Path) @commandArguments
$commandSucceeded = $?
$commandExitCode = $LASTEXITCODE
if ($null -ne $commandExitCode) { exit [int] $commandExitCode }
if ($commandSucceeded) { exit 0 }
exit 1
'@.Replace('__CLAUDEX_PAYLOAD__', $payloadBase64)
            $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($bootstrap))
            $powerShellPath = (Get-Process -Id $PID).Path
            $childArguments = @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded)
            if ($DiscardOutput) { & $powerShellPath @childArguments *> $null }
            else { & $powerShellPath @childArguments }
        } else {
            if ($DiscardOutput) { & $commandPath @Arguments *> $null }
            else { & $commandPath @Arguments }
        }
        $commandSucceeded = $?
        $commandExitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $savedErrorPreference
    }
    $script:lastCodexCommandExitCode = if ($null -ne $commandExitCode) { [int] $commandExitCode } elseif ($commandSucceeded) { 0 } else { 1 }
    $global:LASTEXITCODE = $script:lastCodexCommandExitCode
}

function Test-CodexLogin {
    $codex = Resolve-CodexCommand
    if (-not $codex) { return $false }
    try {
        Invoke-CodexCommand -Codex $codex -Arguments @('-c', "cli_auth_credentials_store='file'", 'login', 'status') -DiscardOutput
        return $script:lastCodexCommandExitCode -eq 0
    } catch {
        return $false
    }
}

# Login status is checked against the file store Claudex reads. A plain
# `codex login` can store credentials in the OS keyring instead, which leaves
# this check failing, so only `claudex --login` is a reliable repair.
function Write-MissingFileLoginFailure {
    Write-Failure 'Codex has no file backed login for Claudex to use. Run `claudex --login` and retry.'
    Write-Failure 'A plain `codex login` can store credentials in the OS keyring, which Claudex cannot read.'
}

# The unverified exp claim of the Codex access token, in epoch seconds, or
# $null when the token is not a JWT with a numeric exp claim.
function Get-CodexAccessTokenExpiry {
    try { $source = [IO.File]::ReadAllText($codexAuthFile) | ConvertFrom-Json } catch { return $null }
    $tokens = Get-JsonProperty $source 'tokens' $null
    if ($tokens -isnot [Management.Automation.PSCustomObject]) { return $null }
    $claims = Get-IdTokenClaims (Get-JsonProperty $tokens 'access_token' $null)
    $expiry = Get-JsonProperty $claims 'exp' $null
    if ($null -eq $expiry -or $expiry -is [bool] -or $expiry -is [string] -or $expiry -isnot [ValueType]) { return $null }
    try { $seconds = [long] [math]::Floor([double] $expiry) } catch { return $null }
    if ($seconds -le 0) { return $null }
    return $seconds
}

function Get-UnixSeconds { return [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }

function Test-TokenRefreshAttemptRecent {
    if (-not (Test-Path -LiteralPath $tokenRefreshAttemptFile -PathType Leaf)) { return $false }
    $last = 0L
    try { $text = [IO.File]::ReadAllText($tokenRefreshAttemptFile).Trim() } catch { return $false }
    if (-not [long]::TryParse($text, [ref] $last)) { return $false }
    $now = Get-UnixSeconds
    return ($last -le $now -and ($now - $last) -lt $tokenRefreshRetrySeconds)
}

function Write-TokenRefreshAttempt {
    [IO.Directory]::CreateDirectory($configDir) | Out-Null
    Protect-PrivatePath $configDir $true
    $temporary = Join-Path $configDir ('.codex-token-refresh-' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [IO.File]::WriteAllText($temporary, ([string] (Get-UnixSeconds) + "`n"), $utf8)
        Protect-PrivatePath $temporary $false
        Move-Item -LiteralPath $temporary -Destination $tokenRefreshAttemptFile -Force
        Protect-PrivatePath $tokenRefreshAttemptFile $false
    } finally {
        Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue
    }
}

# On .NET Framework (Windows PowerShell 5.1) Process.Start writes the console
# input encoding's byte order mark to a redirected stdin. With a UTF-8 console
# (chcp 65001 or the system UTF-8 option) that mark precedes the first JSON-RPC
# line and codex app-server never answers. Start with a mark free encoding.
function Start-ProcessWithoutInputPreamble([Diagnostics.Process] $Process) {
    $savedInputEncoding = $null
    try {
        $currentInputEncoding = [Console]::InputEncoding
        if ($currentInputEncoding.CodePage -eq 65001 -and $currentInputEncoding.GetPreamble().Length -gt 0) {
            [Console]::InputEncoding = New-Object Text.UTF8Encoding($false)
            $savedInputEncoding = $currentInputEncoding
        }
    } catch { $savedInputEncoding = $null }
    try { return $Process.Start() }
    finally {
        if ($null -ne $savedInputEncoding) { try { [Console]::InputEncoding = $savedInputEncoding } catch { } }
    }
}

function Stop-TokenRefreshServer($Process) {
    try { $Process.StandardInput.Close() } catch { }
    # Closing stdin lets the server exit by itself; end the tree only if it stays.
    if ($Process.WaitForExit(1000)) { return }
    if ($isWindowsPlatform) {
        try { & taskkill.exe /PID ([string] $Process.Id) /T *> $null } catch { }
    } else {
        try { $Process.Kill() } catch { }
    }
    if (-not $Process.WaitForExit(500)) {
        if ($isWindowsPlatform) {
            try { & taskkill.exe /PID ([string] $Process.Id) /T /F *> $null } catch { }
        } else {
            try { $Process.Kill() } catch { }
        }
        [void] $Process.WaitForExit(1000)
    }
}

# Ask Codex to refresh its own login through its app server, exactly like a
# Codex client would. The token never appears in arguments or output; Codex
# persists the rotated tokens in its own auth.json.
function Invoke-CodexTokenRefresh {
    $codex = Resolve-CodexCommand
    if (-not $codex) { return $false }
    $commandPath = [string] $codex.Source
    $extension = [IO.Path]::GetExtension($commandPath).ToLowerInvariant()
    $startInfo = New-Object Diagnostics.ProcessStartInfo
    if ($codex.CommandType -eq 'ExternalScript' -or $extension -eq '.ps1') {
        # A script shim runs in a child PowerShell. The encoded command keeps
        # the path and the configuration override as data.
        $bootstrap = "& '" + $commandPath.Replace("'", "''") + "' '-c' 'cli_auth_credentials_store=''file''' 'app-server'; exit `$LASTEXITCODE"
        $startInfo.FileName = (Get-Process -Id $PID).Path
        $startInfo.Arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' +
            [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($bootstrap))
    } else {
        $startInfo.FileName = $commandPath
        $startInfo.Arguments = "-c cli_auth_credentials_store='file' app-server"
    }
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $process = New-Object Diagnostics.Process
    $process.StartInfo = $startInfo
    $processStarted = $false
    try {
        if (-not (Start-ProcessWithoutInputPreamble $process)) { return $false }
        $processStarted = $true
        # Drain stderr so a noisy child cannot fill the pipe; it is discarded.
        [void] $process.StandardError.ReadToEndAsync()
        $deadline = [DateTime]::UtcNow.AddSeconds($tokenRefreshTimeoutSeconds)
        $phase = 1
        $lineTask = $process.StandardOutput.ReadLineAsync()
        $process.StandardInput.WriteLine('{"id":1,"method":"initialize","params":{"clientInfo":{"name":"Claudex","title":"Claudex credential refresh","version":"1.0.0"}}}')
        $process.StandardInput.Flush()
        while ([DateTime]::UtcNow -lt $deadline) {
            $remaining = [math]::Max(1, [int] ($deadline - [DateTime]::UtcNow).TotalMilliseconds)
            $delayCts = New-Object Threading.CancellationTokenSource
            try {
                $delayTask = [Threading.Tasks.Task]::Delay($remaining, $delayCts.Token)
                $completed = [Threading.Tasks.Task]::WhenAny([Threading.Tasks.Task[]] @($lineTask, $delayTask)).GetAwaiter().GetResult()
                if (-not [object]::ReferenceEquals($completed, $lineTask)) { return $false }
            } finally {
                try { $delayCts.Cancel() } catch { }
                $delayCts.Dispose()
            }
            $line = $lineTask.GetAwaiter().GetResult()
            if ($null -eq $line) { return $false }
            $lineTask = $process.StandardOutput.ReadLineAsync()
            try { $message = $line | ConvertFrom-Json } catch { continue }
            if ($message -isnot [Management.Automation.PSCustomObject]) { continue }
            $messageId = Get-JsonProperty $message 'id' $null
            if ($messageId -isnot [ValueType] -or $messageId -is [bool] -or [long] $messageId -ne $phase) { continue }
            $errProp = $message.PSObject.Properties['error']
            if (($null -ne $errProp -and $null -ne $errProp.Value) -or $null -eq $message.PSObject.Properties['result']) { return $false }
            if ($phase -eq 2) { return $true }
            $phase = 2
            $process.StandardInput.WriteLine('{"method":"initialized"}')
            $process.StandardInput.WriteLine('{"id":2,"method":"account/read","params":{"refreshToken":true}}')
            $process.StandardInput.Flush()
        }
        return $false
    } catch {
        return $false
    } finally {
        if ($processStarted) { Stop-TokenRefreshServer $process }
        $process.Dispose()
    }
}

function Write-ExpiredCodexTokenFailure {
    Write-Failure 'the Codex access token has expired and Codex could not refresh it.'
    Write-Failure 'Run `claudex --login` to sign in again, then retry.'
}

# Keep Codex the only refresher of the shared login. When the access token is
# close to expiry, ask Codex to refresh it, at most once per retry delay. An
# expired token that cannot be refreshed is never published.
function Update-CodexTokenIfNeeded([switch] $Quiet) {
    $expiry = Get-CodexAccessTokenExpiry
    if ($null -eq $expiry) { return 0 }
    $now = Get-UnixSeconds
    if ($expiry - $now -gt $tokenRefreshWindowSeconds) { return 0 }
    if (Test-TokenRefreshAttemptRecent) {
        if ($expiry -gt $now) { return 0 }
        if (-not $Quiet) { Write-ExpiredCodexTokenFailure }
        return 16
    }
    # A valid token never waits for another refresher; an expired one waits so
    # the concurrent refresh result can be used.
    if ($expiry -gt $now) { $lockAttempts = 1; $lockDelay = 20 }
    else { $lockAttempts = ($tokenRefreshTimeoutSeconds + 5) * 10; $lockDelay = 100 }
    $lockToken = ''
    try { $lockToken = Acquire-OwnedLock $tokenRefreshLock $lockAttempts $lockDelay 2 60 } catch { $lockToken = '' }
    if ($lockToken) {
        try {
            $expiry = Get-CodexAccessTokenExpiry
            $now = Get-UnixSeconds
            if ($null -ne $expiry -and $expiry - $now -le $tokenRefreshWindowSeconds -and -not (Test-TokenRefreshAttemptRecent)) {
                try { Write-TokenRefreshAttempt } catch { }
                [void] (Invoke-CodexTokenRefresh)
            }
        } finally { Release-OwnedLock $tokenRefreshLock $lockToken }
    }
    $expiry = Get-CodexAccessTokenExpiry
    $now = Get-UnixSeconds
    if ($null -eq $expiry -or $expiry - $now -gt $tokenRefreshWindowSeconds) {
        Remove-Item -LiteralPath $tokenRefreshAttemptFile -Force -ErrorAction SilentlyContinue
        return 0
    }
    if ($expiry -gt $now) { return 0 }
    if (-not $Quiet) { Write-ExpiredCodexTokenFailure }
    return 16
}

function Sync-Session {
    [IO.Directory]::CreateDirectory($bridgeAuthDir) | Out-Null
    Protect-PrivatePath $bridgeAuthDir $true

    # A negative observation may race a valid publisher. Own the publication
    # boundary and repeat the observation before deleting any bridge or
    # account-scoped state.
    while ($true) {
        $codex = Resolve-CodexCommand
        if (-not $codex) {
            Acquire-SessionSyncLock
            try {
                if (Resolve-CodexCommand) { continue }
                Clear-OwnedSessionState
            } finally { Release-SessionSyncLock }
            if ($script:codexResolutionFailure) { Write-Failure $script:codexResolutionFailure }
            else { Write-Failure 'Codex CLI was not found. Install Codex, run `claudex --login`, and retry.' }
            return 10
        }
        if (-not (Test-CodexLogin)) {
            Acquire-SessionSyncLock
            try {
                if (Test-CodexLogin) { continue }
                Clear-OwnedSessionState
            } finally { Release-SessionSyncLock }
            Write-MissingFileLoginFailure
            return 11
        }
        if (-not (Test-Path -LiteralPath $codexAuthFile -PathType Leaf)) {
            Acquire-SessionSyncLock
            try {
                if (Test-Path -LiteralPath $codexAuthFile -PathType Leaf) { continue }
                Clear-OwnedSessionState
            } finally { Release-SessionSyncLock }
            Write-Failure 'Codex is logged in, but its credentials are stored in the OS keyring.'
            Write-Failure 'Run `claudex --login` once so Codex can create a reusable file-backed local session.'
            return 13
        }
        $snapshot = Get-CodexSourceSnapshot
        if (-not $snapshot.Valid) {
            Acquire-SessionSyncLock
            try {
                $currentSnapshot = Get-CodexSourceSnapshot
                if ($currentSnapshot.Valid) { continue }
                Clear-OwnedSessionState
            } finally { Release-SessionSyncLock }
            Write-Failure 'Codex auth.json is invalid or is not a ChatGPT session. Run `claudex --login` to repair it.'
            return 14
        }
        break
    }

    $refreshStatus = Update-CodexTokenIfNeeded
    if ($refreshStatus -ne 0) { return $refreshStatus }

    foreach ($attempt in 1..3) {
        $snapshot = Get-CodexSourceSnapshot
        if (-not $snapshot.Valid) {
            Acquire-SessionSyncLock
            try {
                $currentSnapshot = Get-CodexSourceSnapshot
                if ($currentSnapshot.Valid) { continue }
                Clear-OwnedSessionState
            } finally { Release-SessionSyncLock }
            Write-Failure 'Codex auth.json is invalid or is not a ChatGPT session. Run `claudex --login` to repair it.'
            return 14
        }
        $sourceRaw = [string] $snapshot.Raw
        $source = $snapshot.Source
        $tokens = Get-JsonProperty $source 'tokens' $null
        $authModeValue = Get-JsonProperty $source 'auth_mode' $null
        $accessTokenValue = Get-JsonProperty $tokens 'access_token' $null
        $accountIdValue = Get-JsonProperty $tokens 'account_id' $null
        $authMode = if ($authModeValue -is [string]) { $authModeValue } else { '' }
        $accessToken = if ($accessTokenValue -is [string]) { $accessTokenValue } else { '' }
        $accountId = if ($accountIdValue -is [string]) { $accountIdValue } else { '' }
        $idToken = [string] (Get-JsonProperty $tokens 'id_token' '')
        if (-not $accountId) { $accountId = [string] (Get-JsonProperty (Get-IdTokenAuthClaims $idToken) 'chatgpt_account_id' '') }
        $email = Get-SafeEmailFromIdToken $idToken
        $sourceRefresh = Get-JsonStringField $sourceRaw $source 'last_refresh'
        $sourceIdentity = Get-ManagedIdentityKey $accountId $idToken $email
        $sourceFingerprint = Get-TextFingerprint $sourceRaw
        # The bridge has no refresh_token: CLIProxyAPI never refreshes a Codex
        # credential without one, so Codex stays the only party that rotates
        # the shared refresh token and its reuse detection never signs the
        # user out.
        $candidate = [ordered]@{
            type = 'codex'
            access_token = $accessToken
            id_token = $idToken
            account_id = $accountId
            last_refresh = $sourceRefresh
            disabled = $false
            expired = $false
        }
        if ($email) { $candidate['email'] = $email }

        try {
            Acquire-SessionSyncLock
            try { $currentFingerprint = Get-TextFingerprint ([IO.File]::ReadAllText($codexAuthFile)) }
            catch { $currentFingerprint = 'unreadable' }
            if ($currentFingerprint -ne $sourceFingerprint) { continue }

            $previousIdentity = ''
            $shouldWrite = $true
            if (Test-Path -LiteralPath $bridgeAuthFile -PathType Leaf) {
                try {
                    $existingRaw = [IO.File]::ReadAllText($bridgeAuthFile)
                    $existing = $existingRaw | ConvertFrom-Json
                    $previousIdentity = Get-ManagedIdentityKey ([string] (Get-JsonProperty $existing 'account_id' '')) ([string] (Get-JsonProperty $existing 'id_token' '')) ([string] (Get-JsonProperty $existing 'email' ''))
                    $existingRefresh = Get-JsonStringField $existingRaw $existing 'last_refresh'
                    # Only a JSON true disables or expires the bridge, as on
                    # Unix. CLIProxyAPI writes expired as an RFC3339 string.
                    $existingDisabled = (Get-JsonProperty $existing 'disabled' $false) -is [bool] -and [bool] (Get-JsonProperty $existing 'disabled' $false)
                    $existingExpired = (Get-JsonProperty $existing 'expired' $false) -is [bool] -and [bool] (Get-JsonProperty $existing 'expired' $false)
                    $existingRefreshToken = [string] (Get-JsonProperty $existing 'refresh_token' '')
                    $existingEmail = [string] (Get-JsonProperty $existing 'email' '')
                    if ($existing.type -eq 'codex' -and $existing.access_token -and
                        $existing.account_id -eq $accountId -and
                        $existing.access_token -eq $accessToken -and
                        $existingRefreshToken.Length -eq 0 -and
                        ([string] (Get-JsonProperty $existing 'id_token' '')) -eq $idToken -and
                        $existingEmail -eq $email -and
                        -not $existingDisabled -and -not $existingExpired -and
                        [string]::CompareOrdinal($existingRefresh, $sourceRefresh) -ge 0) {
                        $shouldWrite = $false
                    }
                } catch { $shouldWrite = $true }
            }
            if ($shouldWrite) {
                Initialize-CredentialSyncCleanup
                $script:sessionTemporary = Join-Path $bridgeAuthDir ('.codex-session-' + [guid]::NewGuid().ToString('N') + '.tmp')
                [Claudex.CredentialSyncCleanup]::TrackTemporary($script:sessionTemporary)
                $publishedText = ($candidate | ConvertTo-Json -Compress) + "`n"
                [IO.File]::WriteAllText($script:sessionTemporary, $publishedText, $utf8)
                Protect-PrivatePath $script:sessionTemporary $false
                if (-not $previousIdentity -or $previousIdentity -ne $sourceIdentity) { Clear-AccountScopedState }
                $publishedFingerprint = Get-TextFingerprint $publishedText
                Invoke-SessionPublishTestPause
                Move-Item -LiteralPath $script:sessionTemporary -Destination $bridgeAuthFile -Force
                $script:sessionTemporary = ''
                [Claudex.CredentialSyncCleanup]::ClearTemporaryTracking()
                Protect-PrivatePath $bridgeAuthFile $false
                # A logout that gave up waiting for this lock clears the bridge
                # without it, so a synchronization stalled between its source
                # check and the publication above could otherwise restore a
                # session after logout. Codex removes its source before Claudex
                # clears the bridge, so checking the source after publishing
                # closes that window. Any other change, such as Codex refreshing
                # its token, is published by the next attempt.
                if (-not (Test-Path -LiteralPath $codexAuthFile)) {
                    try { $bridgeFingerprint = Get-TextFingerprint ([IO.File]::ReadAllText($bridgeAuthFile)) }
                    catch { $bridgeFingerprint = '' }
                    if ($bridgeFingerprint -eq $publishedFingerprint) { Clear-OwnedSessionState }
                    Write-Failure 'Codex logged out during synchronization; the local Claudex bridge session was withdrawn.'
                    return 11
                }
                try { $afterFingerprint = Get-TextFingerprint ([IO.File]::ReadAllText($codexAuthFile)) }
                catch { $afterFingerprint = 'unreadable' }
                if ($afterFingerprint -ne $sourceFingerprint) { continue }
            }
            $script:lastSessionSyncFingerprint = $sourceFingerprint
            return 0
        } finally {
            Clear-SensitiveSessionState
        }
    }

    Write-Failure 'Codex credentials changed repeatedly during synchronization; retry.'
    return 15
}

function Get-AuthFingerprint {
    if (-not (Test-Path -LiteralPath $codexAuthFile -PathType Leaf)) { return 'missing' }
    try { return Get-TextFingerprint ([IO.File]::ReadAllText($codexAuthFile)) }
    catch { return 'unreadable' }
}

function Test-WatchParentCurrent {
    $process = Get-Process -Id $ParentProcessId -ErrorAction SilentlyContinue
    if ($null -eq $process) { return $false }
    if ([string]::IsNullOrWhiteSpace($ParentProcessIdentity)) { return $true }
    try { return ([string] $process.StartTime.ToUniversalTime().Ticks) -eq $ParentProcessIdentity }
    catch { return $false }
}

function Get-ManagedBackgroundRegistryState {
    $privateNames = @(
        'BUN_OPTIONS',
        'ANTHROPIC_BASE_URL', 'ANTHROPIC_AUTH_TOKEN', 'ANTHROPIC_API_KEY',
        'CLAUDE_CODE_OAUTH_TOKEN', 'ANTHROPIC_CUSTOM_HEADERS',
        'CLAUDE_CODE_USE_BEDROCK', 'CLAUDE_CODE_USE_VERTEX', 'CLAUDE_CODE_USE_FOUNDRY',
        'ANTHROPIC_BEDROCK_BASE_URL', 'ANTHROPIC_BEDROCK_MANTLE_BASE_URL',
        'ANTHROPIC_VERTEX_BASE_URL', 'ANTHROPIC_VERTEX_PROJECT_ID',
        'ANTHROPIC_FOUNDRY_BASE_URL', 'ANTHROPIC_FOUNDRY_RESOURCE', 'ANTHROPIC_FOUNDRY_API_KEY',
        'ANTHROPIC_MODEL', 'ANTHROPIC_SMALL_FAST_MODEL', 'ANTHROPIC_SMALL_FAST_MODEL_AWS_REGION',
        'ANTHROPIC_CUSTOM_MODEL_OPTION', 'ANTHROPIC_CUSTOM_MODEL_OPTION_NAME',
        'ANTHROPIC_CUSTOM_MODEL_OPTION_DESCRIPTION',
        'ANTHROPIC_DEFAULT_FABLE_MODEL', 'ANTHROPIC_DEFAULT_OPUS_MODEL',
        'ANTHROPIC_DEFAULT_SONNET_MODEL', 'ANTHROPIC_DEFAULT_HAIKU_MODEL',
        'ANTHROPIC_DEFAULT_FABLE_MODEL_NAME', 'ANTHROPIC_DEFAULT_OPUS_MODEL_NAME',
        'ANTHROPIC_DEFAULT_SONNET_MODEL_NAME', 'ANTHROPIC_DEFAULT_HAIKU_MODEL_NAME',
        'ANTHROPIC_DEFAULT_FABLE_MODEL_DESCRIPTION', 'ANTHROPIC_DEFAULT_OPUS_MODEL_DESCRIPTION',
        'ANTHROPIC_DEFAULT_SONNET_MODEL_DESCRIPTION', 'ANTHROPIC_DEFAULT_HAIKU_MODEL_DESCRIPTION',
        'ANTHROPIC_DEFAULT_FABLE_MODEL_SUPPORTED_CAPABILITIES',
        'ANTHROPIC_DEFAULT_OPUS_MODEL_SUPPORTED_CAPABILITIES',
        'ANTHROPIC_DEFAULT_SONNET_MODEL_SUPPORTED_CAPABILITIES',
        'ANTHROPIC_DEFAULT_HAIKU_MODEL_SUPPORTED_CAPABILITIES',
        'CLAUDE_CODE_AUTO_MODE_MODEL', 'CLAUDE_CODE_BG_CLASSIFIER_MODEL', 'CLAUDE_CODE_SUBAGENT_MODEL',
        'CLAUDE_CODE_ALWAYS_ENABLE_EFFORT', 'CLAUDE_CODE_MAX_TOOL_USE_CONCURRENCY', 'CLAUDE_CODE_MAX_RETRIES',
        'CLAUDE_CODE_MAX_CONTEXT_TOKENS', 'CLAUDE_CODE_AUTO_COMPACT_WINDOW', 'CLAUDE_CODE_DISABLE_1M_CONTEXT',
        'CLAUDEX_PROXY_TOKEN', 'CLAUDEX_PROXY_URL', 'CLAUDEX_PROXY_CONFIG', 'CLAUDEX_PROXY_BIN',
        'CLAUDEX_CODEX_AUTH_FILE', 'CLAUDEX_CODEX_SOURCE_AUTH_FILE', 'CLAUDEX_MANAGED_SESSION',
        'CLAUDEX_CHATGPT_PLAN_LABEL', 'CLAUDEX_SESSION_MODE', 'CLAUDEX_MODEL_MODE',
        'CLAUDEX_INTERACTIVE_TUI', 'CLAUDEX_NO_SESSION_PERSISTENCE', 'CLAUDEX_INSTRUCTION_BRIDGE',
        'CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD', 'CLAUDE_CODE_EFFORT_LEVEL',
        'CLAUDE_CODE_NO_FLICKER', 'CLAUDE_CODE_ACCESSIBILITY'
    )
    $saved = @{}
    foreach ($name in $privateNames) {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
        Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue
    }
    try {
        $claude = Get-Command claude -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $claude) { return 'unknown' }
        $global:LASTEXITCODE = $null
        $savedErrorPreference = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $raw = (& $claude.Source agents --json 2>$null | Out-String)
        } finally {
            $ErrorActionPreference = $savedErrorPreference
        }
        if (($null -ne $LASTEXITCODE -and $LASTEXITCODE -ne 0) -or -not $raw.TrimStart().StartsWith('[')) { return 'unknown' }
        try { $records = $raw | ConvertFrom-Json } catch { return 'unknown' }
        if ($null -eq $records) {
            if ($raw -match '^\s*\[\s*\]\s*$') { return 'empty' }
            return 'unknown'
        }
        if ($records -is [Array] -and $records.Count -eq 0) { return 'empty' }
        return 'active'
    } finally {
        foreach ($name in $saved.Keys) {
            if ($null -eq $saved[$name]) { Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue }
            else { [Environment]::SetEnvironmentVariable($name, [string] $saved[$name], 'Process') }
        }
    }
}

function Watch-Session {
    if ($ParentProcessId -le 1) { Write-Failure 'watch requires a valid parent process ID.'; return 2 }
    $interval = 2
    if ($env:CLAUDEX_AUTH_WATCH_SECONDS) {
        if (-not [int]::TryParse($env:CLAUDEX_AUTH_WATCH_SECONDS, [ref] $interval) -or $interval -lt 1 -or $interval -gt 60) {
            Write-Failure 'CLAUDEX_AUTH_WATCH_SECONDS must be an integer from 1 to 60.'
            return 2
        }
    }
    if ([string]::IsNullOrWhiteSpace($ParentProcessIdentity)) {
        $script:ParentProcessIdentity = Get-ProcessIdentity $ParentProcessId
    }
    # Advance the baseline only to the fingerprint of the exact coherent source
    # snapshot Sync-Session verified and published. Any overlapping source
    # change remains different on the next poll, including an ABA change.
    $fingerprint = Get-AuthFingerprint
    try {
        $initialResult = Sync-Session
        if ($initialResult -eq 0 -and $script:lastSessionSyncFingerprint) {
            $fingerprint = $script:lastSessionSyncFingerprint
        }
    } catch { }
    if ($env:CLAUDEX_TEST_MODE -eq '1' -and
        $env:CLAUDEX_TEST_AUTH_WATCH_AFTER_INITIAL_SYNC_READY_FILE -and
        $env:CLAUDEX_TEST_AUTH_WATCH_AFTER_INITIAL_SYNC_CONTINUE_FILE) {
        [IO.File]::WriteAllText($env:CLAUDEX_TEST_AUTH_WATCH_AFTER_INITIAL_SYNC_READY_FILE, "ready`n", $utf8)
        while (-not (Test-Path -LiteralPath $env:CLAUDEX_TEST_AUTH_WATCH_AFTER_INITIAL_SYNC_CONTINUE_FILE)) {
            Start-Sleep -Milliseconds 20
        }
    }
    if ($env:CLAUDEX_AUTH_WATCH_READY_FILE) {
        [IO.File]::WriteAllText($env:CLAUDEX_AUTH_WATCH_READY_FILE, "ready`n", $utf8)
    }
    $emptyPolls = 0
    $failedFingerprint = ''
    $failureBackoff = 0
    $retryAfter = [DateTime]::MinValue
    $tokenCheckSeconds = 60
    $testTokenCheckSeconds = 0
    if ($env:CLAUDEX_TEST_MODE -eq '1' -and [int]::TryParse([string] $env:CLAUDEX_TEST_TOKEN_CHECK_SECONDS, [ref] $testTokenCheckSeconds) -and $testTokenCheckSeconds -gt 0) {
        $tokenCheckSeconds = $testTokenCheckSeconds
    }
    $nextTokenCheck = [DateTime]::UtcNow.AddSeconds($tokenCheckSeconds)
    $cachedExpiryFingerprint = ''
    $cachedExpiry = $null
    while ($true) {
        if (Test-WatchParentCurrent) { $emptyPolls = 0 }
        elseif ($BackgroundWatch) {
            $registryState = Get-ManagedBackgroundRegistryState
            if ($registryState -eq 'active') { $emptyPolls = 0 }
            elseif ($registryState -eq 'empty') {
                $emptyPolls++
                if ($emptyPolls -ge 3) { break }
            } else { $emptyPolls = 0 }
        } else { break }
        Start-Sleep -Seconds $interval
        # A multi day session outlives the access token. Ask Codex to refresh
        # it before expiry; the changed auth.json is then synchronized below.
        if ([DateTime]::UtcNow -ge $nextTokenCheck) {
            $nextTokenCheck = [DateTime]::UtcNow.AddSeconds($tokenCheckSeconds)
            if ($cachedExpiryFingerprint -ne $fingerprint) {
                $cachedExpiry = Get-CodexAccessTokenExpiry
                $cachedExpiryFingerprint = $fingerprint
            }
            if ($null -ne $cachedExpiry -and ($cachedExpiry - (Get-UnixSeconds)) -le $tokenRefreshWindowSeconds) {
                try { [void] (Update-CodexTokenIfNeeded -Quiet) } catch { }
                $cachedExpiryFingerprint = ''
            }
        }
        $next = Get-AuthFingerprint
        if ($next -eq $fingerprint) { continue }
        # The same rejected content is retried only with exponential backoff;
        # a different content is synchronized at the next poll.
        if ($next -eq $failedFingerprint -and [DateTime]::UtcNow -lt $retryAfter) { continue }
        $synchronized = $false
        try {
            $result = Sync-Session
            if ($result -eq 0 -and $script:lastSessionSyncFingerprint) {
                $fingerprint = $script:lastSessionSyncFingerprint
                $synchronized = $true
            }
        } catch { }
        if ($synchronized -or $next -eq 'missing') {
            # A missing source has already cleared the bridge. Wait quietly
            # for the next login.
            if (-not $synchronized) { $fingerprint = $next }
            $failedFingerprint = ''
            $failureBackoff = 0
        } else {
            $failureBackoff = if ($next -eq $failedFingerprint) { $failureBackoff * 2 } else { $interval * 2 }
            if ($failureBackoff -gt 60) { $failureBackoff = 60 }
            $failedFingerprint = $next
            $retryAfter = [DateTime]::UtcNow.AddSeconds($failureBackoff)
        }
    }
    if ($env:CLAUDEX_TEST_MODE -eq '1' -and $env:CLAUDEX_TEST_AUTH_WATCH_EXIT_FILE) {
        [IO.File]::WriteAllText($env:CLAUDEX_TEST_AUTH_WATCH_EXIT_FILE, "exited`n", $utf8)
    }
    return 0
}

switch ($Action) {
    'watch' {
        $result = Watch-Session
        exit $result
    }
    'login' {
        $codex = Resolve-CodexCommand
        if (-not $codex) {
            if ($script:codexResolutionFailure) { Write-Failure $script:codexResolutionFailure }
            else { Write-Failure 'Codex CLI was not found. Install Codex and retry.' }
            exit 10
        }
        Write-Output 'Claudex is opening the official Codex sign-in flow...'
        Invoke-CodexCommand -Codex $codex -Arguments @('-c', "cli_auth_credentials_store='file'", 'login')
        if ($script:lastCodexCommandExitCode -ne 0) { exit $script:lastCodexCommandExitCode }
        # A new sign in starts a new refresh history.
        Remove-Item -LiteralPath $tokenRefreshAttemptFile -Force -ErrorAction SilentlyContinue
        $result = Sync-Session
        if ($result -ne 0) { exit $result }
        Write-Output 'Codex authentication is ready for Claudex.'
    }
    'logout' {
        # Logout always tears down the bridge. When another synchronization
        # holds the lock past the timeout, clear without it: once Codex has
        # logged out its source is gone, so a racing synchronization cannot
        # publish it again.
        $locked = $true
        try { Acquire-SessionSyncLock }
        catch {
            $locked = $false
            Write-Failure "$($_.Exception.Message) Logging out without the synchronization lock."
        }
        try {
            $codex = Resolve-CodexCommand
            if ($codex) {
                Invoke-CodexCommand -Codex $codex -Arguments @('-c', "cli_auth_credentials_store='file'", 'logout')
                $exitCode = $script:lastCodexCommandExitCode
            } else { $exitCode = 10 }
            if ($locked) { Clear-OwnedSessionState }
            else {
                Remove-BridgeSession
                Remove-AccountScopedState
            }
            Remove-Item -LiteralPath $tokenRefreshAttemptFile -Force -ErrorAction SilentlyContinue
        }
        finally { Release-SessionSyncLock }
        if ($exitCode -ne 0) {
            if ($codex) { Write-Failure 'Codex logout failed, but the local Claudex bridge session was cleared.' }
            elseif ($script:codexResolutionFailure) { Write-Failure "$($script:codexResolutionFailure) The local Claudex bridge session was cleared." }
            else { Write-Failure 'Codex CLI was not found; the local Claudex bridge session was cleared.' }
            exit $exitCode
        }
        Write-Output 'Codex and Claudex are logged out.'
    }
    'status' {
        $result = Sync-Session
        if ($result -ne 0) { exit $result }
        Write-Output 'Codex authentication: ready (shared ChatGPT session)'
        Write-Output "Credential source: $codexAuthFile"
        Write-Output 'Credential handling: local synchronization only; secrets are never printed or committed'
    }
    default {
        $result = Sync-Session
        if ($result -ne 0) { exit $result }
    }
}
