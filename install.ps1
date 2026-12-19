param([switch] $Login)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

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

function Get-AbsoluteInstallDirectory([string] $Value, [string] $VariableName) {
    try {
        $location = Get-Location
        if ($location.Provider.Name -ne 'FileSystem') { throw 'the current PowerShell location is not a filesystem directory' }
        $candidate = if ([IO.Path]::IsPathRooted($Value)) { $Value } else { Join-Path $location.Path $Value }
        return [IO.Path]::GetFullPath($candidate)
    } catch {
        [Console]::Error.WriteLine("install.ps1: $VariableName could not be resolved to an absolute filesystem path: $($_.Exception.Message)")
        exit 1
    }
}

$root = $PSScriptRoot
$proxyVersion = '8.1.31'
# Managed Node.js fallback: an exact release with SHA-256 digests pinned in
# Install-ManagedNode for every archive this installer can download.
$managedNodeVersion = '22.24.0'
$installBackupGenerations = 5
$requestedBinDir = if ($env:CLAUDEX_BIN_DIR) { $env:CLAUDEX_BIN_DIR } else { Join-Path $env:USERPROFILE '.local\bin' }
$requestedConfigDir = if ($env:CLAUDEX_CONFIG_DIR) { $env:CLAUDEX_CONFIG_DIR } else { Join-Path $env:USERPROFILE '.config\claudex' }
$binDir = Get-AbsoluteInstallDirectory $requestedBinDir 'CLAUDEX_BIN_DIR'
# Only the default launcher directory, or one this run creates, is made
# private. An existing custom CLAUDEX_BIN_DIR keeps its ACL.
$defaultBinDir = Get-AbsoluteInstallDirectory (Join-Path $env:USERPROFILE '.local\bin') 'the default launcher directory'
$binDirIsDefault = $binDir.TrimEnd('\', '/').Equals($defaultBinDir.TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase)
$binDirPreexisted = Test-Path -LiteralPath $binDir -PathType Container
$configDir = Get-AbsoluteInstallDirectory $requestedConfigDir 'CLAUDEX_CONFIG_DIR'
$managedBinDir = Join-Path $configDir 'bin'
$managedNodeDir = Join-Path $configDir 'node'
$managedProxy = Join-Path $managedBinDir "cliproxyapi-$proxyVersion.exe"
$authDir = Join-Path $configDir 'codex-accounts'
$envFile = Join-Path $configDir 'env'
$settingsTarget = Join-Path $configDir 'settings.json'
$statuslineTarget = Join-Path $configDir 'statusline.ps1'
$usageLimitTarget = Join-Path $configDir 'usage-limit.ps1'
$codexSessionTarget = Join-Path $configDir 'codex-session.ps1'
$usageSkillTarget = Join-Path $configDir 'skills\usage-limit\SKILL.md'
$preloadTarget = Join-Path $configDir 'preload.cjs'
$skillBridgeTarget = Join-Path $configDir 'skill-bridge.cjs'
$selfUpdateTarget = Join-Path $configDir 'self-update.ps1'
$installReceiptTarget = Join-Path $configDir 'install.json'
$proxyConfigTarget = Join-Path $configDir 'cliproxyapi.yaml'
$runDir = Join-Path $configDir 'run'
$installLockPath = Join-Path $runDir 'install.lock'
$usageCacheDir = Join-Path $configDir 'usage-cache'
$launcherTarget = Join-Path $binDir 'claudex.ps1'
$cmdTarget = Join-Path $binDir 'claudex.cmd'
$proxyPortText = if ($env:CLAUDEX_PROXY_PORT) { $env:CLAUDEX_PROXY_PORT } else { '8318' }
$skipDependencies = $env:CLAUDEX_SKIP_DEPENDENCY_INSTALL -eq '1'
$allowNodeMigration = -not $skipDependencies -or $env:CLAUDEX_ALLOW_NODE_INSTALL -eq '1'
$skipService = $env:CLAUDEX_SKIP_SERVICE_START -eq '1'
$utf8 = New-Object Text.UTF8Encoding($false)
$callerProxyUrlSet = Test-Path Env:CLAUDEX_PROXY_URL
$callerProxyUrl = [string] $env:CLAUDEX_PROXY_URL
$callerProxyPortSet = Test-Path Env:CLAUDEX_PROXY_PORT
$installLockOwned = $false
$installLockNonce = ''
$codexInstalledBinDir = ''
$claudeInstalledBinDir = ''
$packageManagedInstall = $env:CLAUDEX_PACKAGE_ROOT -or $env:CLAUDEX_INSTALL_METHOD -in @('homebrew', 'scoop', 'winget')
$installTransaction = $null
$isWindowsPlatform = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT
# The user PATH lives in HKCU\Environment, usually as REG_EXPAND_SZ with
# %VARIABLE% references. Environment.GetEnvironmentVariable expands those
# references and SetEnvironmentVariable writes REG_SZ, which would freeze every
# entry into a literal path. Read and write the raw value and kind instead.
# Tests point CLAUDEX_TEST_USER_ENVIRONMENT_KEY at a scratch subkey below
# HKCU\Software\ClaudexTest so the real user PATH is never modified.
$userEnvironmentKeyPath = if ($env:CLAUDEX_TEST_USER_ENVIRONMENT_KEY -like 'Software\ClaudexTest\*') { $env:CLAUDEX_TEST_USER_ENVIRONMENT_KEY } else { 'Environment' }
$userPathChanged = $false
# The exact entries this run prepended to the user PATH, so a rollback removes
# only those and keeps any change another program made meanwhile.
$userPathAdditions = New-Object System.Collections.Generic.List[string]
function Get-UserPathValue {
    $state = [pscustomobject]@{ Exists = $false; Value = ''; Kind = [Microsoft.Win32.RegistryValueKind]::ExpandString }
    if (-not $isWindowsPlatform) {
        $value = [Environment]::GetEnvironmentVariable('Path', 'User')
        if ($null -ne $value) { $state.Exists = $true; $state.Value = $value }
        return $state
    }
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($userEnvironmentKeyPath, $false)
    if ($null -eq $key) { return $state }
    try {
        $name = @($key.GetValueNames() | Where-Object { $_ -ieq 'Path' }) | Select-Object -First 1
        if ($name) {
            $state.Exists = $true
            $state.Value = [string] $key.GetValue($name, '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            $state.Kind = $key.GetValueKind($name)
        }
    } finally { $key.Dispose() }
    return $state
}
function Set-UserPathValue($State) {
    if (-not $isWindowsPlatform) {
        [Environment]::SetEnvironmentVariable('Path', $(if ($State.Exists) { $State.Value } else { $null }), 'User')
        return
    }
    $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($userEnvironmentKeyPath)
    try {
        if ($State.Exists) { $key.SetValue('Path', [string] $State.Value, $State.Kind) }
        else { $key.DeleteValue('Path', $false) }
    } finally { $key.Dispose() }
    if ($userEnvironmentKeyPath -eq 'Environment') {
        # Clearing an unset variable makes .NET broadcast WM_SETTINGCHANGE, so
        # new shells see the PATH update exactly as before.
        [Environment]::SetEnvironmentVariable('CLAUDEX_PATH_REFRESH', $null, 'User')
    }
}
$userPathBeforeInstall = Get-UserPathValue
function Remove-UserPathAdditions {
    if ($userPathAdditions.Count -eq 0) { return }
    $current = Get-UserPathValue
    if (-not $current.Exists) { return }
    $pathSeparator = [string] [IO.Path]::PathSeparator
    $pending = New-Object System.Collections.Generic.List[string]
    foreach ($addition in $userPathAdditions) { $pending.Add($addition) }
    $remaining = New-Object System.Collections.Generic.List[string]
    foreach ($entry in @($current.Value -split [regex]::Escape($pathSeparator))) {
        $match = -1
        for ($index = 0; $index -lt $pending.Count; $index++) { if ($pending[$index] -ceq $entry) { $match = $index; break } }
        if ($match -ge 0) { $pending.RemoveAt($match) } else { $remaining.Add($entry) }
    }
    $value = $remaining -join $pathSeparator
    if ($value -ceq $current.Value) { return }
    if (-not $value -and -not $userPathBeforeInstall.Exists) {
        Set-UserPathValue ([pscustomobject]@{ Exists = $false; Value = ''; Kind = $current.Kind })
    } else {
        Set-UserPathValue ([pscustomobject]@{ Exists = $true; Value = $value; Kind = $current.Kind })
    }
}

function Fail([string] $Message) {
    [Console]::Error.WriteLine("install.ps1: $Message")
    exit 1
}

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
    # A caller may deliberately place CLAUDEX_CONFIG_DIR below a directory with
    # broad inherited access. Do not carry any of those inherited entries into
    # secret state or executable/interpreted files managed by Claudex.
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

function Ensure-PrivateDirectory([string] $Path) {
    [IO.Directory]::CreateDirectory($Path) | Out-Null
    Protect-PrivatePath $Path $true
}

# An existing custom launcher directory keeps its ACL, but a launcher that
# another account can replace, or a PATH directory where it can plant other
# programs, would run as this user. Refuse a directory owned by another
# account or one where any other account may create, delete or take over
# entries.
function Assert-CustomLauncherDirectorySafe([string] $Path) {
    if (-not $isWindowsPlatform) { return }
    try { $acl = Get-Acl -LiteralPath $Path }
    catch { Fail "could not read the owner and permissions of CLAUDEX_BIN_DIR ${Path}: $($_.Exception.Message)" }
    $currentSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    # The user, SYSTEM, Administrators, TrustedInstaller and CREATOR OWNER.
    $trusted = @($currentSid, 'S-1-5-18', 'S-1-5-32-544', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464', 'S-1-3-0')
    $owner = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
    if ($owner -notin $trusted) {
        Fail "CLAUDEX_BIN_DIR $Path belongs to another account, which could replace the launcher; choose a directory you own"
    }
    # CreateFiles, AppendData, DeleteSubdirectoriesAndFiles, Delete,
    # ChangePermissions, TakeOwnership, GENERIC_ALL and GENERIC_WRITE.
    $writeMask = [int64] 0x2 -bor 0x4 -bor 0x40 -bor 0x10000 -bor 0x40000 -bor 0x80000 -bor 0x10000000 -bor 0x40000000
    foreach ($rule in @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))) {
        if ($rule.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow) { continue }
        if (($rule.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly) -ne 0) { continue }
        if ($rule.IdentityReference.Value -in $trusted) { continue }
        if ((([int64] $rule.FileSystemRights) -band $writeMask) -ne 0) {
            Fail "CLAUDEX_BIN_DIR $Path is writable by other accounts ($($rule.IdentityReference.Value)), which could replace the launcher; remove their write access or choose another directory"
        }
    }
}

function Test-TransientDownloadFailure($ErrorRecord) {
    $response = $ErrorRecord.Exception.Response
    if ($null -ne $response) {
        try {
            $statusCode = [int] $response.StatusCode
            return $statusCode -in @(408, 425, 429) -or $statusCode -ge 500
        } catch { }
    }
    if ($ErrorRecord.Exception -is [Net.WebException]) {
        return $ErrorRecord.Exception.Status -in @(
            [Net.WebExceptionStatus]::ConnectFailure,
            [Net.WebExceptionStatus]::ConnectionClosed,
            [Net.WebExceptionStatus]::KeepAliveFailure,
            [Net.WebExceptionStatus]::NameResolutionFailure,
            [Net.WebExceptionStatus]::PipelineFailure,
            [Net.WebExceptionStatus]::ProxyNameResolutionFailure,
            [Net.WebExceptionStatus]::ReceiveFailure,
            [Net.WebExceptionStatus]::SendFailure,
            [Net.WebExceptionStatus]::Timeout
        )
    }
    return $null -eq $response
}

function Get-ResponseUri($Response) {
    if ($null -eq $Response) { return $null }
    $base = $Response.PSObject.Properties['BaseResponse']
    if ($null -eq $base -or $null -eq $base.Value) { return $null }
    # Windows PowerShell exposes HttpWebResponse.ResponseUri; PowerShell 7
    # exposes the final request of HttpResponseMessage.
    $responseUri = $base.Value.PSObject.Properties['ResponseUri']
    if ($null -ne $responseUri -and $null -ne $responseUri.Value) { return [Uri] $responseUri.Value }
    $requestMessage = $base.Value.PSObject.Properties['RequestMessage']
    if ($null -ne $requestMessage -and $null -ne $requestMessage.Value) {
        $requestUri = $requestMessage.Value.PSObject.Properties['RequestUri']
        if ($null -ne $requestUri -and $null -ne $requestUri.Value) { return [Uri] $requestUri.Value }
    }
    return $null
}

function Receive-FileWithRetry([string] $Uri, [string] $Destination, [int] $TimeoutSeconds = 180, [switch] $RequireHttps) {
    $webRequestCmd = Get-Command Invoke-WebRequest -ErrorAction SilentlyContinue
    $useMockedWebRequest = ($null -ne $webRequestCmd -and $webRequestCmd.CommandType -eq 'Function')
    $lastError = $null
    for ($attempt = 1; $attempt -le 4; $attempt++) {
        Remove-Item -LiteralPath $Destination -Force -ErrorAction SilentlyContinue
        try {
            if ($RequireHttps -and -not $useMockedWebRequest) {
                $currentUri = [Uri] $Uri
                if (-not $currentUri.IsAbsoluteUri -or $currentUri.Scheme -cne 'https') {
                    throw "the download from $Uri did not stay on HTTPS"
                }
                $downloaded = $false
                for ($hop = 0; $hop -le 5; $hop++) {
                    $request = [Net.HttpWebRequest]::Create($currentUri)
                    $request.AllowAutoRedirect = $false
                    $request.Timeout = $TimeoutSeconds * 1000
                    $request.ReadWriteTimeout = $TimeoutSeconds * 1000
                    $request.UserAgent = 'Claudex-Installer'
                    $response = $null
                    try {
                        $response = [Net.HttpWebResponse] $request.GetResponse()
                    } catch [Net.WebException] {
                        if ($null -ne $_.Exception.Response) {
                            $response = [Net.HttpWebResponse] $_.Exception.Response
                        } else { throw }
                    }
                    try {
                        $code = [int] $response.StatusCode
                        if ($code -in @(301, 302, 303, 307, 308)) {
                            $location = $response.Headers['Location']
                            if (-not $location) { throw "permanent: redirect from $currentUri had no Location header" }
                            $nextUri = New-Object Uri($currentUri, $location)
                            if ($nextUri.Scheme -cne 'https') {
                                throw "the download from $Uri did not stay on HTTPS"
                            }
                            $currentUri = $nextUri
                            continue
                        }
                        if ($code -lt 200 -or $code -ge 300) {
                            if ($code -in @(408, 425, 429) -or $code -ge 500) {
                                throw "HTTP $code downloading $currentUri"
                            }
                            throw "permanent: HTTP $code downloading $currentUri"
                        }
                        $stream = $response.GetResponseStream()
                        $fileStream = [IO.File]::Open($Destination, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
                        try { $stream.CopyTo($fileStream) } finally { $fileStream.Dispose(); $stream.Dispose() }
                        $downloaded = $true
                        break
                    } finally {
                        if ($null -ne $response) { $response.Dispose() }
                    }
                }
                if (-not $downloaded) { throw "too many redirects downloading $Uri" }
            } else {
                $supportsPassThru = (-not $useMockedWebRequest) -or $webRequestCmd.Parameters.ContainsKey('PassThru')
                if ($RequireHttps -and $supportsPassThru) {
                    $response = Invoke-WebRequest -UseBasicParsing -Uri $Uri -OutFile $Destination -TimeoutSec $TimeoutSeconds -PassThru
                    $finalUri = Get-ResponseUri $response
                    if ($null -eq $finalUri -or -not $finalUri.IsAbsoluteUri -or $finalUri.Scheme -cne 'https') {
                        throw "the download from $Uri did not stay on HTTPS"
                    }
                } else {
                    if ($RequireHttps) {
                        $checkedUri = [Uri] $Uri
                        if (-not $checkedUri.IsAbsoluteUri -or $checkedUri.Scheme -cne 'https') {
                            throw "the download from $Uri did not stay on HTTPS"
                        }
                    }
                    Invoke-WebRequest -UseBasicParsing -Uri $Uri -OutFile $Destination -TimeoutSec $TimeoutSeconds | Out-Null
                }
            }
        } catch {
            Remove-Item -LiteralPath $Destination -Force -ErrorAction SilentlyContinue
            $lastError = $_
            if ($_.Exception.Message -like '*did not stay on HTTPS*' -or
                $_.Exception.Message -like '*too many redirects*' -or
                $_.Exception.Message -like 'permanent:*') { throw }
            if ($attempt -eq 4 -or -not (Test-TransientDownloadFailure $_)) { throw }
            Start-Sleep -Seconds ([Math]::Pow(2, $attempt - 1))
            continue
        }
        Protect-PrivatePath $Destination $false
        return
    }
    throw $lastError
}

function Copy-FileAtomic([string] $Source, [string] $Destination) {
    $parent = Split-Path $Destination -Parent
    if (-not [IO.Directory]::Exists($parent)) { Ensure-PrivateDirectory $parent }
    $temporary = Join-Path $parent ('.' + (Split-Path $Destination -Leaf) + '.' + [guid]::NewGuid().ToString('N') + '.tmp')
    $backup = Join-Path $parent ('.' + (Split-Path $Destination -Leaf) + '.' + [guid]::NewGuid().ToString('N') + '.bak')
    try {
        [IO.File]::Copy($Source, $temporary, $true)
        Protect-PrivatePath $temporary $false
        if ([IO.File]::Exists($Destination)) {
            [IO.File]::Replace($temporary, $Destination, $backup, $true)
            Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue
        } else {
            [IO.File]::Move($temporary, $Destination)
        }
        Protect-PrivatePath $Destination $false
    } finally {
        if ([IO.File]::Exists($temporary)) { Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue }
        if ([IO.File]::Exists($backup)) { Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue }
    }
}

function Write-TextAtomic([string] $Path, [string] $Value) {
    $parent = Split-Path $Path -Parent
    Ensure-PrivateDirectory $parent
    $temporary = Join-Path $parent ('.' + (Split-Path $Path -Leaf) + '.' + [guid]::NewGuid().ToString('N') + '.tmp')
    $replacementBackup = Join-Path $parent ('.' + (Split-Path $Path -Leaf) + '.' + [guid]::NewGuid().ToString('N') + '.bak')
    try {
        [IO.File]::WriteAllText($temporary, $Value, $utf8)
        Protect-PrivatePath $temporary $false
        if (Test-Path -LiteralPath $Path -PathType Leaf) {
            [IO.File]::Replace($temporary, $Path, $replacementBackup)
        } else {
            [IO.File]::Move($temporary, $Path)
        }
        Protect-PrivatePath $Path $false
    } finally {
        Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $replacementBackup -Force -ErrorAction SilentlyContinue
    }
}

# Read a value the way the launcher does: a quoted value is literal and may be
# followed by a # comment, a value that starts with a quote but does not close
# it cleanly is unreadable ($null), and an unquoted value runs to the end of
# the line and keeps its backslashes.
function ConvertFrom-ClaudexEnvValue([string] $Value) {
    $parsed = $Value.Trim()
    if ($parsed -match '^(["''])(.*?)\1(?:\s+#.*)?$') { return $Matches[2] }
    if ($parsed.StartsWith("'") -or $parsed.StartsWith('"')) { return $null }
    return ($parsed -replace '\\ ', ' ')
}

# Installers before 1.7.0 wrote CLAUDEX_PROXY_TOKEN unquoted (as a plain
# NAME=value line) whenever their reader, which removed only a matching pair
# of outer quotes, returned it unchanged, and read it back literally. A token
# from the caller's environment could start with a quote, so such a line
# starts with a quote but does not end with the same quote; installers from
# 1.7.0 on never write that shape. Launchers before 1.7.0 also read it
# literally, so that literal value is the key the proxy, and any custom proxy
# config, already uses: keep it, written quoted, so nothing changes. The
# other managed keys hold a URL or an absolute Windows path, which cannot
# start with a quote in a working install, so a broken quote there is a
# typing mistake.
function Test-LegacyProxyTokenLine([string] $Line) {
    if ($Line -cnotmatch '^CLAUDEX_PROXY_TOKEN=(.*)$') { return $false }
    $value = $Matches[1].Trim()
    if ($value.Length -eq 0) { return $false }
    $quote = $value.Substring(0, 1)
    return ($quote -ceq '"' -or $quote -ceq "'") -and ($value.Length -eq 1 -or -not $value.EndsWith($quote))
}

# The launcher refuses to start on a value with an unterminated quote, and the
# Unix installer stops when sourcing such a line fails, so stop the same way
# and name the line: a self update then keeps the working release.
function Assert-ClaudexEnvFileReadable {
    if (-not (Test-Path -LiteralPath $envFile -PathType Leaf)) { return }
    $lineNumber = 0
    foreach ($line in [IO.File]::ReadAllLines($envFile)) {
        $lineNumber++
        if ($line -cnotmatch '^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$') { continue }
        $lineName = $Matches[1]
        $lineValue = $Matches[2]
        if ($null -eq (ConvertFrom-ClaudexEnvValue $lineValue) -and -not (Test-LegacyProxyTokenLine $line)) {
            Fail "$envFile line $lineNumber ($lineName) has an unterminated quote or text after a closing quote; write NAME=value or NAME=`"value`", put comments on their own line, then run the installer again."
        }
    }
}

# An existing unquoted value may start with ~ for the home directory, which the
# launcher expands; expand it the same way before reusing the value.
function Expand-ClaudexEnvHome([string] $Value) {
    if ($Value -ceq '~' -or $Value.StartsWith('~/') -or $Value.StartsWith('~\')) { return $env:USERPROFILE + $Value.Substring(1) }
    return $Value
}

# Write the value unquoted when it reads back unchanged, otherwise quoted (a
# value may start with a quote, for example); fail only when no form round
# trips.
function ConvertTo-ClaudexEnvLine([string] $Name, [string] $Value) {
    if ($Value.Contains("`r") -or $Value.Contains("`n")) { Fail "$Name contains an unsupported newline" }
    foreach ($candidate in @($Value, ('"' + $Value + '"'), ("'" + $Value + "'"))) {
        if ((ConvertFrom-ClaudexEnvValue $candidate) -ceq $Value) { return "$Name=$candidate" }
    }
    Fail "$Name cannot be represented exactly in the cross-platform Claudex environment file"
}

function Get-NodeMajorVersion {
    $nodeCommand = Get-Command node -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $nodeCommand) { return 0 }
    $savedErrorPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $versionText = [string] ((& $nodeCommand.Source --version 2>$null | Select-Object -First 1))
    } catch { return 0 } finally {
        $ErrorActionPreference = $savedErrorPreference
    }
    $major = 0
    if ($versionText -cmatch '^v?(\d+)(?:\.|$)' -and [int]::TryParse($Matches[1], [ref] $major)) { return $major }
    return 0
}

function Add-ProcessPathFirst([string] $Directory) {
    if (-not (Test-Path -LiteralPath $Directory -PathType Container)) { return }
    $separator = [IO.Path]::PathSeparator
    $entries = @($env:PATH -split [regex]::Escape([string] $separator) | Where-Object { $_ -and $_ -ne $Directory })
    $env:PATH = (@($Directory) + $entries) -join $separator
}

function Install-ManagedNode {
    $architecture = [Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString().ToLowerInvariant()
    # Digests of the official nodejs.org archives, hashed independently from
    # the downloaded files and matched against the signed SHASUMS256.txt.
    switch ($architecture) {
        'x64' { $nodeArch = 'x64'; $nodeSha256 = '4263b6f719b291ceec663d4416100e745429f3981e76eb97d362409e635e3366' }
        'arm64' { $nodeArch = 'arm64'; $nodeSha256 = '05f458a6f16a9f035b1ee8e007416892b081fc3e3ce89f8f60feba99a8efae61' }
        default { Fail "Node.js 18 or newer is unavailable for Windows/$architecture" }
    }
    $arch = $nodeArch
    $temporary = Join-Path $configDir ('.node-install-' + [guid]::NewGuid().ToString('N'))
    Ensure-PrivateDirectory $temporary
    try {
        if ($env:CLAUDEX_TEST_MODE -eq '1' -and $env:CLAUDEX_TEST_MANAGED_NODE_DIR) {
            $source = $env:CLAUDEX_TEST_MANAGED_NODE_DIR
            if (-not (Test-Path -LiteralPath (Join-Path $source 'node.exe') -PathType Leaf) -or
                -not (Test-Path -LiteralPath (Join-Path $source 'npm.cmd') -PathType Leaf)) {
                Fail 'managed Node test fixture is incomplete'
            }
            $extracted = Join-Path $temporary 'node-v22-test-win'
            Copy-Item -LiteralPath $source -Destination $extracted -Recurse
        } else {
            $archiveName = "node-v$managedNodeVersion-win-$arch.zip"
            $archive = Join-Path $temporary $archiveName
            [Console]::WriteLine("Downloading verified Node.js $managedNodeVersion for Windows/$arch...")
            $nodeUri = "https://nodejs.org/dist/v$managedNodeVersion/$archiveName"
            try { Receive-FileWithRetry $nodeUri $archive 300 -RequireHttps }
            catch { Fail "could not download Node.js $managedNodeVersion from ${nodeUri}: $($_.Exception.Message)" }
            $actual = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($actual -cne $nodeSha256) { Fail "official Node.js archive checksum mismatch for $archiveName" }
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            [IO.Compression.ZipFile]::ExtractToDirectory($archive, $temporary)
            $extracted = Join-Path $temporary $archiveName.Substring(0, $archiveName.Length - 4)
        }
        if (-not (Test-Path -LiteralPath (Join-Path $extracted 'node.exe') -PathType Leaf) -or
            -not (Test-Path -LiteralPath (Join-Path $extracted 'npm.cmd') -PathType Leaf)) {
            Fail 'official Node.js archive is incomplete'
        }
        $backup = "$managedNodeDir.backup.$PID.$([guid]::NewGuid().ToString('N'))"
        $hadExisting = Test-Path -LiteralPath $managedNodeDir
        if ($hadExisting) { Move-Item -LiteralPath $managedNodeDir -Destination $backup }
        try {
            Move-Item -LiteralPath $extracted -Destination $managedNodeDir
            Protect-PrivatePath $managedNodeDir $true
        } catch {
            if ($hadExisting -and -not (Test-Path -LiteralPath $managedNodeDir)) { Move-Item -LiteralPath $backup -Destination $managedNodeDir }
            throw
        }
        if ($hadExisting) { Remove-Item -LiteralPath $backup -Recurse -Force }
        Add-ProcessPathFirst $managedNodeDir
    } finally {
        Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ((Get-NodeMajorVersion) -lt 18 -or -not (Get-Command npm.cmd -ErrorAction SilentlyContinue)) {
        Fail 'verified managed Node.js was installed but is not available in PATH'
    }
}

function Invoke-DependencyManager([string] $Executable, [string[]] $Arguments) {
    $savedErrorPreference = $ErrorActionPreference
    $global:LASTEXITCODE = $null
    try {
        $ErrorActionPreference = 'Continue'
        & $Executable @Arguments *> $null
        $commandSucceeded = $?
        if ($null -ne $LASTEXITCODE) { return $LASTEXITCODE -eq 0 }
        return $commandSucceeded
    } catch { return $false } finally {
        $ErrorActionPreference = $savedErrorPreference
    }
}

function Install-NodeAndNpm {
    $existingMajor = Get-NodeMajorVersion
    if ($existingMajor -gt 0) {
        [Console]::WriteLine("Upgrading Node.js $existingMajor to Node.js 18 or newer for Claudex skill compatibility...")
    } else {
        [Console]::WriteLine('Installing Node.js 18 or newer for Claudex skill compatibility and the official Codex CLI package...')
    }
    $winget = Get-Command winget -ErrorAction SilentlyContinue
    $choco = Get-Command choco -ErrorAction SilentlyContinue
    $scoop = Get-Command scoop -ErrorAction SilentlyContinue
    $managerSucceeded = $false
    if ($winget) {
        if ($existingMajor -gt 0) {
            $managerSucceeded = Invoke-DependencyManager $winget.Source @('upgrade', '--id', 'OpenJS.NodeJS.LTS', '--exact', '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity')
            if (-not $managerSucceeded) { $managerSucceeded = Invoke-DependencyManager $winget.Source @('install', '--id', 'OpenJS.NodeJS.LTS', '--exact', '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity') }
        } else {
            $managerSucceeded = Invoke-DependencyManager $winget.Source @('install', '--id', 'OpenJS.NodeJS.LTS', '--exact', '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity')
        }
    } elseif ($choco) {
        $managerSucceeded = Invoke-DependencyManager $choco.Source @('upgrade', 'nodejs-lts', '-y')
    } elseif ($scoop) {
        if (Test-Path -LiteralPath (Join-Path $env:USERPROFILE 'scoop\apps\nodejs-lts') -PathType Container) {
            $managerSucceeded = Invoke-DependencyManager $scoop.Source @('update', 'nodejs-lts')
        } else {
            $managerSucceeded = Invoke-DependencyManager $scoop.Source @('install', 'nodejs-lts')
        }
    }
    foreach ($candidate in @(
        (Join-Path $env:ProgramFiles 'nodejs'),
        (Join-Path $env:USERPROFILE 'scoop\apps\nodejs-lts\current'),
        (Join-Path $env:USERPROFILE 'scoop\shims')
    )) {
        Add-ProcessPathFirst $candidate
    }
    $installedMajor = Get-NodeMajorVersion
    if (-not $managerSucceeded -or $installedMajor -lt 18 -or -not (Get-Command npm.cmd -ErrorAction SilentlyContinue)) { Install-ManagedNode }
}

function Install-CodexCli {
    if ((Get-NodeMajorVersion) -lt 18 -or -not (Get-Command npm -ErrorAction SilentlyContinue)) { Install-NodeAndNpm }
    # Prefer the native command shim. npm.ps1 reconstructs its arguments with
    # Invoke-Expression and can re-evaluate scope-qualified variables under
    # StrictMode instead of receiving their value.
    $npm = Get-Command npm.cmd -ErrorAction SilentlyContinue
    if (-not $npm) { $npm = Get-Command npm -ErrorAction SilentlyContinue }
    if ((Get-NodeMajorVersion) -lt 18 -or -not $npm) {
        Fail 'Node.js 18 or newer or npm was installed but is not available in PATH; open a new terminal and rerun the installer'
    }
    [Console]::WriteLine('Installing Codex CLI from the official @openai/codex npm package...')
    $installPrefix = Join-Path $env:USERPROFILE '.local\bin'
    $script:codexInstalledBinDir = $installPrefix
    [IO.Directory]::CreateDirectory($installPrefix) | Out-Null
    & $npm.Source install --global --prefix $installPrefix '@openai/codex'
    if ($LASTEXITCODE -ne 0) { Fail "Codex CLI installation failed with exit code $LASTEXITCODE" }
    if ($script:codexInstalledBinDir -notin @($env:PATH -split [regex]::Escape([string] [IO.Path]::PathSeparator))) {
        $env:PATH = "$($script:codexInstalledBinDir)$([IO.Path]::PathSeparator)$env:PATH"
    }
    if (-not (Get-Command codex -ErrorAction SilentlyContinue)) { Fail "Codex CLI was installed but 'codex' was not found in $($script:codexInstalledBinDir)" }
}

function Invoke-InstallLockTestPause([string] $Stage) {
    if ($env:CLAUDEX_TEST_MODE -ne '1') { return }
    $readyFile = [Environment]::GetEnvironmentVariable("CLAUDEX_TEST_INSTALL_LOCK_$($Stage)_READY", 'Process')
    $continueFile = [Environment]::GetEnvironmentVariable("CLAUDEX_TEST_INSTALL_LOCK_$($Stage)_CONTINUE", 'Process')
    if (-not $readyFile -or (Test-Path -LiteralPath $readyFile)) { return }
    [IO.File]::WriteAllText($readyFile, '')
    if (-not $continueFile) { return }
    while (-not (Test-Path -LiteralPath $continueFile)) { Start-Sleep -Milliseconds 20 }
}

# The install lock is run\install.lock with an owner.json record. A stale lock
# is reclaimed by renaming it to a unique install.lock.quarantine.* barrier and
# checking that the barrier holds exactly the owner record judged stale. A live
# lock taken by mistake is renamed back; Directory.Move never replaces or
# descends into an existing lock. While any barrier exists no installer
# acquires the lock, and an installer that published its lock while one
# appeared withdraws it.
function Read-InstallLockOwner([string] $LockPath) {
    $ownerPath = Join-Path $LockPath 'owner.json'
    try { return Get-Content -LiteralPath $ownerPath -Raw -ErrorAction Stop | ConvertFrom-Json } catch { return $null }
}

function Get-InstallLockOwnerField($Owner, [string] $Name) {
    if ($null -eq $Owner) { return '' }
    $property = $Owner.PSObject.Properties[$Name]
    if ($null -eq $property -or $null -eq $property.Value) { return '' }
    return [string] $property.Value
}

function Test-InstallLockOwnerAlive($Owner) {
    $ownerPid = 0
    if (-not [int]::TryParse((Get-InstallLockOwnerField $Owner 'pid'), [ref] $ownerPid) -or $ownerPid -le 0) { return $false }
    return $null -ne (Get-Process -Id $ownerPid -ErrorAction SilentlyContinue)
}

function Test-InstallLockOwnerIsSelf($Owner) {
    return $script:installLockNonce -and (Get-InstallLockOwnerField $Owner 'nonce') -ceq $script:installLockNonce -and
        (Get-InstallLockOwnerField $Owner 'pid') -eq [string] $PID
}

function Get-InstallLockAgeSeconds([string] $Path) {
    try { return ([DateTime]::UtcNow - [IO.Directory]::GetLastWriteTimeUtc($Path)).TotalSeconds } catch { return 0 }
}

function Get-InstallLockBarriers {
    return @(Get-ChildItem -LiteralPath (Split-Path $installLockPath -Parent) -Force -Filter 'install.lock.quarantine.*' -ErrorAction SilentlyContinue)
}

function New-InstallLockQuarantine([string] $Purpose) {
    return "$installLockPath.quarantine.$Purpose.$PID.$([guid]::NewGuid().ToString('N'))"
}

function Restore-InstallLockBarrier([string] $Barrier, [int] $Attempts = 250) {
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        if (-not (Test-Path -LiteralPath $Barrier)) { return $true }
        try { [IO.Directory]::Move($Barrier, $installLockPath); return $true } catch { }
        if ($attempt -lt $Attempts) { Start-Sleep -Milliseconds 20 }
    }
    return $false
}

function Remove-InstallLockDirectory([string] $Path) {
    Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
}

function Recover-InstallLockBarriers {
    foreach ($barrier in Get-InstallLockBarriers) {
        $owner = Read-InstallLockOwner $barrier.FullName
        if (Test-InstallLockOwnerIsSelf $owner) { continue }
        if (Test-InstallLockOwnerAlive $owner) { [void] (Restore-InstallLockBarrier $barrier.FullName 1) }
        elseif ((Get-InstallLockAgeSeconds $barrier.FullName) -ge 2) { Remove-InstallLockDirectory $barrier.FullName }
    }
}

# Renames the canonical lock aside and removes it only when it still carries
# the owner record that was judged stale.
function Invoke-InstallLockReclaim([string] $ExpectedNonce, [string] $ExpectedPid) {
    $quarantine = New-InstallLockQuarantine 'stale'
    try { [IO.Directory]::Move($installLockPath, $quarantine) } catch { return }
    $moved = Read-InstallLockOwner $quarantine
    if ((Get-InstallLockOwnerField $moved 'nonce') -ceq $ExpectedNonce -and (Get-InstallLockOwnerField $moved 'pid') -ceq $ExpectedPid -and
        -not (Test-InstallLockOwnerAlive $moved) -and (Get-InstallLockAgeSeconds $quarantine) -ge 2) {
        Remove-InstallLockDirectory $quarantine
        return
    }
    [void] (Restore-InstallLockBarrier $quarantine)
}

# Removes this installer's own lock, wherever a reclaimer may have moved it.
function Remove-OwnInstallLock {
    $candidates = @($installLockPath) + @(Get-InstallLockBarriers | ForEach-Object { $_.FullName })
    foreach ($candidate in $candidates) {
        if (-not (Test-InstallLockOwnerIsSelf (Read-InstallLockOwner $candidate))) { continue }
        $quarantine = New-InstallLockQuarantine 'release'
        try { [IO.Directory]::Move($candidate, $quarantine) } catch { continue }
        if (Test-InstallLockOwnerIsSelf (Read-InstallLockOwner $quarantine)) { Remove-InstallLockDirectory $quarantine }
        elseif ($candidate -eq $installLockPath) { [void] (Restore-InstallLockBarrier $quarantine) }
        else { try { [IO.Directory]::Move($quarantine, $candidate) } catch { } }
    }
}

function Acquire-InstallLock {
    Ensure-PrivateDirectory (Split-Path $installLockPath -Parent)
    $script:installLockNonce = [guid]::NewGuid().ToString('N')
    $deadline = [DateTime]::UtcNow.AddMinutes(5)
    while ([DateTime]::UtcNow -lt $deadline) {
        Recover-InstallLockBarriers
        if (@(Get-InstallLockBarriers).Count -gt 0) { Start-Sleep -Milliseconds 100; continue }
        if (-not (Test-InstallLockOwnerIsSelf (Read-InstallLockOwner $installLockPath))) {
            try {
                [IO.Directory]::CreateDirectory($installLockPath) | Out-Null
                Protect-PrivatePath $installLockPath $true
                # CreateDirectory succeeds for an existing directory, so ownership
                # is published only when owner.json can be created atomically.
                $ownerPath = Join-Path $installLockPath 'owner.json'
                $stream = New-Object IO.FileStream($ownerPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
                try {
                    $bytes = $utf8.GetBytes((@{ pid = $PID; nonce = $script:installLockNonce; startedAt = [DateTime]::UtcNow.ToString('o') } | ConvertTo-Json -Compress) + "`n")
                    $stream.Write($bytes, 0, $bytes.Length)
                } finally { $stream.Dispose() }
                Protect-PrivatePath $ownerPath $false
            } catch [IO.IOException], [UnauthorizedAccessException], [Management.Automation.ItemNotFoundException] { }
        }
        if (Test-InstallLockOwnerIsSelf (Read-InstallLockOwner $installLockPath)) {
            # A reclaimer may have moved a live lock aside just before this one
            # was published. Its barrier must be resolved before anyone proceeds.
            if (@(Get-InstallLockBarriers).Count -eq 0) {
                $script:installLockOwned = $true
                Invoke-InstallLockTestPause 'HELD'
                return
            }
            Remove-OwnInstallLock
            Start-Sleep -Milliseconds 100
            continue
        }

        $owner = Read-InstallLockOwner $installLockPath
        if ((Test-Path -LiteralPath $installLockPath -PathType Container) -and (Get-InstallLockAgeSeconds $installLockPath) -ge 2 -and
            -not (Test-InstallLockOwnerAlive $owner)) {
            Invoke-InstallLockTestPause 'RECLAIM'
            Invoke-InstallLockReclaim (Get-InstallLockOwnerField $owner 'nonce') (Get-InstallLockOwnerField $owner 'pid')
        }
        Start-Sleep -Milliseconds 100
    }
    Fail 'timed out waiting for another Claudex installation; retry after it finishes'
}

function Release-InstallLock {
    if (-not $script:installLockOwned) { return }
    Remove-OwnInstallLock
    $script:installLockOwned = $false
}

function Start-InstallTransaction([string[]] $ManagedPaths) {
    foreach ($managedPath in $ManagedPaths) {
        if (Test-Path -LiteralPath $managedPath) {
            $item = Get-Item -LiteralPath $managedPath -Force
            if ($item.PSIsContainer -or (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
                Fail "managed install target is not a regular file: $managedPath"
            }
        }
    }
    $rootPath = Join-Path $configDir ('.install-transaction-' + [guid]::NewGuid().ToString('N'))
    $backupPath = Join-Path $rootPath 'backup'
    Ensure-PrivateDirectory $rootPath
    Ensure-PrivateDirectory $backupPath
    $entries = @()
    $index = 0
    $hasFiles = $false
    try {
        foreach ($managedPath in $ManagedPaths) {
            $existed = Test-Path -LiteralPath $managedPath -PathType Leaf
            $backup = Join-Path $backupPath ([string] $index)
            if ($existed) {
                Copy-Item -LiteralPath $managedPath -Destination $backup -Force
                Protect-PrivatePath $backup $false
                $hasFiles = $true
            }
            $entries += [pscustomobject]@{ Path = $managedPath; Backup = $backup; Existed = $existed }
            $index++
        }
    } catch {
        Remove-Item -LiteralPath $rootPath -Recurse -Force -ErrorAction SilentlyContinue
        throw
    }
    Write-TextAtomic (Join-Path $rootPath 'manifest.json') (($entries | ConvertTo-Json -Depth 5) + "`n")
    Write-TextAtomic (Join-Path $rootPath 'state') "committing`n"
    $script:installTransaction = [pscustomobject]@{ Root = $rootPath; Entries = $entries; HasFiles = $hasFiles }
}

function Restore-InstallTransactionEntries([string] $RootPath, $Entries, [string[]] $ManagedPaths) {
    $restoreErrors = @()
    if (@($Entries).Count -ne $ManagedPaths.Count) { return @('transaction manifest target count is invalid') }
    for ($index = 0; $index -lt $ManagedPaths.Count; $index++) {
        $entry = @($Entries)[$index]
        $expectedPath = [IO.Path]::GetFullPath($ManagedPaths[$index])
        $recordedPath = [IO.Path]::GetFullPath([string] $entry.Path)
        # The managed proxy path carries the pinned version, so a transaction
        # interrupted under an earlier release records a different proxy file.
        # Accept only another Claudex managed proxy name in the same directory.
        $isEarlierManagedProxy = $expectedPath.Equals([IO.Path]::GetFullPath($managedProxy), [StringComparison]::OrdinalIgnoreCase) -and
            [IO.Path]::GetDirectoryName($recordedPath).Equals([IO.Path]::GetDirectoryName($expectedPath), [StringComparison]::OrdinalIgnoreCase) -and
            [IO.Path]::GetFileName($recordedPath).ToLowerInvariant() -cmatch '^cliproxyapi(-\d+\.\d+\.\d+)?\.exe$'
        if (-not $recordedPath.Equals($expectedPath, [StringComparison]::OrdinalIgnoreCase) -and -not $isEarlierManagedProxy) {
            $restoreErrors += "transaction manifest contains an unexpected target: $recordedPath"
            continue
        }
        try {
            if ($entry.Existed) {
                $bytes = [IO.File]::ReadAllBytes($entry.Backup)
                $parent = Split-Path $entry.Path -Parent
                [IO.Directory]::CreateDirectory($parent) | Out-Null
                $temporary = Join-Path $parent ('.rollback-' + [guid]::NewGuid().ToString('N') + '.tmp')
                try {
                    [IO.File]::WriteAllBytes($temporary, $bytes)
                    Protect-PrivatePath $temporary $false
                    if (Test-Path -LiteralPath $entry.Path -PathType Leaf) {
                        $replacementBackup = Join-Path $parent ('.rollback-' + [guid]::NewGuid().ToString('N') + '.bak')
                        try { [IO.File]::Replace($temporary, $entry.Path, $replacementBackup) }
                        finally { Remove-Item -LiteralPath $replacementBackup -Force -ErrorAction SilentlyContinue }
                    } else {
                        [IO.File]::Move($temporary, $entry.Path)
                    }
                    Protect-PrivatePath $entry.Path $false
                } finally { Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue }
            } else {
                Remove-Item -LiteralPath $entry.Path -Force -ErrorAction SilentlyContinue
            }
        } catch { $restoreErrors += $_.Exception.Message }
    }
    if ($restoreErrors.Count -eq 0) { Remove-Item -LiteralPath $RootPath -Recurse -Force -ErrorAction SilentlyContinue }
    return $restoreErrors
}

function Restore-InstallTransaction([string[]] $ManagedPaths) {
    if ($null -eq $script:installTransaction) { return }
    $restoreErrors = @(Restore-InstallTransactionEntries $script:installTransaction.Root $script:installTransaction.Entries $ManagedPaths)
    $script:installTransaction = $null
    if ($restoreErrors.Count -gt 0) {
        [Console]::Error.WriteLine("install.ps1: installation failed and automatic rollback was incomplete: $($restoreErrors -join '; ')")
    } else {
        [Console]::Error.WriteLine('install.ps1: installation failed; restored the previous managed installation.')
    }
}

function Recover-IncompleteInstallTransactions([string[]] $ManagedPaths) {
    $recovered = $false
    foreach ($directory in @(Get-ChildItem -LiteralPath $configDir -Directory -Filter '.install-transaction-*' -ErrorAction SilentlyContinue)) {
        Protect-PrivatePath $directory.FullName $true
        $statePath = Join-Path $directory.FullName 'state'
        if (-not (Test-Path -LiteralPath $statePath -PathType Leaf)) {
            Remove-Item -LiteralPath $directory.FullName -Recurse -Force -ErrorAction SilentlyContinue
            continue
        }
        $state = ([IO.File]::ReadAllText($statePath)).Trim()
        if ($state -ne 'committing') { Fail "unrecognized interrupted installer transaction: $($directory.FullName)" }
        $manifestPath = Join-Path $directory.FullName 'manifest.json'
        try {
            # Windows PowerShell 5 can emit a top-level JSON array as one
            # non-enumerated pipeline object. Flatten it explicitly so a valid
            # transaction is not miscounted as a single manifest entry.
            $parsedEntries = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
            $entries = @()
            foreach ($entry in $parsedEntries) { $entries += $entry }
        }
        catch { Fail "invalid interrupted installer transaction manifest: $manifestPath" }
        $restoreErrors = @(Restore-InstallTransactionEntries $directory.FullName $entries $ManagedPaths)
        if ($restoreErrors.Count -gt 0) { Fail "could not recover interrupted installer transaction: $($restoreErrors -join '; ')" }
        $recovered = $true
    }
    if ($recovered) { [Console]::WriteLine('Recovered the previous interrupted Claudex installation before continuing.') }
}

# Keep the newest $installBackupGenerations backup generations. Only directories
# carrying the installer's own generation name are considered (never links or
# junctions), and the generation written by this installation is always kept.
function Remove-OldInstallBackups([string] $Current) {
    $currentName = Split-Path $Current -Leaf
    $older = @(Get-ChildItem -LiteralPath (Split-Path $Current -Parent) -Directory -Force -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -cmatch '^install-\d{8}-\d{6}-\d+$' -and $_.Name -cne $currentName -and
            -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint)
    } | Sort-Object -Property Name -Descending)
    for ($index = $installBackupGenerations - 1; $index -lt $older.Count; $index++) {
        try { Remove-Item -LiteralPath $older[$index].FullName -Recurse -Force -ErrorAction Stop }
        catch { [Console]::Error.WriteLine("install.ps1: could not remove the old backup $($older[$index].FullName): $($_.Exception.Message)") }
    }
}

function Complete-InstallTransaction {
    if ($null -eq $script:installTransaction) { return }
    $transaction = $script:installTransaction
    if ($transaction.HasFiles) {
        $backupDir = Join-Path $configDir ("backups\install-" + (Get-Date -Format 'yyyyMMdd-HHmmss') + "-$PID")
        Ensure-PrivateDirectory (Split-Path $backupDir -Parent)
        Move-Item -LiteralPath $transaction.Root -Destination $backupDir
        Protect-PrivatePath $backupDir $true
        [Console]::WriteLine("Backed up the previous managed files to $backupDir")
        Remove-OldInstallBackups $backupDir
    } else {
        Remove-Item -LiteralPath $transaction.Root -Recurse -Force -ErrorAction SilentlyContinue
    }
    $script:installTransaction = $null
}

# Each release installs its pinned compatibility service at a versioned path.
# After a successful install, remove earlier managed copies that neither the
# new install nor the env file uses. A copy a running service still holds
# open cannot be deleted and is left for a later install.
function Remove-SupersededManagedProxies {
    if (-not (Test-Path -LiteralPath $managedProxy -PathType Leaf)) { return }
    $keep = @([IO.Path]::GetFullPath($managedProxy))
    if ($runtimeProxyBin) { try { $keep += [IO.Path]::GetFullPath($runtimeProxyBin) } catch { } }
    foreach ($candidate in @(Get-ChildItem -LiteralPath $managedBinDir -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name.ToLowerInvariant() -ceq 'cliproxyapi.exe' -or $_.Name.ToLowerInvariant() -cmatch '^cliproxyapi-\d+\.\d+\.\d+\.exe$' })) {
        $candidatePath = [IO.Path]::GetFullPath($candidate.FullName)
        if (@($keep | Where-Object { $_.Equals($candidatePath, [StringComparison]::OrdinalIgnoreCase) }).Count -gt 0) { continue }
        try { [IO.File]::Delete($candidatePath) } catch { }
    }
}

function Test-InteractiveInstall {
    return $env:CLAUDEX_TEST_INTERACTIVE_INSTALL -eq '1' -or
        ([Environment]::UserInteractive -and -not [Console]::IsInputRedirected -and -not [Console]::IsOutputRedirected)
}

# Typing claudex in PowerShell runs claudex.ps1, which a Restricted or
# AllSigned execution policy blocks; claudex.cmd starts it with a process
# only Bypass and always works. This installer itself runs with Bypass, so
# the Process scope is left out to see the policy a new terminal gets. An
# Undefined policy means the edition default: Restricted for Windows
# PowerShell on a Windows client, RemoteSigned otherwise.
function Get-ClaudexScriptPolicyNotice([object[]] $PolicyList, [string] $Edition, [bool] $IsServer) {
    $effective = 'Undefined'
    $effectiveScope = ''
    foreach ($scope in @('MachinePolicy', 'UserPolicy', 'CurrentUser', 'LocalMachine')) {
        $entry = @($PolicyList | Where-Object { $null -ne $_ -and [string] $_.Scope -eq $scope }) | Select-Object -First 1
        if ($null -ne $entry -and [string] $entry.ExecutionPolicy -ne 'Undefined') {
            $effective = [string] $entry.ExecutionPolicy
            $effectiveScope = $scope
            break
        }
    }
    if ($effective -eq 'Undefined') { $effective = if ($Edition -eq 'Desktop' -and -not $IsServer) { 'Restricted' } else { 'RemoteSigned' } }
    if ($effective -notin @('Restricted', 'AllSigned')) { return '' }
    $notice = "Note: the PowerShell execution policy is $effective, which blocks claudex.ps1, so typing claudex in PowerShell fails. Run claudex.cmd instead; it works in PowerShell and Command Prompt."
    if ($effectiveScope -in @('MachinePolicy', 'UserPolicy')) {
        return "$notice Group Policy sets this policy, so ask your administrator before changing it."
    }
    return "$notice To run claudex directly, allow local scripts for your account with: Set-ExecutionPolicy -Scope CurrentUser RemoteSigned"
}

$proxyPort = 0
if (-not [int]::TryParse($proxyPortText, [ref] $proxyPort) -or $proxyPort -lt 1 -or $proxyPort -gt 65535) {
    Fail 'CLAUDEX_PROXY_PORT must be an integer from 1 to 65535'
}

foreach ($sourceFile in @('claudex.ps1', 'claudex.cmd', 'codex-session.ps1', 'statusline.ps1', 'usage-limit.ps1', 'preload.cjs', 'skill-bridge.cjs', 'self-update.ps1', 'package.json', 'settings.json', 'skills\usage-limit\SKILL.md', 'skills\usage-limit\SKILL.windows.md')) {
    if (-not (Test-Path -LiteralPath (Join-Path $root $sourceFile) -PathType Leaf)) { Fail "missing repository file: $sourceFile" }
}

function Get-ProxyVersion([string] $Path) {
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    $savedErrorPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $lines = @(& $Path -version 2>&1)
        $stdoutLine = $lines | Where-Object { $_ -isnot [Management.Automation.ErrorRecord] -and -not [string]::IsNullOrWhiteSpace([string] $_) } | Select-Object -First 1
        if ($null -ne $stdoutLine) { return [string] $stdoutLine }
        if ($lines.Count -gt 0) { return [string] $lines[0] }
        return ''
    } catch { return '' } finally {
        $ErrorActionPreference = $savedErrorPreference
    }
}

function Find-ProxyExecutable {
    if (Test-Path -LiteralPath $managedProxy -PathType Leaf) { return $managedProxy }
    foreach ($name in @('cliproxyapi.exe', 'cli-proxy-api.exe', 'cliproxyapi', 'cli-proxy-api')) {
        $command = Get-Command $name -ErrorAction SilentlyContinue
        if ($command) { return $command.Source }
    }
    return $null
}

function Install-Proxy {
    $architecture = [Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString().ToLowerInvariant()
    switch ($architecture) {
        'x64' { $arch = 'amd64'; $expected = '08425d64d599b34d6e2ad15dff17372aa5e95189bd20758205dc6fea7e317650' }
        'arm64' { $arch = 'aarch64'; $expected = '2772ddadac184bb8dc902676203f96b5b4a2742fe473b564265bbf4270440493' }
        default { Fail "unsupported Windows CPU architecture: $architecture" }
    }
    $asset = "CLIProxyAPI_${proxyVersion}_windows_${arch}.zip"
    $url = "https://github.com/router-for-me/CLIProxyAPI/releases/download/v${proxyVersion}/$asset"
    $temporary = Join-Path ([IO.Path]::GetTempPath()) ('claudex-proxy-' + [guid]::NewGuid().ToString('N'))
    Ensure-PrivateDirectory $temporary
    try {
        $archive = Join-Path $temporary $asset
        [Console]::WriteLine("Downloading verified internal compatibility service v$proxyVersion for Windows/$arch...")
        Receive-FileWithRetry $url $archive 300 -RequireHttps
        $actual = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actual -ne $expected) { Fail "compatibility service checksum mismatch for $asset" }
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $proxyExtracted = Join-Path $temporary 'cli-proxy-api.exe'
        $zip = [IO.Compression.ZipFile]::OpenRead($archive)
        try {
            $entry = $zip.GetEntry('cli-proxy-api.exe')
            if ($null -eq $entry) { Fail "compatibility service archive is missing cli-proxy-api.exe" }
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $proxyExtracted, $true)
        } finally { $zip.Dispose() }
        Copy-FileAtomic $proxyExtracted $managedProxy
    } finally {
        if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Recurse -Force }
    }
}

if ($packageManagedInstall) {
    # Scoop/WinGet/Homebrew own their shim or package directories. Keep that
    # directory policy intact so their atomic upgrade/link management continues
    # to work; the installed Claudex files still receive explicit file ACLs.
    [IO.Directory]::CreateDirectory($binDir) | Out-Null
} elseif ($binDirIsDefault -or -not $binDirPreexisted) {
    # A file ACL alone cannot defend a launcher when a broadly writable parent
    # grants DeleteChild. Direct, git, and archive installs own the default
    # bin directory and one they create, so make it private before publishing
    # launchers.
    try { Ensure-PrivateDirectory $binDir }
    catch {
        Fail "direct/archive installs require a private launcher directory; could not protect ${binDir}: $($_.Exception.Message)"
    }
} else {
    Assert-CustomLauncherDirectorySafe $binDir
}
Ensure-PrivateDirectory $configDir
Ensure-PrivateDirectory $managedBinDir
Ensure-PrivateDirectory $authDir
# The launcher writes transient bearer headers below run\health-* and the usage
# helper writes them below usage-cache. Protect their inherited ACLs before any
# process can create the short-lived credential-bearing files.
Ensure-PrivateDirectory $runDir
Ensure-PrivateDirectory $usageCacheDir
if (Test-Path -LiteralPath $managedNodeDir -PathType Container) { Protect-PrivatePath $managedNodeDir $true }
if (Test-Path -LiteralPath $managedProxy -PathType Leaf) { Protect-PrivatePath $managedProxy $false }
if (Test-Path -LiteralPath (Join-Path $managedNodeDir 'node.exe') -PathType Leaf) {
    $env:PATH = "$managedNodeDir$([IO.Path]::PathSeparator)$env:PATH"
}
$separator = [IO.Path]::PathSeparator
if ($binDir -notin @($env:PATH -split [regex]::Escape([string] $separator))) { $env:PATH = "$binDir$separator$env:PATH" }

$installManagedPaths = @(
    $launcherTarget,
    $cmdTarget,
    $envFile,
    $proxyConfigTarget,
    $managedProxy,
    $settingsTarget,
    $statuslineTarget,
    $usageLimitTarget,
    $codexSessionTarget,
    $preloadTarget,
    $skillBridgeTarget,
    $selfUpdateTarget,
    $usageSkillTarget,
    $installReceiptTarget
)
# Repair ACLs from older installs before copying or reading any managed state.
# This matters when a custom config directory was originally created beneath a
# parent that granted broad inherited access.
foreach ($existingPrivateManagedPath in $installManagedPaths) {
    if (Test-Path -LiteralPath $existingPrivateManagedPath -PathType Leaf) {
        Protect-PrivatePath $existingPrivateManagedPath $false
    }
}
Acquire-InstallLock
try {
Recover-IncompleteInstallTransactions $installManagedPaths
# Check the env file before any dependency step or managed file changes.
Assert-ClaudexEnvFileReadable
Start-InstallTransaction $installManagedPaths

if (-not $skipDependencies) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    if (-not (Get-Command codex -ErrorAction SilentlyContinue)) { Install-CodexCli }
    if (-not (Get-Command claude -ErrorAction SilentlyContinue)) {
        [Console]::WriteLine("Installing Claude Code with Anthropic's native installer...")
        $installerDirectory = Join-Path ([IO.Path]::GetTempPath()) ('claudex-claude-install-' + [guid]::NewGuid().ToString('N'))
        Ensure-PrivateDirectory $installerDirectory
        $installer = Join-Path $installerDirectory 'install.ps1'
        try {
            # Fetched only over HTTPS from the official host; see
            # docs/installation.md for why this tracks the latest release.
            try { Receive-FileWithRetry 'https://claude.ai/install.ps1' $installer 180 -RequireHttps }
            catch { Fail "could not download Claude Code's native installer from https://claude.ai/install.ps1: $($_.Exception.Message)" }
            $savedModulePath = [Environment]::GetEnvironmentVariable('PSModulePath', 'Process')
            Remove-Item Env:PSModulePath -ErrorAction SilentlyContinue
            try {
                & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File $installer
                $installerExitCode = $LASTEXITCODE
            } finally {
                if ($null -ne $savedModulePath) { [Environment]::SetEnvironmentVariable('PSModulePath', $savedModulePath, 'Process') }
            }
            if ($installerExitCode -ne 0) { Fail "Claude Code's native installer failed with exit code $installerExitCode" }
        } finally { Remove-Item -LiteralPath $installerDirectory -Recurse -Force -ErrorAction SilentlyContinue }
        $claudeInstalledBinDir = Join-Path $env:USERPROFILE '.local\bin'
        if ((Test-Path -LiteralPath $claudeInstalledBinDir -PathType Container) -and
            $claudeInstalledBinDir -notin @($env:PATH -split [regex]::Escape([string] $separator))) {
            $env:PATH = "$claudeInstalledBinDir$separator$env:PATH"
        }
    }
    if ((Get-ProxyVersion $managedProxy) -notlike "*Version: $proxyVersion*") { Install-Proxy }
} elseif ((Get-ProxyVersion $managedProxy) -notlike "*Version: $proxyVersion*" -and
    @(Get-ChildItem -LiteralPath $managedBinDir -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name.ToLowerInvariant() -ceq 'cliproxyapi.exe' -or $_.Name.ToLowerInvariant() -cmatch '^cliproxyapi-\d+\.\d+\.\d+\.exe$' }).Count -gt 0) {
    # Archive self updates skip third party dependency installs, but this
    # release pins the managed compatibility service at a versioned path. When
    # an earlier managed copy exists, install the pinned one so the launcher
    # configuration never points at a missing or superseded binary.
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    Install-Proxy
}

$nodeMajor = Get-NodeMajorVersion
if ($nodeMajor -lt 18 -and $allowNodeMigration) { Install-NodeAndNpm; $nodeMajor = Get-NodeMajorVersion }
if ($nodeMajor -lt 18) {
    $detected = if ($nodeMajor -gt 0) { "found Node.js $nodeMajor" } else { 'Node.js was not found' }
    Fail "Node.js 18 or newer is required for Claude and Codex skill compatibility ($detected); rerun the installer with dependency installation enabled"
}

$codexCommand = Get-Command codex -ErrorAction SilentlyContinue
$claudeCommand = Get-Command claude -ErrorAction SilentlyContinue
$proxyBinary = Find-ProxyExecutable
if (-not $codexCommand) { Fail "'codex' is required but was not found in PATH" }
if (-not $claudeCommand) { Fail "'claude' is required but was not found in PATH" }
if (-not $proxyBinary) { Fail 'the internal compatibility service could not be installed' }

if (-not $skipDependencies -and $env:CLAUDEX_SKIP_CLAUDE_UPDATE -ne '1') {
    [Console]::WriteLine('Checking Claude Code for the latest compatible release...')
    $savedErrorPreference = $ErrorActionPreference
    $updateExitCode = 1
    try {
        # Windows PowerShell 5 promotes redirected native stderr to a
        # NativeCommandError under Stop. Capture the real exit code and keep
        # the documented best-effort update behavior.
        $ErrorActionPreference = 'Continue'
        & $claudeCommand.Source update *> (Join-Path $configDir 'claude-update-install.log')
        if (Test-Path -LiteralPath (Join-Path $configDir 'claude-update-install.log') -PathType Leaf) {
            Protect-PrivatePath (Join-Path $configDir 'claude-update-install.log') $false
        }
        $updateExitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $savedErrorPreference
    }
    if ($updateExitCode -eq 0) {
        $updateDir = Join-Path $configDir 'update'
        Ensure-PrivateDirectory $updateDir
        [IO.File]::WriteAllText((Join-Path $updateDir 'last-success'), ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds().ToString() + "`n"), $utf8)
        Protect-PrivatePath (Join-Path $updateDir 'last-success') $false
    } else { [Console]::Error.WriteLine('install.ps1: Claude Code update check failed; continuing with the installed version.') }
}

$existingVariables = [ordered]@{}
$existingLines = @()
if (Test-Path -LiteralPath $envFile -PathType Leaf) {
    foreach ($line in [IO.File]::ReadAllLines($envFile)) {
        if ($line -cmatch '^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$') {
            $name = $Matches[1]
            $rawValue = $Matches[2].Trim()
            # A legacy proxy token keeps the literal value earlier releases
            # read; the managed line is rewritten quoted, so the launcher then
            # reads the same value. Any other unreadable line stopped the
            # install earlier; if the file changed since, stop and roll back.
            $parsedValue = if (Test-LegacyProxyTokenLine $line) { $rawValue -replace '\\ ', ' ' } else { ConvertFrom-ClaudexEnvValue $rawValue }
            if ($null -eq $parsedValue) {
                Fail "$envFile ($name) has an unterminated quote or text after a closing quote; write NAME=value or NAME=`"value`", put comments on their own line, then run the installer again."
            }
            $value = [string] $parsedValue
            if (-not ($rawValue.StartsWith("'") -or $rawValue.StartsWith('"'))) { $value = Expand-ClaudexEnvHome $value }
            $existingVariables[$name] = $value
        }
        # Managed lines are rewritten below, whether or not they carried an
        # export prefix, so a stale copy can never override the new value.
        if ($line -cnotmatch '^\s*(?:export\s+)?(CLAUDEX_PROXY_TOKEN|CLAUDEX_PROXY_URL|CLAUDEX_PROXY_CONFIG|CLAUDEX_PROXY_BIN|CLAUDEX_CODEX_AUTH_DIR)\s*=') { $existingLines += $line }
    }
}
$proxyToken = if ($env:CLAUDEX_PROXY_TOKEN) { $env:CLAUDEX_PROXY_TOKEN } elseif ($existingVariables['CLAUDEX_PROXY_TOKEN']) { $existingVariables['CLAUDEX_PROXY_TOKEN'] } else { '' }
if (-not $proxyToken) {
    $bytes = New-Object byte[] 32
    $random = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $random.GetBytes($bytes) } finally { $random.Dispose() }
    $proxyToken = -join ($bytes | ForEach-Object { $_.ToString('x2') })
}
if ($proxyToken.Contains("`r") -or $proxyToken.Contains("`n")) { Fail 'local compatibility key contains a newline' }

$jsonToken = $proxyToken | ConvertTo-Json -Compress
$runtimeAuthDir = if ($env:CLAUDEX_CODEX_AUTH_DIR) { $env:CLAUDEX_CODEX_AUTH_DIR } elseif ($existingVariables['CLAUDEX_CODEX_AUTH_DIR']) { $existingVariables['CLAUDEX_CODEX_AUTH_DIR'] } else { $authDir }
if ($runtimeAuthDir.Contains("`r") -or $runtimeAuthDir.Contains("`n")) { Fail 'CLAUDEX_CODEX_AUTH_DIR contains a newline' }
Ensure-PrivateDirectory $runtimeAuthDir
$authPath = $runtimeAuthDir.Replace('\', '/')
$jsonAuthPath = $authPath | ConvertTo-Json -Compress
$managedProxyForEnv = if (Test-Path -LiteralPath $managedProxy -PathType Leaf) { $managedProxy } else { $proxyBinary }
$existingProxyUrl = [string] $existingVariables['CLAUDEX_PROXY_URL']
$runtimeProxyUrl = if ($callerProxyUrlSet) {
    if ($callerProxyUrl) { $callerProxyUrl } else { "http://127.0.0.1:$proxyPort" }
} elseif ($callerProxyPortSet -and (-not $existingProxyUrl -or $existingProxyUrl -match '^http://127\.0\.0\.1:\d+/?$')) {
    "http://127.0.0.1:$proxyPort"
} elseif ($existingProxyUrl) { $existingProxyUrl } else { "http://127.0.0.1:$proxyPort" }
$runtimeProxyPort = $proxyPort
if (-not $callerProxyPortSet -and $runtimeProxyUrl -cmatch '^http://127\.0\.0\.1:(\d+)/?$') {
    $candidatePort = 0
    if ([int]::TryParse($Matches[1], [ref] $candidatePort) -and $candidatePort -ge 1 -and $candidatePort -le 65535) {
        $runtimeProxyPort = $candidatePort
    }
}
$proxyConfig = @"
host: "127.0.0.1"
port: $runtimeProxyPort
auth-dir: $jsonAuthPath
api-keys:
  - $jsonToken
debug: false
logging-to-file: false
logs-max-total-size-mb: 100
usage-statistics-enabled: false
request-retry: 3
max-retry-credentials: 1
max-retry-interval: 5
transient-error-cooldown-seconds: 1
streaming:
  keepalive-seconds: 15
  bootstrap-retries: 2
"@
Write-TextAtomic $proxyConfigTarget $proxyConfig
$runtimeProxyConfig = if ($env:CLAUDEX_PROXY_CONFIG) { $env:CLAUDEX_PROXY_CONFIG } elseif ($existingVariables['CLAUDEX_PROXY_CONFIG']) { $existingVariables['CLAUDEX_PROXY_CONFIG'] } else { $proxyConfigTarget }
$existingProxyBin = [string] $existingVariables['CLAUDEX_PROXY_BIN']
$existingProxyBinLeaf = if ($existingProxyBin) { Split-Path $existingProxyBin -Leaf } else { '' }
$existingProxyBinParent = if ($existingProxyBin) { Split-Path $existingProxyBin -Parent } else { '' }
$previousManagedProxy = $existingProxyBin -and $existingProxyBinParent -and
    ([IO.Path]::GetFullPath($existingProxyBinParent) -eq [IO.Path]::GetFullPath($managedBinDir)) -and
    ($existingProxyBinLeaf.ToLowerInvariant() -ceq 'cliproxyapi.exe' -or $existingProxyBinLeaf.ToLowerInvariant() -cmatch '^cliproxyapi-\d+\.\d+\.\d+\.exe$')
$runtimeProxyBin = if ($env:CLAUDEX_PROXY_BIN) { $env:CLAUDEX_PROXY_BIN } elseif ($existingProxyBin -and -not $previousManagedProxy) { $existingProxyBin } else { $managedProxyForEnv }
$managedLines = @(
    (ConvertTo-ClaudexEnvLine 'CLAUDEX_PROXY_TOKEN' $proxyToken),
    (ConvertTo-ClaudexEnvLine 'CLAUDEX_PROXY_URL' $runtimeProxyUrl),
    (ConvertTo-ClaudexEnvLine 'CLAUDEX_PROXY_CONFIG' $runtimeProxyConfig),
    (ConvertTo-ClaudexEnvLine 'CLAUDEX_PROXY_BIN' $runtimeProxyBin),
    (ConvertTo-ClaudexEnvLine 'CLAUDEX_CODEX_AUTH_DIR' $runtimeAuthDir)
)
$environmentText = (@($managedLines + $existingLines) -join [Environment]::NewLine) + [Environment]::NewLine
Write-TextAtomic $envFile $environmentText

Copy-FileAtomic (Join-Path $root 'claudex.ps1') $launcherTarget
Copy-FileAtomic (Join-Path $root 'claudex.cmd') $cmdTarget
Copy-FileAtomic (Join-Path $root 'statusline.ps1') $statuslineTarget
Copy-FileAtomic (Join-Path $root 'usage-limit.ps1') $usageLimitTarget
Copy-FileAtomic (Join-Path $root 'codex-session.ps1') $codexSessionTarget
Copy-FileAtomic (Join-Path $root 'preload.cjs') $preloadTarget
Copy-FileAtomic (Join-Path $root 'skill-bridge.cjs') $skillBridgeTarget
Copy-FileAtomic (Join-Path $root 'self-update.ps1') $selfUpdateTarget
Ensure-PrivateDirectory (Split-Path $usageSkillTarget -Parent)
Copy-FileAtomic (Join-Path $root 'skills\usage-limit\SKILL.windows.md') $usageSkillTarget
foreach ($privateInstalledFile in @(
    $launcherTarget,
    $cmdTarget,
    $statuslineTarget,
    $usageLimitTarget,
    $codexSessionTarget,
    $preloadTarget,
    $skillBridgeTarget,
    $selfUpdateTarget,
    $usageSkillTarget
)) {
    Protect-PrivatePath $privateInstalledFile $false
}

$settings = Get-Content -LiteralPath (Join-Path $root 'settings.json') -Raw | ConvertFrom-Json
$settings.statusLine.command = 'powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "' + $statuslineTarget + '"'
Write-TextAtomic $settingsTarget ($settings | ConvertTo-Json -Depth 100)

$packageManifest = Get-Content -LiteralPath (Join-Path $root 'package.json') -Raw | ConvertFrom-Json
$installVersion = [string] $packageManifest.version
if ($installVersion -notmatch '^\d+\.\d+\.\d+$') { Fail 'package.json contains an invalid Claudex version' }
$installMethod = if ($env:CLAUDEX_INSTALL_METHOD) { $env:CLAUDEX_INSTALL_METHOD } elseif (Test-Path -LiteralPath (Join-Path $root '.git')) { 'git' } else { 'archive' }
if ($installMethod -notin @('homebrew', 'scoop', 'winget', 'archive', 'git')) { Fail "unsupported CLAUDEX_INSTALL_METHOD: $installMethod" }
# Updaters released before the move to BeamoTech run this installer and then
# reject any receipt that does not name BeamoINT/Claudex, which would roll the
# update back on every attempt. Keep that legacy spelling when the existing
# receipt uses it; current updaters accept both and always resolve releases
# through BeamoTech/Claudex.
$receiptRepository = 'BeamoTech/Claudex'
try {
    if (Test-Path -LiteralPath $installReceiptTarget -PathType Leaf) {
        $existingReceipt = [IO.File]::ReadAllText($installReceiptTarget) | ConvertFrom-Json
        $existingRepository = $existingReceipt.PSObject.Properties['repository']
        if ($null -ne $existingRepository -and [string] $existingRepository.Value -ceq 'BeamoINT/Claudex') { $receiptRepository = 'BeamoINT/Claudex' }
    }
} catch { $receiptRepository = 'BeamoTech/Claudex' }
$receipt = [ordered]@{ schema = 1; version = $installVersion; method = $installMethod; binDir = $binDir; repository = $receiptRepository }
Write-TextAtomic $installReceiptTarget (($receipt | ConvertTo-Json -Compress) + "`n")

$userPathState = Get-UserPathValue
$userPath = $userPathState.Value
$userEntries = @()
if ($userPath) {
    foreach ($userEntry in @($userPath -split [regex]::Escape([string] $separator))) {
        $userEntries += $userEntry
        $userEntries += [Environment]::ExpandEnvironmentVariables($userEntry)
    }
}
foreach ($pathToAdd in @(
    $codexInstalledBinDir,
    $claudeInstalledBinDir,
    $(if (Test-Path -LiteralPath (Join-Path $managedNodeDir 'node.exe') -PathType Leaf) { $managedNodeDir } else { '' }),
    $(if (-not $packageManagedInstall) { $binDir } else { '' })
) | Where-Object { $_ }) {
    if ($pathToAdd -notin $userEntries) {
        $userPath = if ($userPath) { "$pathToAdd$separator$userPath" } else { $pathToAdd }
        $userEntries += $pathToAdd
        $userPathAdditions.Add($pathToAdd)
        $userPathChanged = $true
        [Console]::WriteLine("Added to your user PATH: $pathToAdd")
    }
}
if ($userPathChanged) {
    Set-UserPathValue ([pscustomobject]@{ Exists = $true; Value = $userPath; Kind = $userPathState.Kind })
    Invoke-InstallLockTestPause 'PATH'
}

[Console]::WriteLine("Installed Claudex launcher: $cmdTarget")
[Console]::WriteLine("Installed isolated config: $configDir")
try {
    $installationType = [string] (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name InstallationType -ErrorAction Stop).InstallationType
    $powerShellEdition = if ($PSVersionTable.ContainsKey('PSEdition')) { [string] $PSVersionTable['PSEdition'] } else { 'Desktop' }
    $policyNotice = Get-ClaudexScriptPolicyNotice @(Get-ExecutionPolicy -List) $powerShellEdition ($installationType -like 'Server*')
    if ($policyNotice) { [Console]::WriteLine($policyNotice) }
} catch { }

$authReady = $false
if ($Login) {
    & $codexSessionTarget login
    if ($LASTEXITCODE -ne 0) { Fail "Codex login failed with exit code $LASTEXITCODE" }
    $authReady = $true
} else {
    $savedErrorPreference = $ErrorActionPreference
    $global:LASTEXITCODE = $null
    try {
        $ErrorActionPreference = 'Continue'
        & $codexSessionTarget sync *> $null
        $syncSucceeded = $?
        $authReady = if ($null -ne $LASTEXITCODE) { $LASTEXITCODE -eq 0 } else { $syncSucceeded }
    } finally {
        $ErrorActionPreference = $savedErrorPreference
    }
}
if (-not $authReady -and -not $skipDependencies -and (Test-InteractiveInstall)) {
    [Console]::WriteLine('Codex sign-in is required. Opening the official browser login now...')
    & $codexSessionTarget login
    $authReady = $LASTEXITCODE -eq 0
    if (-not $authReady) { [Console]::Error.WriteLine("Claudex is installed, but Codex sign-in did not finish. Run 'claudex --login' to retry.") }
} elseif (-not $authReady) { [Console]::Error.WriteLine("Claudex is installed. Sign in with 'claudex --login', then run 'claudex'.") }
if (-not $skipService -and $authReady) {
    & $launcherTarget --doctor
    if ($LASTEXITCODE -eq 0) { [Console]::WriteLine('Claudex is ready. Run: claudex') }
    else { Fail 'the live compatibility check did not pass; run `claudex --doctor` for details' }
}
Complete-InstallTransaction
Remove-SupersededManagedProxies
} finally {
    if ($null -ne $script:installTransaction) {
        Restore-InstallTransaction $installManagedPaths
        if ($userPathChanged) { Remove-UserPathAdditions }
    }
    Release-InstallLock
}
