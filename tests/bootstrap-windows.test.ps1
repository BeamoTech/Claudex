$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$root = Split-Path -Parent $PSScriptRoot
$expectedFailure = 'bootstrap fixture stopped after the checksum download'
$expectedDownloads = @(
    'download:https://github.com/BeamoTech/Claudex/releases/download/v9.8.7/claudex-9.8.7-windows.zip',
    'download:https://github.com/BeamoTech/Claudex/releases/download/v9.8.7/SHA256SUMS'
)

# The release lookup uses the GitHub API and, when the API is rate limited,
# the latest release redirect. Both paths then download through the tag.
foreach ($lookup in @(
    @{ Name = 'GitHub API'; RateLimited = $false; Calls = @('api:https://api.github.com/repos/BeamoTech/Claudex/releases/latest') + $expectedDownloads },
    @{ Name = 'rate limited API fallback'; RateLimited = $true; Calls = @('api:https://api.github.com/repos/BeamoTech/Claudex/releases/latest',
        'head:https://github.com/BeamoTech/Claudex/releases/latest') + $expectedDownloads }
)) {
    $global:ClaudexBootstrapTestCalls = New-Object 'System.Collections.Generic.List[string]'
    $global:ClaudexBootstrapTestArchive = $null
    $global:ClaudexBootstrapTestRateLimited = $lookup.RateLimited
    $failure = $null
    try {
        & {
            function Invoke-RestMethod {
                param([switch] $UseBasicParsing, [hashtable] $Headers, [string] $Uri, [int] $TimeoutSec)
                $global:ClaudexBootstrapTestCalls.Add("api:$Uri")
                if ($global:ClaudexBootstrapTestRateLimited) { throw 'The remote server returned an error: (403) Forbidden. API rate limit exceeded.' }
                return [pscustomobject] @{ tag_name = 'v9.8.7' }
            }

            function Invoke-WebRequest {
                param([switch] $UseBasicParsing, [hashtable] $Headers, [string] $Uri, [string] $OutFile, [int] $TimeoutSec,
                    [int] $MaximumRedirection, [string] $Method, [switch] $PassThru)
                if ($Method -eq 'Head') {
                    $global:ClaudexBootstrapTestCalls.Add("head:$Uri")
                    return [pscustomobject] @{ BaseResponse = [pscustomobject] @{ ResponseUri = [Uri] 'https://github.com/BeamoTech/Claudex/releases/tag/v9.8.7' } }
                }
                $global:ClaudexBootstrapTestCalls.Add("download:$Uri")
                if ($MaximumRedirection -ne 5) { throw "download without a redirect limit: $Uri" }
                if ($Uri.EndsWith('/SHA256SUMS', [StringComparison]::Ordinal)) {
                    throw 'bootstrap fixture stopped after the checksum download'
                }
                $global:ClaudexBootstrapTestArchive = $OutFile
                [IO.File]::WriteAllText($OutFile, 'fixture')
                if ($PassThru) { return [pscustomobject] @{ BaseResponse = [pscustomobject] @{ ResponseUri = [Uri] 'https://release-assets.githubusercontent.com/github-production-release-asset/archive' } } }
            }

            & (Join-Path $root 'bootstrap.ps1')
        }
    } catch {
        $failure = $_.Exception.Message
    }

    if ($failure -ne $expectedFailure) { throw "Windows bootstrap fixture ($($lookup.Name)) failed unexpectedly: $failure" }
    $expectedCalls = @($lookup.Calls)
    if ($global:ClaudexBootstrapTestCalls.Count -ne $expectedCalls.Count) {
        throw "Windows bootstrap ($($lookup.Name)) made $($global:ClaudexBootstrapTestCalls.Count) requests, expected $($expectedCalls.Count): $($global:ClaudexBootstrapTestCalls -join ', ')"
    }
    for ($index = 0; $index -lt $expectedCalls.Count; $index += 1) {
        if ($global:ClaudexBootstrapTestCalls[$index] -ne $expectedCalls[$index]) {
            throw "Windows bootstrap ($($lookup.Name)) request $index was $($global:ClaudexBootstrapTestCalls[$index]), expected $($expectedCalls[$index])"
        }
    }
    if (-not $global:ClaudexBootstrapTestArchive -or (Test-Path -LiteralPath $global:ClaudexBootstrapTestArchive)) {
        throw "Windows bootstrap ($($lookup.Name)) did not clean up the interrupted download"
    }
}

[Console]::WriteLine('Windows bootstrap release lookup and download tests passed')
Remove-Variable -Name ClaudexBootstrapTestCalls, ClaudexBootstrapTestArchive, ClaudexBootstrapTestRateLimited -Scope Global

# Verification failure paths run in a child process because bootstrap.ps1 exits
# on failure. Each rejected release must fail clearly, never run its
# installer, and leave no extraction directory behind.
if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
    $utf8 = New-Object Text.UTF8Encoding($false)
    $fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('claudex-bootstrap-fixtures-' + [guid]::NewGuid().ToString('N'))
    $childTemp = Join-Path $fixtureRoot 'tmp'
    $installLog = Join-Path $fixtureRoot 'install.log'
    $wrapper = Join-Path $fixtureRoot 'wrapper.ps1'
    $shell = (Get-Process -Id $PID).Path
    $bootstrapFailures = @()
    $savedVariables = @{}
    foreach ($variable in @('TMP', 'TEMP', 'FAKE_BOOTSTRAP_FIXTURE', 'FAKE_BOOTSTRAP_INSTALL_LOG', 'FAKE_BOOTSTRAP_API_FAIL',
        'FAKE_BOOTSTRAP_LATEST', 'FAKE_BOOTSTRAP_ARCHIVE_FINAL')) {
        $savedVariables[$variable] = [Environment]::GetEnvironmentVariable($variable, 'Process')
    }
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    try {
        [IO.Directory]::CreateDirectory($childTemp) | Out-Null
        $escapedBootstrap = (Join-Path $root 'bootstrap.ps1').Replace("'", "''")
        [IO.File]::WriteAllText($wrapper, @"
function Invoke-RestMethod {
    param([switch] `$UseBasicParsing, [hashtable] `$Headers, [string] `$Uri, [int] `$TimeoutSec)
    if (`$env:FAKE_BOOTSTRAP_API_FAIL) { throw 'The remote server returned an error: (403) Forbidden. API rate limit exceeded.' }
    return [pscustomobject] @{ tag_name = 'v9.8.7' }
}
function Invoke-WebRequest {
    param([switch] `$UseBasicParsing, [hashtable] `$Headers, [string] `$Uri, [string] `$OutFile, [int] `$TimeoutSec,
        [int] `$MaximumRedirection, [string] `$Method, [switch] `$PassThru)
    `$final = `$Uri
    switch (`$Uri) {
        'https://github.com/BeamoTech/Claudex/releases/latest' {
            `$final = if (`$env:FAKE_BOOTSTRAP_LATEST) { `$env:FAKE_BOOTSTRAP_LATEST } else { 'https://github.com/BeamoTech/Claudex/releases/tag/v9.8.7' }
        }
        'https://github.com/BeamoTech/Claudex/releases/download/v9.8.7/SHA256SUMS' { Copy-Item -LiteralPath (Join-Path `$env:FAKE_BOOTSTRAP_FIXTURE 'SHA256SUMS') -Destination `$OutFile }
        'https://github.com/BeamoTech/Claudex/releases/download/v9.8.7/claudex-9.8.7-windows.zip' {
            Copy-Item -LiteralPath (Join-Path `$env:FAKE_BOOTSTRAP_FIXTURE 'archive.zip') -Destination `$OutFile
            `$final = if (`$env:FAKE_BOOTSTRAP_ARCHIVE_FINAL) { `$env:FAKE_BOOTSTRAP_ARCHIVE_FINAL } else { 'https://release-assets.githubusercontent.com/github-production-release-asset/archive' }
        }
        default { throw "unexpected request: `$Uri" }
    }
    return [pscustomobject] @{ BaseResponse = [pscustomobject] @{ ResponseUri = [Uri] `$final } }
}
function powershell.exe { [IO.File]::WriteAllText(`$env:FAKE_BOOTSTRAP_INSTALL_LOG, (`$args -join ' ')); `$global:LASTEXITCODE = 0 }
& '$escapedBootstrap' -Login
exit `$LASTEXITCODE
"@, $utf8)

        function New-BootstrapFixture([string] $Name, [string] $ManifestVersion = '9.8.7', [string] $ExtraEntry = '', [switch] $Symlink) {
            $fixture = Join-Path $fixtureRoot $Name
            $releaseRoot = Join-Path $fixture 'source\claudex-9.8.7'
            [IO.Directory]::CreateDirectory($releaseRoot) | Out-Null
            [IO.File]::WriteAllText((Join-Path $releaseRoot 'package.json'), "{`"version`":`"$ManifestVersion`"}`n", $utf8)
            foreach ($required in @('install.ps1', 'claudex.ps1', 'codex-session.ps1', 'settings.json')) {
                [IO.File]::WriteAllText((Join-Path $releaseRoot $required), '', $utf8)
            }
            $archive = Join-Path $fixture 'archive.zip'
            [IO.Compression.ZipFile]::CreateFromDirectory((Join-Path $fixture 'source'), $archive)
            if ($ExtraEntry -or $Symlink) {
                $zip = [IO.Compression.ZipFile]::Open($archive, [IO.Compression.ZipArchiveMode]::Update)
                try {
                    if ($ExtraEntry) { [void] $zip.CreateEntry($ExtraEntry) }
                    if ($Symlink) {
                        $link = $zip.CreateEntry('claudex-9.8.7/link')
                        $link.ExternalAttributes = [int] (0xA1FF -shl 16)
                        $writer = New-Object IO.StreamWriter($link.Open())
                        try { $writer.Write('../outside') } finally { $writer.Dispose() }
                    }
                } finally { $zip.Dispose() }
            }
            return $fixture
        }

        function Set-BootstrapSums([string] $Fixture, [string[]] $Lines) {
            [IO.File]::WriteAllText((Join-Path $Fixture 'SHA256SUMS'), (($Lines -join "`n") + "`n"), $utf8)
        }

        function Get-FixtureDigest([string] $Fixture) {
            return (Get-FileHash -LiteralPath (Join-Path $Fixture 'archive.zip') -Algorithm SHA256).Hash.ToLowerInvariant()
        }

        function Invoke-BootstrapFixture([string] $Fixture, [hashtable] $Environment = @{}) {
            Remove-Item -LiteralPath $installLog -Force -ErrorAction SilentlyContinue
            $env:TMP = $childTemp
            $env:TEMP = $childTemp
            $env:FAKE_BOOTSTRAP_FIXTURE = $Fixture
            $env:FAKE_BOOTSTRAP_INSTALL_LOG = $installLog
            foreach ($name in $Environment.Keys) { [Environment]::SetEnvironmentVariable($name, $Environment[$name], 'Process') }
            $savedPreference = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                $output = & $shell -NoLogo -NoProfile -ExecutionPolicy Bypass -File $wrapper 2>&1 | ForEach-Object { [string] $_ } | Out-String
                $exitCode = $LASTEXITCODE
            } finally {
                $ErrorActionPreference = $savedPreference
                foreach ($variable in $savedVariables.Keys) { [Environment]::SetEnvironmentVariable($variable, $savedVariables[$variable], 'Process') }
            }
            return [pscustomobject] @{ ExitCode = $exitCode; Output = $output }
        }

        $zero = '0' * 64
        $fixture = New-BootstrapFixture 'valid'
        Set-BootstrapSums $fixture @("$(Get-FixtureDigest $fixture)  claudex-9.8.7-windows.zip")
        $result = Invoke-BootstrapFixture $fixture
        if ($result.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $installLog) -or -not ([IO.File]::ReadAllText($installLog)).EndsWith('-Login')) {
            $bootstrapFailures += "a release with a valid checksum runs its installer: $($result.Output)"
        }
        $result = Invoke-BootstrapFixture $fixture @{ FAKE_BOOTSTRAP_API_FAIL = '1' }
        if ($result.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $installLog)) {
            $bootstrapFailures += "a rate limited GitHub API falls back to the latest release redirect: $($result.Output)"
        }

        $cases = @()
        $cases += @{ Name = 'a download redirected to a host outside the allowlist is rejected'; Fixture = $fixture
            Environment = @{ FAKE_BOOTSTRAP_ARCHIVE_FINAL = 'https://downloads.example.invalid/claudex-9.8.7-windows.zip' }
            Expected = 'refusing redirect to non-allowlisted URL: https://downloads.example.invalid/claudex-9.8.7-windows.zip' }
        $cases += @{ Name = 'a download redirected off HTTPS is rejected'; Fixture = $fixture
            Environment = @{ FAKE_BOOTSTRAP_ARCHIVE_FINAL = 'http://github.com/BeamoTech/Claudex/releases/download/v9.8.7/claudex-9.8.7-windows.zip' }
            Expected = 'refusing redirect to non-allowlisted URL: http://github.com/' }
        $cases += @{ Name = 'a latest release redirect away from the repository is rejected'; Fixture = $fixture
            Environment = @{ FAKE_BOOTSTRAP_API_FAIL = '1'; FAKE_BOOTSTRAP_LATEST = 'https://github.com/Someone/Claudex/releases/tag/v9.8.7' }
            Expected = 'the latest-release redirect did not stay on the expected GitHub repository' }
        $fixture = New-BootstrapFixture 'mismatch'
        Set-BootstrapSums $fixture @("$zero  claudex-9.8.7-windows.zip")
        $cases += @{ Name = 'a checksum mismatch is rejected'; Fixture = $fixture; Expected = 'checksum mismatch for claudex-9.8.7-windows.zip' }
        $fixture = New-BootstrapFixture 'missing'
        Set-BootstrapSums $fixture @("$(Get-FixtureDigest $fixture)  claudex-9.8.7.tar.gz")
        $cases += @{ Name = 'a missing checksum entry is rejected'; Fixture = $fixture; Expected = 'SHA256SUMS must contain exactly one valid digest for claudex-9.8.7-windows.zip' }
        $fixture = New-BootstrapFixture 'duplicate'
        Set-BootstrapSums $fixture @("$(Get-FixtureDigest $fixture)  claudex-9.8.7-windows.zip", "$zero  claudex-9.8.7-windows.zip")
        $cases += @{ Name = 'duplicate checksum entries are rejected'; Fixture = $fixture; Expected = 'SHA256SUMS must contain exactly one valid digest for claudex-9.8.7-windows.zip' }
        $fixture = New-BootstrapFixture 'malformed'
        Set-BootstrapSums $fixture @("$((Get-FixtureDigest $fixture).Substring(1))  claudex-9.8.7-windows.zip")
        $cases += @{ Name = 'a malformed digest is rejected'; Fixture = $fixture; Expected = 'SHA256SUMS must contain exactly one valid digest for claudex-9.8.7-windows.zip' }
        $fixture = New-BootstrapFixture 'outside-root' -ExtraEntry 'outside.txt'
        Set-BootstrapSums $fixture @("$(Get-FixtureDigest $fixture)  claudex-9.8.7-windows.zip")
        $cases += @{ Name = 'an archive entry outside the release root is rejected'; Fixture = $fixture; Expected = 'unsafe archive path: outside.txt' }
        $fixture = New-BootstrapFixture 'traversal' -ExtraEntry 'claudex-9.8.7/../outside.txt'
        Set-BootstrapSums $fixture @("$(Get-FixtureDigest $fixture)  claudex-9.8.7-windows.zip")
        $cases += @{ Name = 'a traversing archive entry is rejected'; Fixture = $fixture; Expected = 'unsafe archive path: claudex-9.8.7/../outside.txt' }
        $fixture = New-BootstrapFixture 'symlink' -Symlink
        Set-BootstrapSums $fixture @("$(Get-FixtureDigest $fixture)  claudex-9.8.7-windows.zip")
        $cases += @{ Name = 'an archive with a symbolic link is rejected'; Fixture = $fixture; Expected = 'release archive contains a symbolic link: claudex-9.8.7/link' }
        $fixture = New-BootstrapFixture 'version' -ManifestVersion '1.0.0'
        Set-BootstrapSums $fixture @("$(Get-FixtureDigest $fixture)  claudex-9.8.7-windows.zip")
        $cases += @{ Name = 'a release whose manifest version differs is rejected'; Fixture = $fixture; Expected = 'archive version 1.0.0 does not match release 9.8.7' }

        foreach ($case in $cases) {
            $result = Invoke-BootstrapFixture $case.Fixture $(if ($case.ContainsKey('Environment')) { $case.Environment } else { @{} })
            $leftovers = @(Get-ChildItem -LiteralPath $childTemp -Force -ErrorAction SilentlyContinue)
            if ($result.ExitCode -ne 1) { $bootstrapFailures += "$($case.Name): exit code $($result.ExitCode)" }
            elseif (-not $result.Output.Contains("Claudex bootstrap: $($case.Expected)")) { $bootstrapFailures += "$($case.Name): missing '$($case.Expected)' in: $($result.Output)" }
            elseif (Test-Path -LiteralPath $installLog) { $bootstrapFailures += "$($case.Name): the installer ran" }
            elseif ($leftovers.Count -gt 0) { $bootstrapFailures += "$($case.Name): extraction directory left behind" }
        }
    } finally {
        foreach ($variable in $savedVariables.Keys) { [Environment]::SetEnvironmentVariable($variable, $savedVariables[$variable], 'Process') }
        Remove-Item -LiteralPath $fixtureRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($bootstrapFailures.Count -gt 0) { throw ("Windows bootstrap verification failures:`n" + ($bootstrapFailures -join "`n")) }
    [Console]::WriteLine('Windows bootstrap checksum and archive rejection tests passed')
}
