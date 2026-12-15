# Package manager entry point for PowerShell. It does what claudex-package.cmd
# does, without cmd.exe: a Scoop shim for a .cmd target runs every argument
# through cmd, which expands %NAME% and treats & | < > as commands. Here each
# argument PowerShell hands this script reaches Node exactly, and the exit code
# is returned. PowerShell's own parameter binding still consumes a bare -- and
# splits -name:value before this script runs.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$node = Get-Command node -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $node) {
    [Console]::Error.WriteLine("claudex: Node.js was not found in PATH; install Node.js 18 or newer and retry")
    exit 9009
}
$entry = Join-Path $PSScriptRoot 'claudex-package.mjs'

# PowerShell 7.3 and newer quote native arguments correctly. Windows
# PowerShell 5.1 (and the Legacy mode) drops empty arguments and does not
# escape embedded quotes, so build the command line with the rules Node's
# runtime uses to split it.
$standardPassing = $null -ne (Get-Variable -Name PSNativeCommandArgumentPassing -ErrorAction SilentlyContinue) -and
    $PSNativeCommandArgumentPassing -ne 'Legacy'
if ($standardPassing) {
    & $node.Source $entry @args
    exit $LASTEXITCODE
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

# Run Node with PowerShell's own native command call so its output behaves as
# any native command's: the console when nothing consumes it, and the pipeline
# when the caller captures or pipes it. Process.Start would always write to the
# console and leave `$x = claudex ...` empty. The stop parsing token passes the
# prepared command line verbatim; Windows expands the single %NAME% once and
# does not rescan the value, so % in an argument stays literal.
$commandLineVariable = 'CLAUDEX_PACKAGE_COMMAND_LINE'
[Environment]::SetEnvironmentVariable($commandLineVariable,
    ((@($entry) + @($args | ForEach-Object { [string] $_ }) | ForEach-Object { ConvertTo-NativeArgument $_ }) -join ' '), 'Process')
# Node's stderr must not become a terminating error when the caller redirects it.
$ErrorActionPreference = 'Continue'
try {
    & $node.Source --% %CLAUDEX_PACKAGE_COMMAND_LINE%
    $exitCode = $LASTEXITCODE
} finally {
    [Environment]::SetEnvironmentVariable($commandLineVariable, $null, 'Process')
}
exit $exitCode
