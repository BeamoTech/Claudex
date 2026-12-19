$ErrorActionPreference = 'SilentlyContinue'
# Strip inherited PowerShell 7/Preview module paths under Windows PowerShell 5.1
# so built in modules do not collide with PowerShell 7 extended type data. Only
# rewrite PSModulePath when a PowerShell 7 entry is actually present so we do
# not trigger unnecessary ModuleAnalysisCache invalidation.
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
$utf8 = New-Object Text.UTF8Encoding($false)
[Console]::OutputEncoding = $utf8

$raw = [Console]::In.ReadToEnd()
if ($null -ne $raw) { $raw = $raw.TrimStart([char]0xFEFF) }
if ([string]::IsNullOrWhiteSpace($raw)) {
    $pipelineInput = @($input)
    if ($pipelineInput.Count -gt 0) { $raw = ($pipelineInput -join "`n").TrimStart([char]0xFEFF) }
}
$data = $null
if (-not [string]::IsNullOrWhiteSpace($raw)) {
    try { $data = $raw | ConvertFrom-Json } catch { $data = $null }
    if ($null -eq $data) {
        try {
            Import-Module Microsoft.PowerShell.Utility -ErrorAction SilentlyContinue
            $data = $raw | ConvertFrom-Json
        } catch { $data = $null }
    }
}

$configDir = if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { Join-Path $env:USERPROFILE '.config\claudex' }
$modelId = ''
$displayName = ''
$effort = ''
$contextPercent = $null
$sessionId = ''
$currentContextTokens = 0
$contextWindowSize = 0
$inputColumns = 0
$sessionPersistenceEnabled = $env:CLAUDEX_NO_SESSION_PERSISTENCE -ne '1'

function ConvertTo-TerminalSafeText([AllowNull()][string] $Value) {
    if ([string]::IsNullOrEmpty($Value)) { return '' }
    # Remove string-carrying protocols first so their payloads cannot become
    # visible spoofing text, then neutralize CSI, C0/C1, and bidi formatting.
    $safe = [regex]::Replace($Value, '(?:\x1B\]|\u009D)[^\x07\x1B\u009C]*(?:\x07|\x1B\\|\u009C)?', '')
    $safe = [regex]::Replace($safe, '(?:\x1B\[|\u009B)[0-?]*[ -/]*[@-~]', '')
    $safe = [regex]::Replace($safe, '(?:\x1B[P_^X]|[\u0090\u0098\u009E\u009F])[^\x1B\u009C]*(?:\x1B\\|\u009C)?', '')
    $safe = [regex]::Replace($safe, '\x1B.', '')
    return [regex]::Replace($safe, '[\x00-\x1F\x7F-\x9F\u061C\u200E\u200F\u202A-\u202E\u2066-\u2069]', '')
}

function ConvertTo-TerminalSafeLabel([AllowNull()][string] $Value) {
    if ([string]::IsNullOrEmpty($Value)) { return '' }
    # Model and effort fields are semantic labels rather than free-form text.
    # Keep only the prefix before the first terminal control or bidi formatter;
    # otherwise text following a removed protocol could join or spoof a label.
    # This script applies its owned SGR only after the label crosses this bound.
    $unsafe = [regex]::Match($Value, '[\x00-\x1F\x7F-\x9F\u061C\u200E\u200F\u202A-\u202E\u2066-\u2069]')
    if ($unsafe.Success) { return $Value.Substring(0, $unsafe.Index) }
    return $Value
}

function Start-UsageRefreshWithoutPrivateEnvironment([hashtable] $Parameters) {
    $privateNames = @(
        'CLAUDEX_PROXY_TOKEN', 'CLAUDEX_PROXY_URL', 'CLAUDEX_PROXY_CONFIG', 'CLAUDEX_PROXY_BIN',
        'ANTHROPIC_AUTH_TOKEN', 'ANTHROPIC_BASE_URL', 'CLAUDE_CODE_USE_BEDROCK',
        'CLAUDE_CODE_USE_VERTEX', 'CLAUDE_CODE_USE_FOUNDRY', 'ANTHROPIC_BEDROCK_BASE_URL',
        'ANTHROPIC_BEDROCK_MANTLE_BASE_URL', 'ANTHROPIC_VERTEX_BASE_URL', 'ANTHROPIC_VERTEX_PROJECT_ID',
        'ANTHROPIC_FOUNDRY_BASE_URL', 'ANTHROPIC_FOUNDRY_RESOURCE', 'ANTHROPIC_FOUNDRY_API_KEY', 'ANTHROPIC_API_KEY',
        'CLAUDE_CODE_OAUTH_TOKEN', 'ANTHROPIC_CUSTOM_HEADERS', 'ANTHROPIC_MODEL',
        'ANTHROPIC_SMALL_FAST_MODEL', 'ANTHROPIC_SMALL_FAST_MODEL_AWS_REGION',
        'ANTHROPIC_CUSTOM_MODEL_OPTION', 'ANTHROPIC_CUSTOM_MODEL_OPTION_NAME',
        'ANTHROPIC_CUSTOM_MODEL_OPTION_DESCRIPTION'
    )
    $saved = @{}
    foreach ($name in $privateNames) {
        $existing = [Environment]::GetEnvironmentVariable($name, 'Process')
        if ($null -ne $existing) {
            $saved[$name] = $existing
            [Environment]::SetEnvironmentVariable($name, $null, 'Process')
        }
    }
    try { return Start-Process @Parameters }
    finally {
        foreach ($name in $saved.Keys) {
            [Environment]::SetEnvironmentVariable($name, [string] $saved[$name], 'Process')
        }
    }
}

function Remove-StaleStatuslineCache([string] $CacheDirectory, [string] $ProtectedFile) {
    if (-not [IO.Directory]::Exists($CacheDirectory)) { return }
    $cutoff = [DateTime]::UtcNow.AddDays(-7)
    $survivors = New-Object 'Collections.Generic.List[IO.FileInfo]'
    try {
        $dirInfo = New-Object IO.DirectoryInfo($CacheDirectory)
        foreach ($file in $dirInfo.EnumerateFiles()) {
            $name = $file.Name
            if (($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
            if ($name -cnotmatch '^[A-Za-z0-9._-]+$' -or $name.StartsWith('.context.tmp.', [StringComparison]::Ordinal)) { continue }
            if ($file.LastWriteTimeUtc -lt $cutoff -and -not [StringComparer]::OrdinalIgnoreCase.Equals($file.FullName, $ProtectedFile)) {
                try { $file.Delete() } catch { }
            } else {
                $survivors.Add($file)
            }
        }
    } catch { return }
    if ($survivors.Count -le 128) { return }
    $excess = $survivors.Count - 128
    $sorted = @($survivors | Sort-Object LastWriteTimeUtc)
    $removed = 0
    foreach ($file in $sorted) {
        if ($removed -ge $excess) { break }
        if ([StringComparer]::OrdinalIgnoreCase.Equals($file.FullName, $ProtectedFile)) { continue }
        try {
            $file.Delete()
            $removed++
        } catch { }
    }
}

if ($data) {
    if ($null -ne $data.PSObject.Properties['model'] -and $data.model) {
        if ($null -ne $data.model.PSObject.Properties['id']) { $modelId = [string] $data.model.id }
        if ($null -ne $data.model.PSObject.Properties['display_name']) { $displayName = [string] $data.model.display_name }
    }
    if ($null -ne $data.PSObject.Properties['effort'] -and $data.effort -and $null -ne $data.effort.PSObject.Properties['level']) { $effort = [string] $data.effort.level }
    if ($null -ne $data.PSObject.Properties['context_window'] -and $data.context_window -and $null -ne $data.context_window.PSObject.Properties['used_percentage'] -and $null -ne $data.context_window.used_percentage) {
        $contextPercent = [string] [math]::Floor([double] $data.context_window.used_percentage)
    }
    if ($null -ne $data.PSObject.Properties['session_id']) { $sessionId = [string] $data.session_id }
    if ($null -ne $data.PSObject.Properties['context_window'] -and $data.context_window) {
        # The current request occupancy, matching how Claude Code computes
        # used_percentage. total_input_tokens is a cumulative session total.
        $currentUsage = if ($null -ne $data.context_window.PSObject.Properties['current_usage']) { $data.context_window.current_usage } else { $null }
        if ($currentUsage -is [Management.Automation.PSCustomObject]) {
            foreach ($name in @('input_tokens', 'cache_creation_input_tokens', 'cache_read_input_tokens')) {
                $property = $currentUsage.PSObject.Properties[$name]
                if ($null -eq $property -or $null -eq $property.Value -or $property.Value -is [string] -or $property.Value -is [bool]) { continue }
                try { $tokens = [double] $property.Value } catch { continue }
                if ($tokens -ge 0) { $currentContextTokens += [long] [math]::Floor($tokens) }
            }
        }
        if ($null -ne $data.context_window.PSObject.Properties['context_window_size'] -and $null -ne $data.context_window.context_window_size) {
            $contextWindowSize = [long] $data.context_window.context_window_size
        }
    }
    if ($null -ne $data.PSObject.Properties['columns']) { [int]::TryParse([string] $data.columns, [ref] $inputColumns) | Out-Null }
}

if (-not $contextPercent -or $contextPercent -eq '0') {
    if ($currentContextTokens -gt 0 -and $contextWindowSize -gt 0) {
        $computed = [math]::Floor(($currentContextTokens * 100.0) / $contextWindowSize)
        $contextPercent = if ($computed -gt 0) { [string] $computed } else { '<1' }
    } else {
        $contextPercent = $null
    }
}

if ($sessionPersistenceEnabled -and $sessionId -cmatch '^[A-Za-z0-9._-]+$') {
    $cacheDir = Join-Path $configDir 'statusline-cache'
    $cacheFile = Join-Path $cacheDir $sessionId
    $cacheExisted = [IO.File]::Exists($cacheFile)
    $cached = ''
    if ($cacheExisted) {
        try { $cached = [IO.File]::ReadAllText($cacheFile).Trim() } catch { $cached = '' }
    }
    if ($contextPercent) {
        if ($cached -cne $contextPercent) {
            $temporaryCache = $null
            try {
                if (-not [IO.Directory]::Exists($cacheDir)) { [IO.Directory]::CreateDirectory($cacheDir) | Out-Null }
                $temporaryCache = Join-Path $cacheDir ('.context.tmp.' + [guid]::NewGuid().ToString('N'))
                [IO.File]::WriteAllText($temporaryCache, "$contextPercent`n", $utf8)
                Move-Item -LiteralPath $temporaryCache -Destination $cacheFile -Force
                $temporaryCache = $null
                if (-not $cacheExisted) { Remove-StaleStatuslineCache $cacheDir $cacheFile }
            } catch { } finally {
                if ($temporaryCache -and [IO.File]::Exists($temporaryCache)) { try { [IO.File]::Delete($temporaryCache) } catch { } }
            }
        }
    } elseif ($cached -match '^([1-9][0-9]{0,2}|<1)$') {
        $contextPercent = $cached
    }
}

$settingsData = $null
$settingsLoaded = $false
function Get-StatuslineSettingsData {
    if ($script:settingsLoaded) { return $script:settingsData }
    $script:settingsLoaded = $true
    $settingsPath = Join-Path $configDir 'settings.json'
    if ([IO.File]::Exists($settingsPath)) {
        try { $script:settingsData = ([IO.File]::ReadAllText($settingsPath) | ConvertFrom-Json) } catch { $script:settingsData = $null }
    }
    return $script:settingsData
}

if ($env:CLAUDEX_SESSION_MODE) {
    $effort = $env:CLAUDEX_SESSION_MODE
} else {
    if (-not $effort) {
        $effort = if ($env:CLAUDE_CODE_EFFORT_LEVEL) { $env:CLAUDE_CODE_EFFORT_LEVEL } else { $env:CLAUDE_EFFORT }
    }
    if (-not $effort) {
        $loadedSettings = Get-StatuslineSettingsData
        if ($loadedSettings -and $null -ne $loadedSettings.PSObject.Properties['effortLevel']) {
            $effort = [string] $loadedSettings.effortLevel
        }
    }
}
$modelId = ConvertTo-TerminalSafeLabel $modelId
$displayName = ConvertTo-TerminalSafeLabel $displayName
$effort = ConvertTo-TerminalSafeLabel $effort
if (-not $effort) { $effort = 'adaptive' }

$usageSummary = ''
$usageDisplay = if ($env:CLAUDEX_USAGE_DISPLAY) { $env:CLAUDEX_USAGE_DISPLAY } else { 'on' }
$usageHelper = if ($env:CLAUDEX_USAGE_LIMIT_BIN) { $env:CLAUDEX_USAGE_LIMIT_BIN } else { Join-Path $configDir 'usage-limit.ps1' }
if ($usageDisplay -ne 'off' -and [IO.File]::Exists($usageHelper)) {
    try {
        $refreshSeconds = 300
        $maxStaleSeconds = 86400
        if ($env:CLAUDEX_USAGE_REFRESH_SECONDS) {
            $candidate = 0
            if ([int]::TryParse($env:CLAUDEX_USAGE_REFRESH_SECONDS, [ref] $candidate) -and $candidate -ge 60 -and $candidate -le 3600) {
                $refreshSeconds = $candidate
            }
        }
        if ($env:CLAUDEX_USAGE_MAX_STALE_SECONDS) {
            $candidate = 0
            if ([int]::TryParse($env:CLAUDEX_USAGE_MAX_STALE_SECONDS, [ref] $candidate) -and $candidate -ge $refreshSeconds -and $candidate -le 604800) {
                $maxStaleSeconds = $candidate
            }
        }
        $usageCacheDir = Join-Path $configDir 'usage-cache'
        $summaryPath = Join-Path $usageCacheDir 'summary'
        $lastAttemptPath = Join-Path $usageCacheDir 'last-attempt'
        $lastSuccessPath = Join-Path $usageCacheDir 'last-success'
        $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        $lastAttempt = 0L
        if ([IO.File]::Exists($lastAttemptPath)) { [long]::TryParse(([IO.File]::ReadAllText($lastAttemptPath).Trim()), [ref] $lastAttempt) | Out-Null }
        if ($now - $lastAttempt -ge $refreshSeconds) {
            try {
                if (-not [IO.Directory]::Exists($usageCacheDir)) { [IO.Directory]::CreateDirectory($usageCacheDir) | Out-Null }
                [IO.File]::WriteAllText($lastAttemptPath, "$now`n", $utf8)
                # The helper owns the complete generation-safe lock protocol. A
                # losing helper exits quickly without touching the current owner.
                $powershell = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
                $arguments = @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $usageHelper + '"'), '-RefreshCache')
                $refreshParameters = @{
                    FilePath = $powershell
                    ArgumentList = $arguments
                    WindowStyle = 'Hidden'
                    PassThru = $true
                    RedirectStandardOutput = 'NUL'
                    RedirectStandardError = '\\.\NUL'
                }
                [void] (Start-UsageRefreshWithoutPrivateEnvironment $refreshParameters)
            } catch { }
        }
        $lastSuccess = 0L
        if ([IO.File]::Exists($lastSuccessPath)) { [long]::TryParse(([IO.File]::ReadAllText($lastSuccessPath).Trim()), [ref] $lastSuccess) | Out-Null }
        if ($lastSuccess -gt 0 -and $lastSuccess -le $now -and $now - $lastSuccess -le $maxStaleSeconds -and [IO.File]::Exists($summaryPath)) {
            $usageSummary = [IO.File]::ReadAllText($summaryPath).Trim()
        }
    } catch { $usageSummary = '' }
}
$usageSummary = ConvertTo-TerminalSafeText $usageSummary

$modelName = switch -Wildcard ($modelId) {
    'gpt-6.3-astra' { 'GPT-6.3 Astra'; break }
    'gpt-6.2-sol' { 'GPT-6.2 Sol'; break }
    'gpt-6.1-terra' { 'GPT-6.1 Terra'; break }
    'gpt-6-luna' { 'GPT-6 Luna'; break }
    'gpt-5.6-sol' { 'GPT-5.6 Sol'; break }
    'gpt-5.6-terra' { 'GPT-5.6 Terra'; break }
    'gpt-5.6-luna' { 'GPT-5.6 Luna'; break }
    'claude-fable-*' { 'GPT-6.3 Astra'; break }
    'claude-opus-*' { 'GPT-6.3 Astra'; break }
    'claude-sonnet-*' { 'GPT-6.2 Sol'; break }
    'claude-haiku-*' { 'GPT-6 Luna'; break }
    default {
        switch -Wildcard ($displayName) {
            '*Fable*' { 'GPT-6.3 Astra'; break }
            '*Opus*' { 'GPT-6.3 Astra'; break }
            '*Sonnet*' { 'GPT-6.2 Sol'; break }
            '*Haiku*' { 'GPT-6 Luna'; break }
            default { if ($modelId) { $modelId } elseif ($displayName) { $displayName } else { 'Unknown model' } }
        }
    }
}
$selectedModelMode = $env:CLAUDEX_MODEL_MODE
if (-not $selectedModelMode) {
    $loadedSettings = Get-StatuslineSettingsData
    if ($loadedSettings -and $null -ne $loadedSettings.PSObject.Properties['model']) {
        $savedModel = [string] $loadedSettings.model
        # The launcher records the saved model it started with. If that was
        # already opusplan, this session was started on another model and
        # the saved value is stale. A different value means the user picked
        # Astraplan with /model during this session. No record means an
        # older launcher, which keeps the previous behavior.
        $launchSavedModel = [Environment]::GetEnvironmentVariable('CLAUDEX_LAUNCH_SAVED_MODEL', 'Process')
        if ($savedModel -ceq 'opusplan' -and ($null -eq $launchSavedModel -or $launchSavedModel -cne 'opusplan')) { $selectedModelMode = 'solplan' }
    }
}
# The plan route alternates between Astra and Sol. After a mid-session /model
# switch to another model, show that model instead of a stale plan label.
if ($selectedModelMode -eq 'solplan' -and $modelName -in @('GPT-6.3 Astra', 'GPT-6.2 Sol')) { $modelName = 'GPT-6.3 Astraplan' }
$modelName = ConvertTo-TerminalSafeLabel $modelName

$statuslineColumns = 0
foreach ($candidate in @($env:CLAUDEX_STATUSLINE_COLUMNS, $inputColumns, $env:COLUMNS)) {
    $parsedColumns = 0
    if ([int]::TryParse([string] $candidate, [ref] $parsedColumns) -and $parsedColumns -gt 0) {
        $statuslineColumns = $parsedColumns
        break
    }
}
if ($statuslineColumns -le 0) {
    try {
        if ([Console]::WindowWidth -gt 0) { $statuslineColumns = [Console]::WindowWidth }
    } catch { $statuslineColumns = 0 }
}

$separator = [char] 0x00B7
$escape = [char] 27
$brandPlain = 'Claudex'
$brandAnsi = "${escape}[38;5;81mClaudex${escape}[0m"
$modelAnsi = "${escape}[1m$modelName${escape}[0m"
$mandatoryPlain = "$brandPlain $separator $modelName"
$mandatoryAnsi = "$brandAnsi $separator $modelAnsi"
$corePlain = "$mandatoryPlain $separator $effort effort"
$coreAnsi = "$mandatoryAnsi $separator $effort effort"
if ($null -ne $contextPercent) {
    $corePlain += " $separator $contextPercent% context"
    $coreAnsi += " $separator $contextPercent% context"
}
$fullPlain = $corePlain
$fullAnsi = $coreAnsi
if ($usageSummary) {
    $fullPlain += " $separator $usageSummary"
    $fullAnsi += " $separator $usageSummary"
}

$renderedPlain = $fullPlain
$renderedAnsi = $fullAnsi
if ($statuslineColumns -gt 0 -and $renderedPlain.Length -gt $statuslineColumns) {
    $renderedPlain = $corePlain
    $renderedAnsi = $coreAnsi
}
if ($statuslineColumns -gt 0 -and $renderedPlain.Length -gt $statuslineColumns -and $null -ne $contextPercent) {
    $renderedPlain = "$mandatoryPlain $separator $contextPercent% context"
    $renderedAnsi = "$mandatoryAnsi $separator $contextPercent% context"
}
if ($statuslineColumns -gt 0 -and $renderedPlain.Length -gt $statuslineColumns) {
    $renderedPlain = $mandatoryPlain
    $renderedAnsi = $mandatoryAnsi
}
if ($statuslineColumns -gt 0 -and $renderedPlain.Length -gt $statuslineColumns) {
    $prefixPlain = "$brandPlain $separator "
    $availableModel = $statuslineColumns - $prefixPlain.Length
    if ($availableModel -ge 2) {
        $shortenedModel = $modelName.Substring(0, [Math]::Min($modelName.Length, $availableModel - 1)) + [char] 0x2026
        $renderedPlain = $prefixPlain + $shortenedModel
        $renderedAnsi = "$brandAnsi $separator ${escape}[1m$shortenedModel${escape}[0m"
    } else {
        $visibleBrandLength = [Math]::Min($brandPlain.Length, $statuslineColumns)
        $renderedPlain = $brandPlain.Substring(0, $visibleBrandLength)
        $renderedAnsi = "${escape}[38;5;81m$renderedPlain${escape}[0m"
    }
}

Write-Output $renderedAnsi
