$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

# Claudex re-protects its private state on every launch. Set-Acl and .NET's
# SetAccessControl fail with SeSecurityPrivilege for a non elevated user once a
# path already has a protected DACL, so each script must stay idempotent and
# apply only the owner and DACL. Hosted Windows runners are elevated, so the
# static assertion below keeps the regression visible there too.

if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    Write-Output 'Windows private ACL tests skipped on non-Windows host'
    return
}

$root = Split-Path -Parent $PSScriptRoot
$scripts = @('claudex.ps1', 'codex-session.ps1', 'install.ps1', 'usage-limit.ps1')
$currentSid = [Security.Principal.WindowsIdentity]::GetCurrent().User

function Assert-AclTest([bool] $Condition, [string] $Message) {
    if (-not $Condition) { throw "assertion failed: $Message" }
}

function Get-ScriptFunctionText([string] $Path, [string] $Name) {
    $tokens = $null
    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($Path, [ref] $tokens, [ref] $errors)
    Assert-AclTest ($errors.Count -eq 0) "$Path parses without errors"
    $found = @($ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name
    }, $true))
    Assert-AclTest ($found.Count -eq 1) "$Path defines $Name exactly once"
    return $found[0].Extent.Text
}

function Get-ExplicitPrivateRules([string] $Path) {
    $acl = Get-Acl -LiteralPath $Path
    return [pscustomobject] @{
        Protected = $acl.AreAccessRulesProtected
        Owner = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
        Rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | ForEach-Object {
            '{0}|{1}|{2}|{3}|{4}' -f $_.IdentityReference.Value, $_.AccessControlType, $_.FileSystemRights, $_.InheritanceFlags, $_.IsInherited
        } | Sort-Object)
    }
}

foreach ($scriptName in $scripts) {
    $scriptPath = Join-Path $root $scriptName
    $source = [IO.File]::ReadAllText($scriptPath)
    Assert-AclTest (-not ($source -match '(?m)^\s*Set-Acl\b')) "$scriptName does not persist private ACLs with Set-Acl"

    $definitions = (Get-ScriptFunctionText $scriptPath 'Test-PrivatePathSecurity') + "`n" + (Get-ScriptFunctionText $scriptPath 'Protect-PrivatePath')
    $module = New-Module -Name ("ClaudexAclTest" + [guid]::NewGuid().ToString('N')) -ScriptBlock ([scriptblock]::Create(
        "`$isWindowsPlatform = `$true`n" + $definitions + "`nExport-ModuleMember -Function Protect-PrivatePath, Test-PrivatePathSecurity"))

    $temporary = Join-Path ([IO.Path]::GetTempPath()) ('claudex-acl-test-' + [guid]::NewGuid().ToString('N'))
    try {
        $directory = Join-Path $temporary 'private'
        $file = Join-Path $directory 'secret.txt'
        [IO.Directory]::CreateDirectory($directory) | Out-Null
        [IO.File]::WriteAllText($file, 'secret')

        foreach ($attempt in 1..3) {
            & $module { param($p) Protect-PrivatePath $p $true } $directory
            & $module { param($p) Protect-PrivatePath $p $false } $file
        }

        foreach ($case in @(@($directory, 'ContainerInherit, ObjectInherit'), @($file, 'None'))) {
            $state = Get-ExplicitPrivateRules $case[0]
            Assert-AclTest $state.Protected "$scriptName protects the DACL of $($case[0])"
            Assert-AclTest ($state.Owner -eq $currentSid.Value) "$scriptName makes the current user own $($case[0])"
            $expected = @($currentSid.Value, 'S-1-5-18', 'S-1-5-32-544' | ForEach-Object {
                '{0}|Allow|FullControl|{1}|False' -f $_, $case[1]
            } | Sort-Object)
            Assert-AclTest (($state.Rules -join ';') -eq ($expected -join ';')) "$scriptName applies exactly the private rules to $($case[0]): $($state.Rules -join ';')"
            Assert-AclTest (& $module { param($p, $o, $i) Test-PrivatePathSecurity $p $o $i } $case[0] $currentSid ([Security.AccessControl.InheritanceFlags] $case[1])) "$scriptName recognizes its own private ACL"
        }

        # A drifted protected ACL must be repaired, not merely skipped.
        $everyone = New-Object Security.Principal.SecurityIdentifier('S-1-1-0')
        & icacls.exe $file /grant ('*' + $everyone.Value + ':(R)') | Out-Null
        Assert-AclTest ($LASTEXITCODE -eq 0) 'icacls adds a drift rule'
        Assert-AclTest (-not (& $module { param($p, $o) Test-PrivatePathSecurity $p $o ([Security.AccessControl.InheritanceFlags]::None) } $file $currentSid)) "$scriptName detects a drifted private ACL"
        & $module { param($p) Protect-PrivatePath $p $false } $file
        $repaired = Get-ExplicitPrivateRules $file
        Assert-AclTest (-not ($repaired.Rules -match '^S-1-1-0\|')) "$scriptName removes drifted access from a protected file"
        Assert-AclTest $repaired.Protected "$scriptName keeps a repaired file protected"
    } finally {
        Remove-Module $module -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Output 'Windows private ACL tests passed'
