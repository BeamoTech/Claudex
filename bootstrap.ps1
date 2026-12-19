[CmdletBinding()]
param([switch] $Login)

& {
param([switch] $Login)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Set-StrictMode -Version 2.0
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$repositoryUrl = 'https://github.com/BeamoTech/Claudex'
$apiUrl = 'https://api.github.com/repos/BeamoTech/Claudex/releases/latest'
$latestUrl = "$repositoryUrl/releases/latest"
# Release assets are served from GitHub and its release asset hosts only.
$allowedHosts = @('github.com', 'objects.githubusercontent.com', 'release-assets.githubusercontent.com')
$temporary = Join-Path ([IO.Path]::GetTempPath()) ('claudex-bootstrap-' + [guid]::NewGuid().ToString('N'))

function Fail([string] $Message) {
    [Console]::Error.WriteLine("Claudex bootstrap: $Message")
    exit 1
}

# Invoke-WebRequest follows redirects. Windows PowerShell reports the final
# URL as HttpWebResponse.ResponseUri and PowerShell 7 as the request of the
# HttpResponseMessage.
function Get-ResponseUri($Response) {
    if ($null -eq $Response) { return $null }
    $base = $Response.PSObject.Properties['BaseResponse']
    if ($null -eq $base -or $null -eq $base.Value) { return $null }
    $responseUri = $base.Value.PSObject.Properties['ResponseUri']
    if ($null -ne $responseUri -and $null -ne $responseUri.Value) { return [Uri] $responseUri.Value }
    $requestMessage = $base.Value.PSObject.Properties['RequestMessage']
    if ($null -ne $requestMessage -and $null -ne $requestMessage.Value) {
        $requestUri = $requestMessage.Value.PSObject.Properties['RequestUri']
        if ($null -ne $requestUri -and $null -ne $requestUri.Value) { return [Uri] $requestUri.Value }
    }
    return $null
}

function Test-AllowedUri($Uri) {
    return $null -ne $Uri -and $Uri.IsAbsoluteUri -and $Uri.Scheme -ceq 'https' -and $Uri.Port -eq 443 -and
        -not $Uri.UserInfo -and $allowedHosts -contains $Uri.DnsSafeHost
}

# Downloads one release asset with at most five redirects, then refuses it
# unless the final URL is HTTPS on an allowlisted host.
function Receive-ReleaseAsset([string] $Uri, [string] $Destination, [int] $TimeoutSec) {
    if (-not (Test-AllowedUri ([Uri] $Uri))) { Fail "refusing non-allowlisted URL: $Uri" }
    $response = Invoke-WebRequest -UseBasicParsing -Headers $headers -Uri $Uri -OutFile $Destination -TimeoutSec $TimeoutSec -MaximumRedirection 5 -PassThru
    $final = Get-ResponseUri $response
    if (-not (Test-AllowedUri $final)) {
        Remove-Item -LiteralPath $Destination -Force -ErrorAction SilentlyContinue
        Fail "refusing redirect to non-allowlisted URL: $(if ($final) { $final.AbsoluteUri } else { "unknown final URL for $Uri" })"
    }
}

# The anonymous GitHub API allows 60 requests an hour per address. When it is
# unavailable or rate limited, the public latest release redirect names the
# same tag.
function Resolve-LatestTag {
    try {
        $release = Invoke-RestMethod -UseBasicParsing -Headers $headers -Uri $apiUrl -TimeoutSec 60
        return [string] $release.tag_name
    } catch { $apiError = $_.Exception.Message }
    try { $response = Invoke-WebRequest -UseBasicParsing -Headers $headers -Uri $latestUrl -Method Head -TimeoutSec 60 -MaximumRedirection 5 }
    catch { Fail "could not resolve the latest release through the GitHub API ($apiError) or $latestUrl ($($_.Exception.Message))" }
    $final = Get-ResponseUri $response
    $prefix = "$repositoryUrl/releases/tag/"
    $finalText = if ($null -ne $final -and (Test-AllowedUri $final)) { $final.AbsoluteUri.TrimEnd('/') } else { '' }
    if (-not $finalText.StartsWith($prefix, [StringComparison]::Ordinal)) {
        Fail 'the latest-release redirect did not stay on the expected GitHub repository'
    }
    return $finalText.Substring($prefix.Length)
}

try {
    [IO.Directory]::CreateDirectory($temporary) | Out-Null
    $headers = @{ 'User-Agent' = 'Claudex-Installer' }
    $tag = Resolve-LatestTag
    if ($tag -notmatch '^v(\d+)\.(\d+)\.(\d+)$') { Fail "the latest release tag is invalid: $tag" }
    $version = $tag.Substring(1)
    $archiveName = "claudex-$version-windows.zip"
    $downloadBase = "$repositoryUrl/releases/download/$tag"
    $archive = Join-Path $temporary $archiveName
    $checksums = Join-Path $temporary 'SHA256SUMS'

    Receive-ReleaseAsset "$downloadBase/$archiveName" $archive 180
    Receive-ReleaseAsset "$downloadBase/SHA256SUMS" $checksums 60

    $matches = @([IO.File]::ReadAllLines($checksums) | ForEach-Object {
        if ($_ -match '^([0-9A-Fa-f]{64})\s+\*?(.+)$' -and $Matches[2] -eq $archiveName) { $Matches[1].ToLowerInvariant() }
    })
    if ($matches.Count -ne 1) { Fail "SHA256SUMS must contain exactly one valid digest for $archiveName" }
    $actual = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $matches[0]) { Fail "checksum mismatch for $archiveName" }

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::OpenRead($archive)
    try {
        $archiveRoot = "claudex-$version"
        foreach ($entry in $zip.Entries) {
            $name = $entry.FullName.Replace('\', '/')
            if (-not $name -or $name.StartsWith('/') -or $name -match '(^|/)\.\.?(?:/|$)' -or
                ($name -ne $archiveRoot -and -not $name.StartsWith("$archiveRoot/"))) {
                Fail "unsafe archive path: $name"
            }
            [uint32]$attributes = [BitConverter]::ToUInt32([BitConverter]::GetBytes([int]$entry.ExternalAttributes), 0)
            $unixType = (($attributes -shr 16) -band 0xF000)
            if ($unixType -eq 0xA000) { Fail "release archive contains a symbolic link: $name" }
            if ($unixType -notin @(0, 0x4000, 0x8000)) { Fail "release archive contains an unsupported Unix file type: $name" }
            $destination = [IO.Path]::GetFullPath((Join-Path $temporary $name))
            $safeRoot = [IO.Path]::GetFullPath($temporary) + [IO.Path]::DirectorySeparatorChar
            if (-not $destination.StartsWith($safeRoot, [StringComparison]::OrdinalIgnoreCase)) { Fail "unsafe archive path: $name" }
        }
    } finally { $zip.Dispose() }

    [IO.Compression.ZipFile]::ExtractToDirectory($archive, $temporary)
    $sourceRoot = Join-Path $temporary "claudex-$version"
    foreach ($required in @('package.json', 'install.ps1', 'claudex.ps1', 'codex-session.ps1', 'settings.json')) {
        if (-not (Test-Path -LiteralPath (Join-Path $sourceRoot $required) -PathType Leaf)) { Fail "release archive is missing $required" }
    }
    $manifest = Get-Content -LiteralPath (Join-Path $sourceRoot 'package.json') -Raw | ConvertFrom-Json
    if ([string] $manifest.version -ne $version) { Fail "archive version $($manifest.version) does not match release $version" }

    [Console]::WriteLine("Installing Claudex $version from its verified GitHub release...")
    $savedInstallMethod = [Environment]::GetEnvironmentVariable('CLAUDEX_INSTALL_METHOD', 'Process')
    $env:CLAUDEX_INSTALL_METHOD = 'archive'
    $arguments = @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $sourceRoot 'install.ps1'))
    if ($Login) { $arguments += '-Login' }
    $savedModulePath = [Environment]::GetEnvironmentVariable('PSModulePath', 'Process')
    try {
        # Clear an inherited PowerShell 7 PSModulePath so Windows PowerShell 5.1
        # loads its own built-in modules cleanly.
        Remove-Item Env:PSModulePath -ErrorAction SilentlyContinue
        & powershell.exe @arguments
        $installerExitCode = $LASTEXITCODE
    } finally {
        [Environment]::SetEnvironmentVariable('CLAUDEX_INSTALL_METHOD', $savedInstallMethod, 'Process')
        if ($null -ne $savedModulePath) { [Environment]::SetEnvironmentVariable('PSModulePath', $savedModulePath, 'Process') }
    }
    if ($installerExitCode -ne 0) { Fail "Claudex installer failed with exit code $installerExitCode" }
} finally {
    if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction SilentlyContinue }
}
} -Login:$Login
