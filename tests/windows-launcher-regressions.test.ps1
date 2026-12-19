$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

# Windows launcher regressions that need real child processes: the folder a
# harness starts in, the exact argv it receives through npm shims and batch
# files, environment restoration after a failed or interrupted launch, and the
# helpers that clean up after Fableplan. Every launch uses a private fake home,
# a fake Claude Code and Codex written in Node.js, and a fake curl, so no real
# account, proxy, or network is involved.

$root = Split-Path -Parent $PSScriptRoot
$launcherPath = Join-Path $root 'claudex.ps1'
$isWindowsHost = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT
if (-not $isWindowsHost) {
    Write-Output 'Windows launcher regression tests skipped: Windows only'
    return
}
$utf8 = New-Object Text.UTF8Encoding($false)

function Assert-LauncherTest([bool] $Condition, [string] $Message) {
    if (-not $Condition) { throw "assertion failed: $Message" }
}

function Get-LauncherAst {
    $tokens = $null
    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($launcherPath, [ref] $tokens, [ref] $errors)
    Assert-LauncherTest ($errors.Count -eq 0) 'claudex.ps1 parses without errors'
    return $ast
}

function Get-LauncherFunctionText([string] $Name) {
    $found = @((Get-LauncherAst).FindAll({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name
    }, $true))
    Assert-LauncherTest ($found.Count -eq 1) "claudex.ps1 defines $Name exactly once"
    return $found[0].Extent.Text
}

function Get-LauncherAssignmentText([string] $VariableName) {
    $found = @((Get-LauncherAst).FindAll({
        param($node)
        $node -is [Management.Automation.Language.AssignmentStatementAst] -and
            $node.Left -is [Management.Automation.Language.VariableExpressionAst] -and
            $node.Left.VariablePath.UserPath -eq $VariableName
    }, $true))
    Assert-LauncherTest ($found.Count -ge 1) "claudex.ps1 assigns `$$VariableName"
    return $found[0].Extent.Text
}

# The test's own CreateProcess quoting, written independently of the launcher.
function ConvertTo-TestCommandLineArgument([string] $Value) {
    if ($Value.Length -eq 0) { return '""' }
    if ($Value -notmatch '[\s"]') { return $Value }
    $result = '"'
    $backslashes = 0
    foreach ($character in $Value.ToCharArray()) {
        if ($character -eq '\') { $backslashes++; continue }
        if ($character -eq '"') { $result += ('\' * ($backslashes * 2 + 1)) + '"' }
        else { $result += ('\' * $backslashes) + $character }
        $backslashes = 0
    }
    return $result + ('\' * ($backslashes * 2)) + '"'
}

$temporary = Join-Path ([IO.Path]::GetTempPath()) ('claudex-windows-launcher-' + [guid]::NewGuid().ToString('N'))
$testHome = Join-Path $temporary 'home'
$configDir = Join-Path $testHome '.config\claudex'
$bin = Join-Path $temporary 'bin'
$startDirectory = Join-Path $temporary 'start'
$workDirectory = Join-Path $temporary 'work dir'
$harnessLog = Join-Path $temporary 'harness.log'
$curlLog = Join-Path $temporary 'curl.log'

$nodeCommand = Get-Command node -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
Assert-LauncherTest ($null -ne $nodeCommand) 'Node.js is required for the Windows launcher regression tests'
$nodeDirectory = Split-Path -Parent ([string] $nodeCommand.Source)
$systemDirectory = [Environment]::GetFolderPath('System')
$windowsPowerShell = Join-Path $systemDirectory 'WindowsPowerShell\v1.0\powershell.exe'
$currentShell = (Get-Process -Id $PID).Path
$shells = New-Object 'System.Collections.Generic.List[string]'
if (Test-Path -LiteralPath $windowsPowerShell -PathType Leaf) { $shells.Add($windowsPowerShell) }
$pwshCommand = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if ($pwshCommand) { $shells.Add([string] $pwshCommand.Source) }
elseif ($shells -notcontains $currentShell) { $shells.Add($currentShell) }

$fakeHarness = @'
'use strict';
const fs = require('fs');
const path = require('path');
const args = process.argv.slice(2);
const name = path.basename(__dirname);
// Node can drop piped output written right before an explicit exit, so
// return from main and let the process end on its own.
function main() {
if (args[0] === '--version') { process.stdout.write('2.1.347 (test)\n'); return; }
if (args[0] === '--help') {
  const probe = process.env.CLAUDEX_PRELOAD_PROBE_FILE;
  if (probe && process.env.FAKE_CLAUDE_IGNORES_PRELOAD !== '1' && String(process.env.BUN_OPTIONS || '').includes('--preload')) {
    fs.writeFileSync(probe, 'preload\n');
  }
  process.stdout.write('--model --agents --append-system-prompt --permission-mode --settings --effort --add-dir --plugin-dir\n');
  return;
}
if (args[0] === 'auto-mode' && args[1] === 'defaults') {
  process.stdout.write(JSON.stringify({ allow: ['a'], environment: ['e'], soft_deny: ['s'], hard_deny: ['h'] }) + '\n');
  return;
}
const names = ['BUN_OPTIONS', 'CLAUDEX_MANAGED_SESSION', 'CLAUDEX_SESSION_MODE', 'CLAUDEX_MODEL_MODE',
  'CLAUDE_CODE_EFFORT_LEVEL', 'CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD', 'CLAUDE_CONFIG_DIR', 'CLAUDEX_LAUNCH_SAVED_MODEL'];
const env = {};
for (const variable of names) env[variable] = process.env[variable] === undefined ? null : process.env[variable];
if (process.env.FAKE_HARNESS_FORK_SESSION) {
  const key = process.cwd().replace(/[^A-Za-z0-9]/g, '-');
  const directory = path.join(process.env.CLAUDE_CONFIG_DIR, 'projects', key);
  fs.mkdirSync(directory, { recursive: true });
  const id = process.env.FAKE_HARNESS_FORK_SESSION;
  fs.writeFileSync(path.join(directory, id + '.jsonl'), JSON.stringify({ sessionId: id, cwd: process.cwd(), isSidechain: false }) + '\n');
}
if (process.env.FAKE_HARNESS_LOG) {
  fs.appendFileSync(process.env.FAKE_HARNESS_LOG, JSON.stringify({ name, args, cwd: process.cwd(), env }) + '\n');
}
const modeIndex = args.indexOf('--permission-mode');
if (modeIndex >= 0 && args[modeIndex + 1] === 'plan' && args.includes('--print')) process.stdout.write('1. Read the code.\n2. Change it.\n');
}
main();
'@

# npm cmd-shim 3 output for a package bin, as npm writes it on Windows.
function New-NpmShim([string] $Name, [string] $Package) {
    $packageDirectory = Join-Path $bin "node_modules\$Package"
    [IO.Directory]::CreateDirectory($packageDirectory) | Out-Null
    [IO.File]::WriteAllText((Join-Path $packageDirectory 'cli.js'), $fakeHarness, $utf8)
    $relative = "node_modules\$($Package.Replace('/', '\'))\cli.js"
    $cmdShim = "@ECHO off`r`nGOTO start`r`n:find_dp0`r`nSET dp0=%~dp0`r`nEXIT /b`r`n:start`r`nSETLOCAL`r`nCALL :find_dp0`r`n`r`nIF EXIST `"%dp0%\node.exe`" (`r`n  SET `"_prog=%dp0%\node.exe`"`r`n) ELSE (`r`n  SET `"_prog=node`"`r`n  SET PATHEXT=%PATHEXT:;.JS;=;%`r`n)`r`n`r`nendLocal & goto #_undefined_# 2>NUL || title %COMSPEC% & `"%_prog%`"  `"%dp0%\$relative`" %*`r`n"
    [IO.File]::WriteAllText((Join-Path $bin "$Name.cmd"), $cmdShim, $utf8)
    # npm's PowerShell shim; PowerShell 5.1 mangles quotes and empty strings
    # when this script passes them to node.
    $ps1Shim = "#!/usr/bin/env pwsh`n`$basedir=Split-Path `$MyInvocation.MyCommand.Definition -Parent`n& `"node`" `"`$basedir/$($relative.Replace('\', '/'))`" `$args`nexit `$LASTEXITCODE`n"
    [IO.File]::WriteAllText((Join-Path $bin "$Name.ps1"), $ps1Shim, $utf8)
}

function Read-HarnessRecords {
    if (-not (Test-Path -LiteralPath $harnessLog -PathType Leaf)) { return @() }
    return @([IO.File]::ReadAllLines($harnessLog, $utf8) | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json })
}

function Get-TestEnvironment {
    $environment = [ordered]@{}
    foreach ($name in @('SystemRoot', 'windir', 'ComSpec', 'PATHEXT', 'TEMP', 'TMP', 'OS', 'PROCESSOR_ARCHITECTURE',
            'NUMBER_OF_PROCESSORS', 'USERNAME', 'USERDOMAIN', 'ProgramFiles', 'ProgramData', 'ProgramW6432', 'CommonProgramFiles')) {
        $value = [Environment]::GetEnvironmentVariable($name, 'Process')
        if ($null -ne $value) { $environment[$name] = $value }
    }
    $shellDirectories = @($shells | ForEach-Object { Split-Path -Parent $_ }) | Select-Object -Unique
    $environment['PATH'] = (@($bin, $nodeDirectory, $systemDirectory, (Split-Path -Parent $systemDirectory)) + $shellDirectories) -join ';'
    $environment['USERPROFILE'] = $testHome
    $environment['HOME'] = $testHome
    $environment['APPDATA'] = Join-Path $testHome 'AppData\Roaming'
    $environment['LOCALAPPDATA'] = Join-Path $testHome 'AppData\Local'
    $environment['CLAUDEX_CONFIG_DIR'] = $configDir
    $environment['CLAUDEX_TEST_MODE'] = '1'
    $environment['CLAUDEX_TEST_SKIP_AUTH_SYNC'] = '1'
    $environment['CLAUDEX_SKIP_AUTH_WATCHER'] = '1'
    $environment['CLAUDEX_SKIP_PROXY_WATCHER'] = '1'
    $environment['CLAUDEX_SKIP_AUTO_UPDATE'] = '1'
    $environment['CLAUDEX_SKILL_BRIDGE'] = 'off'
    $environment['CLAUDEX_USAGE_DISPLAY'] = 'off'
    $environment['CLAUDEX_MOUSE_POINTER'] = 'off'
    $environment['CLAUDEX_CODEX_SESSION_HELPER'] = Join-Path $temporary 'codex-session.ps1'
    $environment['CLAUDEX_CURL_BIN'] = Join-Path $bin 'curl.cmd'
    $environment['FAKE_HARNESS_LOG'] = $harnessLog
    $environment['FAKE_CURL_LOG'] = $curlLog
    return $environment
}

function Invoke-TestProcess([string] $FileName, [string[]] $Arguments, $Environment, [string] $WorkingDirectory) {
    $startInfo = New-Object Diagnostics.ProcessStartInfo
    $startInfo.FileName = $FileName
    $startInfo.Arguments = (@(foreach ($argument in $Arguments) { ConvertTo-TestCommandLineArgument $argument }) -join ' ')
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.StandardOutputEncoding = $utf8
    $startInfo.StandardErrorEncoding = $utf8
    $startInfo.WorkingDirectory = $WorkingDirectory
    $startInfo.EnvironmentVariables.Clear()
    foreach ($name in $Environment.Keys) {
        if ($null -ne $Environment[$name]) { $startInfo.EnvironmentVariables[$name] = [string] $Environment[$name] }
    }
    $process = New-Object Diagnostics.Process
    $process.StartInfo = $startInfo
    try {
        [void] $process.Start()
        $process.StandardInput.Close()
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(180000)) {
            try { $process.Kill() } catch { }
            throw "test process timed out: $FileName $($startInfo.Arguments)"
        }
        $process.WaitForExit()
        return [pscustomobject]@{
            ExitCode = $process.ExitCode
            Output = $stdout.GetAwaiter().GetResult()
            Error = $stderr.GetAwaiter().GetResult()
        }
    } finally { $process.Dispose() }
}

# Run the launcher the way claudex.cmd does: powershell -File with argv.
function Invoke-Launcher([string] $Shell, [string[]] $Arguments, $Environment = $null, [string] $WorkingDirectory = $workDirectory) {
    if ($null -eq $Environment) { $Environment = Get-TestEnvironment }
    if (Test-Path -LiteralPath $harnessLog -PathType Leaf) { Remove-Item -LiteralPath $harnessLog -Force }
    return Invoke-TestProcess $Shell (@('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $launcherPath) + $Arguments) $Environment $WorkingDirectory
}

# Run a PowerShell script in a child shell whose process folder differs from
# its PowerShell location.
function Invoke-LauncherScript([string] $Shell, [string] $Script, $Environment = $null) {
    if ($null -eq $Environment) { $Environment = Get-TestEnvironment }
    if (Test-Path -LiteralPath $harnessLog -PathType Leaf) { Remove-Item -LiteralPath $harnessLog -Force }
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Script))
    return Invoke-TestProcess $Shell @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded) $Environment $startDirectory
}

function Format-Result($Result) {
    return "exit=$($Result.ExitCode) stdout=$($Result.Output) stderr=$($Result.Error)"
}

function Test-ArgvEqual($Actual, [string[]] $Expected) {
    $actualArguments = @($Actual)
    if ($actualArguments.Count -ne $Expected.Count) { return $false }
    for ($index = 0; $index -lt $Expected.Count; $index++) {
        if ([string] $actualArguments[$index] -cne $Expected[$index]) { return $false }
    }
    return $true
}

try {
    foreach ($directory in @($temporary, $testHome, $configDir, $bin, $startDirectory, $workDirectory,
            (Join-Path $testHome 'AppData\Roaming'), (Join-Path $testHome 'AppData\Local'))) {
        [IO.Directory]::CreateDirectory($directory) | Out-Null
    }
    [IO.File]::WriteAllText((Join-Path $temporary 'codex-session.ps1'), "exit 0`n", $utf8)
    [IO.File]::WriteAllText((Join-Path $configDir 'env'), "CLAUDEX_PROXY_TOKEN=launcher-test-token`n", $utf8)
    Copy-Item -LiteralPath (Join-Path $root 'settings.json') -Destination (Join-Path $configDir 'settings.json')
    Copy-Item -LiteralPath (Join-Path $root 'preload.cjs') -Destination (Join-Path $configDir 'preload.cjs')
    [IO.File]::WriteAllText((Join-Path $configDir 'cliproxyapi.yaml'), "port: 8317`n", $utf8)
    New-NpmShim 'claude' '@anthropic-ai/claude-code'
    New-NpmShim 'codex' '@openai/codex'
    # curl.cmd logs the exact text cmd.exe hands it and answers the model list.
    $curlShim = "@echo off`r`n>>`"%FAKE_CURL_LOG%`" echo(%*`r`necho {`"data`":[{`"id`":`"gpt-6.3-astra`"},{`"id`":`"gpt-6.2-sol`"},{`"id`":`"gpt-6.1-terra`"},{`"id`":`"gpt-6-luna`"}]}`r`necho 200`r`n"
    [IO.File]::WriteAllText((Join-Path $bin 'curl.cmd'), $curlShim, $utf8)

    # Arguments PowerShell 5.1 passes to native programs incorrectly.
    $hostileArguments = [string[]] @(
        'he said "hi"', '', '{"key":"value with space"}', "caf$([char]0xE9) $([char]0x65E5)$([char]0x672C)", 'C:\path with space\', 'trailing\', 'a&b|c', '%PATH%'
    )

    foreach ($shell in $shells) {
        $shellName = [IO.Path]::GetFileNameWithoutExtension($shell)

        # Item 2: native Claude and Codex routes reach the npm package with the
        # exact argv on both PowerShell editions.
        foreach ($harness in @('claude', 'codex')) {
            $result = Invoke-Launcher $shell (@($harness) + $hostileArguments)
            $records = @(Read-HarnessRecords)
            Assert-LauncherTest ($result.ExitCode -eq 0 -and $records.Count -eq 1) "$shellName native $harness route runs once; $(Format-Result $result)"
            Assert-LauncherTest (Test-ArgvEqual $records[0].args $hostileArguments) "$shellName native $harness route preserves the exact argv through the npm shim; got $(ConvertTo-Json -InputObject @($records[0].args) -Compress)"
            # Item 1: the harness starts in the caller's folder.
            Assert-LauncherTest ([string] $records[0].cwd -eq $workDirectory) "$shellName native $harness route starts in the caller's folder; got $($records[0].cwd)"
        }

        # Items 1 and 8: a PowerShell location that differs from the process
        # folder, written with a provider qualified path, is still honored.
        $escapedWork = $workDirectory.Replace("'", "''")
        $escapedLauncher = $launcherPath.Replace("'", "''")
        $locationScript = "Set-Location -LiteralPath 'Microsoft.PowerShell.Core\FileSystem::$escapedWork'; & '$escapedLauncher' claude location-test; exit `$LASTEXITCODE"
        $result = Invoke-LauncherScript $shell $locationScript
        $records = @(Read-HarnessRecords)
        Assert-LauncherTest ($result.ExitCode -eq 0 -and $records.Count -eq 1) "$shellName in-shell launch runs once; $(Format-Result $result)"
        Assert-LauncherTest ([string] $records[0].cwd -eq $workDirectory) "$shellName in-shell launch uses the PowerShell location, not the process folder; got $($records[0].cwd)"
    }

    $shell = $shells[0]
    $shellName = [IO.Path]::GetFileNameWithoutExtension($shell)

    # A node.cmd wrapper ahead of node.exe on PATH would run through cmd.exe,
    # which ignores the backslash quoting of an exact argv. The shim then
    # stays on the batch file path, so an embedded quote never lets cmd run
    # the rest of the argument as a command.
    $wrapperDirectory = Join-Path $temporary 'node-wrapper'
    [IO.Directory]::CreateDirectory($wrapperDirectory) | Out-Null
    [IO.File]::WriteAllText((Join-Path $wrapperDirectory 'node.cmd'), "@`"$([string] $nodeCommand.Source)`" %*`r`n", $utf8)
    $injectionMarker = Join-Path $workDirectory 'node-wrapper-injected.txt'
    Remove-Item -LiteralPath $injectionMarker -Force -ErrorAction SilentlyContinue
    $wrapperEnvironment = Get-TestEnvironment
    $wrapperEnvironment['PATH'] = $wrapperDirectory + ';' + $wrapperEnvironment['PATH']
    $result = Invoke-Launcher $shell @('claude', "a`" & echo injected> `"$injectionMarker`" & `"b") $wrapperEnvironment
    Assert-LauncherTest (-not (Test-Path -LiteralPath $injectionMarker)) "$shellName never hands an exact argv to a node.cmd wrapper; $(Format-Result $result)"

    # Managed launch through the npm shim: the JSON agents definition and the
    # multi-line leader guard arrive intact in the caller's folder.
    $result = Invoke-Launcher $shell @('managed-argv-test')
    $records = @(Read-HarnessRecords | Where-Object { @($_.args) -contains 'managed-argv-test' })
    Assert-LauncherTest ($result.ExitCode -eq 0 -and $records.Count -eq 1) "$shellName managed launch runs once; $(Format-Result $result)"
    $managedArguments = @($records[0].args)
    $guardIndex = [array]::IndexOf($managedArguments, '--append-system-prompt')
    $expectedGuard = [IO.File]::ReadAllText((Join-Path $root 'tests\fixtures\leader-guard.txt')).Replace("`r", '').TrimEnd("`n")
    Assert-LauncherTest ($guardIndex -ge 0 -and [string] $managedArguments[$guardIndex + 1] -ceq $expectedGuard) "$shellName managed launch passes the leader guard text exactly through the npm shim; guardIndex=$guardIndex args=$(ConvertTo-Json -InputObject $managedArguments -Compress)"
    $agentsIndex = [array]::IndexOf($managedArguments, '--agents')
    $agentsValid = $false
    if ($agentsIndex -ge 0) { try { $null = [string] $managedArguments[$agentsIndex + 1] | ConvertFrom-Json; $agentsValid = $true } catch { } }
    Assert-LauncherTest $agentsValid "$shellName managed launch passes valid agents JSON through the npm shim"
    Assert-LauncherTest ([string] $records[0].cwd -eq $workDirectory) "$shellName managed launch starts in the caller's folder"

    # Item 5: curl's write-out carries the two characters \n, never a line
    # break, so a curl.cmd wrapper receives the whole command line.
    $curlLines = @([IO.File]::ReadAllLines($curlLog))
    $modelRequest = @($curlLines | Where-Object { $_.Contains('/v1/models') })
    Assert-LauncherTest ($modelRequest.Count -ge 1 -and $modelRequest[0].Contains('\n%{http_code}')) "curl.cmd receives the model list URL and the literal write-out on one line; log=$($curlLines -join ' | ')"

    # A hand-written batch file is run through cmd.exe. Item 5: the leader
    # guard goes through a private file, and an argument with a line break
    # fails clearly instead of losing the arguments after it.
    $batchDirectory = Join-Path $temporary 'batch-bin'
    [IO.Directory]::CreateDirectory($batchDirectory) | Out-Null
    $batchTarget = Join-Path $bin 'node_modules\@anthropic-ai\claude-code\cli.js'
    [IO.File]::WriteAllText((Join-Path $batchDirectory 'claude.cmd'), "@echo off`r`nnode `"$batchTarget`" %*`r`n", $utf8)
    $batchEnvironment = Get-TestEnvironment
    $batchEnvironment['PATH'] = $batchDirectory + ';' + $batchEnvironment['PATH'].Replace($bin + ';', '')
    $result = Invoke-Launcher $shell @('batch-guard-test', 'after "quoted" value', '') $batchEnvironment
    $records = @(Read-HarnessRecords | Where-Object { @($_.args) -contains 'batch-guard-test' })
    Assert-LauncherTest ($result.ExitCode -eq 0 -and $records.Count -eq 1) "batch file managed launch runs once; $(Format-Result $result)"
    $batchArguments = @($records[0].args)
    Assert-LauncherTest ($batchArguments -notcontains '--append-system-prompt') 'batch file launch does not pass the multi-line guard on the command line'
    $guardFileIndex = [array]::IndexOf($batchArguments, '--append-system-prompt-file')
    Assert-LauncherTest ($guardFileIndex -ge 0) 'batch file launch passes the leader guard as a file'
    $guardFile = [string] $batchArguments[$guardFileIndex + 1]
    Assert-LauncherTest ((Test-Path -LiteralPath $guardFile -PathType Leaf) -and
        [IO.File]::ReadAllText($guardFile).Replace("`r", '').TrimEnd("`n") -ceq $expectedGuard) 'the leader guard file holds the exact guard text'
    Assert-LauncherTest ($guardFile.StartsWith((Join-Path $configDir 'run'), [StringComparison]::OrdinalIgnoreCase)) 'the leader guard file lives in the private run folder'
    $last = $batchArguments.Count - 1
    Assert-LauncherTest ([string] $batchArguments[$last - 1] -ceq 'after "quoted" value' -and [string] $batchArguments[$last] -ceq '') "arguments after the guard reach the batch file intact; got $(ConvertTo-Json -InputObject $batchArguments -Compress)"
    $result = Invoke-Launcher $shell @('--safe-mode', "line one`nline two", 'batch-newline-test') $batchEnvironment
    Assert-LauncherTest ($result.ExitCode -ne 0 -and $result.Error.Contains('is a batch file, and cmd.exe ends its command line at a line break')) "a line break argument to a batch file fails clearly; $(Format-Result $result)"
    Assert-LauncherTest (@(Read-HarnessRecords).Count -eq 0) 'a line break argument never starts the batch file'

    # Items 1 and 10d: Fableplan starts the planner and the implementer in the
    # caller's PowerShell location and joins the implementer prompt with LF.
    $fableTask = 'fableplan location test'
    $fableScript = "Set-Location -LiteralPath '$($workDirectory.Replace("'", "''"))'; & '$($launcherPath.Replace("'", "''"))' --fableplan '$fableTask'; exit `$LASTEXITCODE"
    $result = Invoke-LauncherScript $shell $fableScript
    $records = @(Read-HarnessRecords)
    $plannerRecords = @($records | Where-Object { @($_.args) -contains '--print' -and @($_.args) -contains 'plan' })
    $implementerRecords = @($records | Where-Object { @($_.args) -contains '--add-dir' -and [string] @($_.args)[-1] -like "*Task:*" })
    Assert-LauncherTest ($result.ExitCode -eq 0 -and $plannerRecords.Count -eq 1 -and $implementerRecords.Count -eq 1) "Fableplan runs one planner and one implementer; $(Format-Result $result)"
    Assert-LauncherTest ([string] $plannerRecords[0].cwd -eq $workDirectory -and [string] $implementerRecords[0].cwd -eq $workDirectory) "Fableplan children start in the caller's PowerShell location; planner=$($plannerRecords[0].cwd) implementer=$($implementerRecords[0].cwd)"
    $implementerPrompt = [string] @($implementerRecords[0].args)[-1]
    Assert-LauncherTest ($implementerPrompt.EndsWith("`n`nTask:`n$fableTask") -and -not $implementerPrompt.Contains("`r")) "the implementer prompt uses LF, as on Unix; prompt=$implementerPrompt"

    # P3: a managed-only Claudex flag before a first party route exits 2.
    foreach ($case in @(
            @{ Arguments = @('--sol', '--remote-control'); Flag = '--sol'; Route = '--remote-control' },
            @{ Arguments = @('--ultracode', '--rc=session'); Flag = '--ultracode'; Route = '--rc' },
            @{ Arguments = @('--rc', '--sol'); Flag = '--sol'; Route = '--rc' },
            @{ Arguments = @('--luna', 'remote-control'); Flag = '--luna'; Route = 'remote-control' })) {
        $result = Invoke-Launcher $shell ([string[]] $case.Arguments)
        $expected = "claudex: $($case.Flag) applies only to managed GPT sessions; remove it to use $($case.Route)."
        Assert-LauncherTest ($result.ExitCode -eq 2 -and $result.Error.Contains($expected)) "managed-only flag before a first party route exits 2: $expected; $(Format-Result $result)"
        Assert-LauncherTest (@(Read-HarnessRecords).Count -eq 0) "managed-only flag before a first party route starts nothing ($($case.Route))"
    }

    # P4: a launch inside a managed session drops the parent's mode settings;
    # outside one, the caller's values stay.
    $nestedEnvironment = Get-TestEnvironment
    $nestedEnvironment['CLAUDEX_MANAGED_SESSION'] = '1'
    $nestedEnvironment['CLAUDEX_SESSION_MODE'] = 'max'
    $nestedEnvironment['CLAUDEX_MODEL_MODE'] = 'solplan'
    $nestedEnvironment['CLAUDE_CODE_EFFORT_LEVEL'] = 'max'
    $nestedEnvironment['CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD'] = '1'
    $result = Invoke-Launcher $shell @('--safe-mode', 'nested-mode-test') $nestedEnvironment
    $records = @(Read-HarnessRecords | Where-Object { @($_.args) -contains 'nested-mode-test' })
    Assert-LauncherTest ($result.ExitCode -eq 0 -and $records.Count -eq 1) "nested managed launch runs once; $(Format-Result $result)"
    $nestedChild = $records[0].env
    Assert-LauncherTest ($null -eq $nestedChild.CLAUDEX_SESSION_MODE -and $null -eq $nestedChild.CLAUDEX_MODEL_MODE -and
        $null -eq $nestedChild.CLAUDE_CODE_EFFORT_LEVEL -and $null -eq $nestedChild.CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD) "a nested managed launch does not inherit the parent's mode settings; env=$($nestedChild | ConvertTo-Json -Compress)"
    $ownEnvironment = Get-TestEnvironment
    $ownEnvironment['CLAUDE_CODE_EFFORT_LEVEL'] = 'high'
    $ownEnvironment['CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD'] = '1'
    $result = Invoke-Launcher $shell @('--safe-mode', 'own-mode-test') $ownEnvironment
    $records = @(Read-HarnessRecords | Where-Object { @($_.args) -contains 'own-mode-test' })
    Assert-LauncherTest ($result.ExitCode -eq 0 -and $records.Count -eq 1) "top level managed launch runs once; $(Format-Result $result)"
    Assert-LauncherTest ($records[0].env.CLAUDE_CODE_EFFORT_LEVEL -eq 'high' -and $records[0].env.CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD -eq '1') "outside a managed session the caller's settings are kept; env=$($records[0].env | ConvertTo-Json -Compress)"

    # P5: the launcher records the saved model it started with.
    $savedModelSettings = [IO.File]::ReadAllText((Join-Path $configDir 'settings.json')) | ConvertFrom-Json
    $savedModelSettings | Add-Member -NotePropertyName model -NotePropertyValue 'opusplan' -Force
    $savedModelBackup = [IO.File]::ReadAllBytes((Join-Path $configDir 'settings.json'))
    [IO.File]::WriteAllText((Join-Path $configDir 'settings.json'), ($savedModelSettings | ConvertTo-Json -Depth 100), $utf8)
    try {
        $result = Invoke-Launcher $shell @('--safe-mode', 'launch-saved-model-test')
        $records = @(Read-HarnessRecords | Where-Object { @($_.args) -contains 'launch-saved-model-test' })
        Assert-LauncherTest ($result.ExitCode -eq 0 -and $records.Count -eq 1 -and $records[0].env.CLAUDEX_LAUNCH_SAVED_MODEL -ceq 'opusplan') "managed launch exports the saved model it started with; $(Format-Result $result)"
    } finally { [IO.File]::WriteAllBytes((Join-Path $configDir 'settings.json'), $savedModelBackup) }

    # P6: a Claude Code build that ignores the preload keeps the caller's Bun
    # options, drops the managed preload, and says so once per build.
    $preloadEnvironment = Get-TestEnvironment
    $preloadEnvironment['FAKE_CLAUDE_IGNORES_PRELOAD'] = '1'
    $preloadEnvironment['CLAUDEX_TEST_TTY_OUTPUT'] = '1'
    $preloadEnvironment['BUN_OPTIONS'] = '--preload C:/user/preload.cjs'
    $notice = "claudex: this Claude Code build ignores Claudex's terminal preload, so typing /model astraplan and the ChatGPT plan label in the welcome banner are unavailable. Pick GPT-6.3 Astraplan in the /model menu or start with claudex --astraplan."
    $result = Invoke-Launcher $shell @('--safe-mode', 'ignored-preload-test') $preloadEnvironment
    $records = @(Read-HarnessRecords | Where-Object { @($_.args) -contains 'ignored-preload-test' })
    Assert-LauncherTest ($result.ExitCode -eq 0 -and $records.Count -eq 1) "ignored preload launch runs once; $(Format-Result $result)"
    Assert-LauncherTest ([string] $records[0].env.BUN_OPTIONS -ceq '--preload C:/user/preload.cjs') "an ignored managed preload is dropped and the caller's preload kept; BUN=$($records[0].env.BUN_OPTIONS)"
    Assert-LauncherTest ($result.Error.Contains($notice)) "an ignored preload is reported; $(Format-Result $result)"
    $result = Invoke-Launcher $shell @('--safe-mode', 'ignored-preload-again') $preloadEnvironment
    Assert-LauncherTest ($result.ExitCode -eq 0 -and -not $result.Error.Contains('ignores Claudex''s terminal preload')) "the ignored preload notice is shown once per Claude Code build; $(Format-Result $result)"
    Assert-LauncherTest (@(Get-ChildItem -LiteralPath (Join-Path $configDir 'run') -Filter '.preload-probe.*' -Force -ErrorAction SilentlyContinue).Count -eq 0) 'the preload probe file is always removed'
    $preloadEnvironment.Remove('FAKE_CLAUDE_IGNORES_PRELOAD')
    $result = Invoke-Launcher $shell @('--safe-mode', 'honored-preload-test') $preloadEnvironment
    $records = @(Read-HarnessRecords | Where-Object { @($_.args) -contains 'honored-preload-test' })
    Assert-LauncherTest ($records.Count -eq 1 -and ([string] $records[0].env.BUN_OPTIONS).Contains('preload.cjs') -and
        ([string] $records[0].env.BUN_OPTIONS).EndsWith('--preload C:/user/preload.cjs') -and
        ([string] $records[0].env.BUN_OPTIONS).StartsWith('--preload ' + $configDir.Replace('\', '/').Replace(' ', '\ '))) "a build that honors the preload keeps the managed preload first; BUN=$($records[0].env.BUN_OPTIONS)"

    # Item 7: a forked session's footer names the new transcript.
    $sourceSession = '11111111-2222-4333-8444-555555555555'
    $forkSession = '66666666-7777-4888-9999-000000000000'
    $projectDirectory = Join-Path $configDir ('projects\' + [regex]::Replace($workDirectory, '[^A-Za-z0-9]', '-'))
    [IO.Directory]::CreateDirectory($projectDirectory) | Out-Null
    $sourceRecord = @{ sessionId = $sourceSession; cwd = $workDirectory; isSidechain = $false } | ConvertTo-Json -Compress
    [IO.File]::WriteAllText((Join-Path $projectDirectory "$sourceSession.jsonl"), "$sourceRecord`n", $utf8)
    (Get-Item -LiteralPath (Join-Path $projectDirectory "$sourceSession.jsonl")).CreationTimeUtc = [DateTime]::UtcNow.AddHours(-1)
    $forkEnvironment = Get-TestEnvironment
    $forkEnvironment['CLAUDEX_TEST_TTY_OUTPUT'] = '1'
    $forkEnvironment['FAKE_HARNESS_FORK_SESSION'] = $forkSession
    $forkCapture = Join-Path $temporary 'fork-footer.txt'
    $forkEnvironment['CLAUDEX_TEST_RESUME_CAPTURE_FILE'] = $forkCapture
    $result = Invoke-Launcher $shell @('--resume', $sourceSession, '--fork-session') $forkEnvironment
    Assert-LauncherTest ($result.ExitCode -eq 0 -and (Test-Path -LiteralPath $forkCapture -PathType Leaf)) "a forked session prints a resume footer; $(Format-Result $result)"
    $forkFooter = [IO.File]::ReadAllText($forkCapture)
    Assert-LauncherTest ($forkFooter -ceq "`nResume this session with Claudex:`nclaudex --resume $forkSession`n") "the fork footer names the new transcript, in the Unix wording; footer=$forkFooter"

    # Item 4: a launch that fails or is stopped after preparing its session
    # restores the caller's environment exactly.
    $restoreScript = @'
param([string] $Launcher, [string] $Mode, [string] $ReadyFile)
function Get-Snapshot { (Get-ChildItem Env: | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join "`n" }
$env:CLAUDEX_TEST_LAUNCH_INTERRUPT = $Mode
$env:CLAUDEX_TEST_LAUNCH_INTERRUPT_READY_FILE = $ReadyFile
$env:BUN_OPTIONS = '--preload C:/user/preload.cjs'
$env:CLAUDE_CODE_EFFORT_LEVEL = 'medium'
$before = Get-Snapshot
if ($Mode -eq 'throw') {
    try { & $Launcher '--safe-mode' 'restore-test' } catch { Write-Output "THROWN=$($_.Exception.Message)" }
} else {
    $runspace = [runspacefactory]::CreateRunspace()
    $runspace.Open()
    $pipeline = [powershell]::Create()
    $pipeline.Runspace = $runspace
    [void] $pipeline.AddScript('param($Launcher) & $Launcher ''--safe-mode'' ''restore-test''').AddArgument($Launcher)
    # Share this process environment: a runspace sees the same variables.
    $handle = $pipeline.BeginInvoke()
    $deadline = [DateTime]::UtcNow.AddSeconds(120)
    while (-not (Test-Path -LiteralPath $ReadyFile) -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 50 }
    if (-not (Test-Path -LiteralPath $ReadyFile)) { Write-Output 'NOT-READY'; exit 3 }
    Write-Output "DURING-MANAGED=$env:CLAUDEX_MANAGED_SESSION"
    $pipeline.Stop()
    try { [void] $pipeline.EndInvoke($handle) } catch { }
    $pipeline.Dispose()
    $runspace.Dispose()
}
$after = Get-Snapshot
if ($before -ceq $after) { Write-Output 'RESTORED' } else {
    $beforeLines = $before -split "`n"; $afterLines = $after -split "`n"
    Write-Output ('DIFF: ' + ((Compare-Object $beforeLines $afterLines | ForEach-Object { "$($_.SideIndicator) $($_.InputObject)" }) -join ' ; '))
}
'@
    $restoreScriptPath = Join-Path $temporary 'restore-environment.ps1'
    [IO.File]::WriteAllText($restoreScriptPath, $restoreScript, $utf8)
    foreach ($mode in @('throw', 'wait')) {
        $readyFile = Join-Path $temporary "interrupt-ready-$mode"
        $result = Invoke-TestProcess $shell @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $restoreScriptPath, $launcherPath, $mode, $readyFile) (Get-TestEnvironment) $workDirectory
        Assert-LauncherTest ($result.Output.Contains('RESTORED')) "a $mode interruption restores the caller's environment; $(Format-Result $result)"
        if ($mode -eq 'throw') {
            Assert-LauncherTest ($result.Output.Contains('THROWN=claudex test: forced launch failure')) "the launch failed after preparing its session; $(Format-Result $result)"
        }
        if ($mode -eq 'wait') {
            Assert-LauncherTest ($result.Output.Contains('DURING-MANAGED=1')) "the interrupted launch had prepared a managed session; $(Format-Result $result)"
        }
    }

    # Item 10a: CLAUDEX_SETTINGS_FILE from the private env file is honored.
    $customSettings = Join-Path $temporary 'custom settings.json'
    Copy-Item -LiteralPath (Join-Path $root 'settings.json') -Destination $customSettings
    $envBackup = [IO.File]::ReadAllBytes((Join-Path $configDir 'env'))
    try {
        [IO.File]::AppendAllText((Join-Path $configDir 'env'), "CLAUDEX_SETTINGS_FILE=$customSettings`n", $utf8)
        $result = Invoke-Launcher $shell @('settings-file-test')
        $records = @(Read-HarnessRecords | Where-Object { @($_.args) -contains 'settings-file-test' })
        $settingsIndex = if ($records.Count -eq 1) { [array]::IndexOf(@($records[0].args), '--settings') } else { -1 }
        Assert-LauncherTest ($settingsIndex -ge 0 -and [string] @($records[0].args)[$settingsIndex + 1] -eq $customSettings) "CLAUDEX_SETTINGS_FILE in the env file selects the settings file; $(Format-Result $result)"
    } finally { [IO.File]::WriteAllBytes((Join-Path $configDir 'env'), $envBackup) }

    # Item 10b: an invalid CLAUDEX_ALLOW_REMOTE_PROXY is a usage error.
    $remoteEnvironment = Get-TestEnvironment
    $remoteEnvironment['CLAUDEX_ALLOW_REMOTE_PROXY'] = 'yes'
    $result = Invoke-Launcher $shell @('--safe-mode', 'remote-proxy-test') $remoteEnvironment
    Assert-LauncherTest ($result.ExitCode -eq 2 -and $result.Error.Contains('CLAUDEX_ALLOW_REMOTE_PROXY must be 0 or 1.')) "an invalid CLAUDEX_ALLOW_REMOTE_PROXY exits 2; $(Format-Result $result)"

    # Item 6: the model cache keeps keys PowerShell cannot read, never replaces
    # content that is not a JSON object, and rewrites only stale content.
    $cacheConfig = Join-Path $temporary 'cache-config'
    [IO.Directory]::CreateDirectory($cacheConfig) | Out-Null
    $cacheDefinitions = @(
        'param($ConfigDirectory)',
        '$configDir = $ConfigDirectory',
        '$utf8 = New-Object Text.UTF8Encoding($false)',
        '$stateFile = Join-Path $configDir ''.claude.json''',
        'function Acquire-OwnedLock { ''nonce'' }',
        'function Release-OwnedLock { }',
        (Get-LauncherAssignmentText 'managedModels'),
        (Get-LauncherAssignmentText 'retiredManagedModelIds'),
        (Get-LauncherAssignmentText 'modelCacheNodeScript'),
        (Get-LauncherFunctionText 'ConvertTo-WindowsCommandLineArgument'),
        (Get-LauncherFunctionText 'Join-WindowsCommandLine'),
        (Get-LauncherFunctionText 'Invoke-CapturedProcess'),
        (Get-LauncherFunctionText 'Test-ModelCacheFresh'),
        (Get-LauncherFunctionText 'Write-ModelCacheWarning'),
        (Get-LauncherFunctionText 'Update-ModelCache'),
        'Export-ModuleMember -Function Update-ModelCache'
    ) -join "`n"
    $cacheModule = New-Module -Name ('ClaudexModelCacheTest' + [guid]::NewGuid().ToString('N')) -ScriptBlock ([scriptblock]::Create($cacheDefinitions)) -ArgumentList $cacheConfig
    $stateFile = Join-Path $cacheConfig '.claude.json'
    [IO.File]::WriteAllText($stateFile, '{"oauthAccount":{"id":"x"},"Projects":{"a":1},"projects":{"b":2},"numStartups":3}', $utf8)
    & $cacheModule { Update-ModelCache } 2>$null
    $updatedState = [IO.File]::ReadAllText($stateFile)
    $parsedState = & node -e "const s=JSON.parse(require('fs').readFileSync(process.argv[1],'utf8'));process.stdout.write(JSON.stringify({upper:s.Projects,lower:s.projects,n:s.numStartups,c:s.additionalModelOptionsCache.map(e=>e.value)}))" $stateFile | ConvertFrom-Json
    Assert-LauncherTest ($parsedState.upper.a -eq 1 -and $parsedState.lower.b -eq 2 -and $parsedState.n -eq 3) "keys that differ only by case are kept; state=$updatedState"
    Assert-LauncherTest (@($parsedState.c) -contains 'opusplan' -and @($parsedState.c) -contains 'gpt-6-luna') 'stale model names are refreshed'
    $freshTime = [DateTime]::UtcNow.AddMinutes(-10)
    [IO.File]::SetLastWriteTimeUtc($stateFile, $freshTime)
    & $cacheModule { Update-ModelCache } 2>$null
    Assert-LauncherTest ([IO.File]::ReadAllText($stateFile) -ceq $updatedState -and [IO.File]::GetLastWriteTimeUtc($stateFile) -eq $freshTime) 'fresh model names are not rewritten'
    $unparseable = '{"truncated": '
    [IO.File]::WriteAllText($stateFile, $unparseable, $utf8)
    $warningFile = Join-Path $temporary 'cache-warning.txt'
    $previousError = [Console]::Error
    $capturedError = New-Object IO.StringWriter
    [Console]::SetError($capturedError)
    try { & $cacheModule { Update-ModelCache } } finally { [Console]::SetError($previousError) }
    Assert-LauncherTest ([IO.File]::ReadAllText($stateFile) -ceq $unparseable) 'content that is not a JSON object is left unchanged'
    Assert-LauncherTest ($capturedError.ToString().Contains('is not a JSON object') -and $capturedError.ToString().Contains('left unchanged')) "unreadable model cache content is reported; stderr=$capturedError"

    # Item 11: Fableplan cleanup never asks for confirmation, even in a
    # runspace without a host, and keeps anything left in the workspace.
    $cleanupFunction = Get-LauncherFunctionText 'Remove-FableplanWorkspace'
    foreach ($keepExtra in @($false, $true)) {
        $workspace = Join-Path $temporary ('fableplan-' + [guid]::NewGuid().ToString('N'))
        [IO.Directory]::CreateDirectory($workspace) | Out-Null
        $planFile = Join-Path $workspace 'plan.txt'
        [IO.File]::WriteAllText($planFile, 'plan', $utf8)
        if ($keepExtra) { [IO.File]::WriteAllText((Join-Path $workspace 'left-behind.txt'), 'x', $utf8) }
        $hostless = [powershell]::Create()
        try {
            [void] $hostless.AddScript($cleanupFunction + "`nRemove-FableplanWorkspace `$args[0] `$args[1]").AddArgument($planFile).AddArgument($workspace)
            [void] $hostless.Invoke()
            Assert-LauncherTest ($hostless.Streams.Error.Count -eq 0) "Fableplan cleanup writes no errors in a hostless runspace; errors=$($hostless.Streams.Error)"
        } finally { $hostless.Dispose() }
        Assert-LauncherTest (-not (Test-Path -LiteralPath $planFile)) 'Fableplan cleanup removes the plan file'
        Assert-LauncherTest ((Test-Path -LiteralPath $workspace) -eq $keepExtra) "Fableplan cleanup removes only an empty workspace (extra=$keepExtra)"
    }

    # Item 12: stopping the planner stops the processes it started.
    $treeDefinitions = (Get-LauncherFunctionText 'Stop-ProcessTree') + "`nExport-ModuleMember -Function Stop-ProcessTree"
    $treeModule = New-Module -Name ('ClaudexProcessTreeTest' + [guid]::NewGuid().ToString('N')) -ScriptBlock ([scriptblock]::Create($treeDefinitions))
    $grandchildFile = Join-Path $temporary 'grandchild.pid'
    $parentScript = "`$child = Start-Process -FilePath '$($nodeCommand.Source.Replace("'", "''"))' -ArgumentList '-e','setInterval(()=>{},1000)' -PassThru -WindowStyle Hidden; [IO.File]::WriteAllText('$($grandchildFile.Replace("'", "''"))', [string] `$child.Id); while (`$true) { Start-Sleep -Milliseconds 200 }"
    $encodedParent = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($parentScript))
    $planner = Start-Process -FilePath $shell -ArgumentList @('-NoLogo', '-NoProfile', '-EncodedCommand', $encodedParent) -PassThru -WindowStyle Hidden
    try {
        $deadline = [DateTime]::UtcNow.AddSeconds(60)
        while (-not (Test-Path -LiteralPath $grandchildFile) -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 100 }
        Assert-LauncherTest (Test-Path -LiteralPath $grandchildFile) 'the fake planner started its own child'
        $grandchild = Get-Process -Id ([int] [IO.File]::ReadAllText($grandchildFile)) -ErrorAction Stop
        & $treeModule { param($Process) Stop-ProcessTree $Process } $planner
        Assert-LauncherTest ($planner.WaitForExit(15000)) 'the planner is stopped'
        Assert-LauncherTest ($grandchild.WaitForExit(15000)) 'the process the planner started is stopped with it'
    } finally {
        try { if (-not $planner.HasExited) { $planner.Kill() } } catch { }
        if (Test-Path -LiteralPath $grandchildFile) {
            try { Stop-Process -Id ([int] [IO.File]::ReadAllText($grandchildFile)) -Force -ErrorAction SilentlyContinue } catch { }
        }
    }

    # Item 9: the installer explains a policy that blocks claudex.ps1.
    $installTokens = $null
    $installErrors = $null
    $installAst = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'install.ps1'), [ref] $installTokens, [ref] $installErrors)
    Assert-LauncherTest ($installErrors.Count -eq 0) 'install.ps1 parses without errors'
    $noticeFunction = @($installAst.FindAll({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-ClaudexScriptPolicyNotice'
    }, $true))
    Assert-LauncherTest ($noticeFunction.Count -eq 1) 'install.ps1 defines Get-ClaudexScriptPolicyNotice once'
    $noticeModule = New-Module -Name ('ClaudexPolicyNoticeTest' + [guid]::NewGuid().ToString('N')) -ScriptBlock ([scriptblock]::Create($noticeFunction[0].Extent.Text + "`nExport-ModuleMember -Function Get-ClaudexScriptPolicyNotice"))
    function New-PolicyList([hashtable] $Policies) {
        return @(foreach ($scope in @('MachinePolicy', 'UserPolicy', 'Process', 'CurrentUser', 'LocalMachine')) {
            [pscustomobject]@{ Scope = $scope; ExecutionPolicy = $(if ($Policies.ContainsKey($scope)) { $Policies[$scope] } else { 'Undefined' }) }
        })
    }
    $policyCases = @(
        @{ Name = 'undefined on a Windows PowerShell client'; Policies = @{}; Edition = 'Desktop'; Server = $false; Expect = 'user' },
        @{ Name = 'process Bypass is ignored'; Policies = @{ Process = 'Bypass' }; Edition = 'Desktop'; Server = $false; Expect = 'user' },
        @{ Name = 'undefined on PowerShell 7'; Policies = @{}; Edition = 'Core'; Server = $false; Expect = '' },
        @{ Name = 'undefined on Windows Server'; Policies = @{}; Edition = 'Desktop'; Server = $true; Expect = '' },
        @{ Name = 'CurrentUser RemoteSigned'; Policies = @{ CurrentUser = 'RemoteSigned'; LocalMachine = 'Restricted' }; Edition = 'Desktop'; Server = $false; Expect = '' },
        @{ Name = 'LocalMachine AllSigned'; Policies = @{ LocalMachine = 'AllSigned' }; Edition = 'Core'; Server = $false; Expect = 'user' },
        @{ Name = 'Group Policy Restricted'; Policies = @{ MachinePolicy = 'Restricted'; CurrentUser = 'RemoteSigned' }; Edition = 'Desktop'; Server = $false; Expect = 'policy' }
    )
    foreach ($case in $policyCases) {
        $notice = & $noticeModule { param($List, $Edition, $Server) Get-ClaudexScriptPolicyNotice $List $Edition $Server } (New-PolicyList $case.Policies) $case.Edition $case.Server
        if ($case.Expect -eq '') {
            Assert-LauncherTest ([string]::IsNullOrEmpty($notice)) "no execution policy notice when scripts run ($($case.Name)); got $notice"
        } else {
            Assert-LauncherTest ($notice.Contains('claudex.cmd')) "the execution policy notice names claudex.cmd ($($case.Name)); got $notice"
            $namesCommand = $notice.Contains('Set-ExecutionPolicy -Scope CurrentUser RemoteSigned')
            Assert-LauncherTest ($namesCommand -eq ($case.Expect -eq 'user')) "the execution policy notice offers the per user change only when it can take effect ($($case.Name)); got $notice"
        }
    }
    $null = & $noticeModule { param($List) Get-ClaudexScriptPolicyNotice $List 'Desktop' $false } @(Get-ExecutionPolicy -List)

    # Capability & auto-mode caching (active outside CLAUDEX_TEST_MODE=1):
    # warm launches reuse cached capabilities/auto-mode rules without spawning
    # `claude --help` or `claude auto-mode defaults`, editing settings.json
    # invalidates the auto-mode stamp, and --doctor always probes fresh.
    $cacheLog = Join-Path $temporary 'cache-probe.log'
    $cacheBin = Join-Path $temporary 'cache-bin'
    $cacheConfig = Join-Path $temporary 'cache-config'
    [IO.Directory]::CreateDirectory($cacheBin) | Out-Null
    [IO.Directory]::CreateDirectory($cacheConfig) | Out-Null
    [IO.File]::WriteAllText((Join-Path $cacheConfig 'env'), "CLAUDEX_PROXY_TOKEN=cache-token`n", $utf8)
    Copy-Item -LiteralPath (Join-Path $root 'settings.json') -Destination (Join-Path $cacheConfig 'settings.json')
    Copy-Item -LiteralPath (Join-Path $root 'preload.cjs') -Destination (Join-Path $cacheConfig 'preload.cjs')
    $cacheClaudeJs = Join-Path $cacheBin 'claude-cache.js'
    [IO.File]::WriteAllText($cacheClaudeJs, @'
const fs = require('fs');
const args = process.argv.slice(2);
if (process.env.CACHE_PROBE_LOG) fs.appendFileSync(process.env.CACHE_PROBE_LOG, args.join(' ') + '\n');
if (args[0] === '--version') { process.stdout.write('2.1.350 (test)\n'); return; }
if (args[0] === '--help') {
  const probe = process.env.CLAUDEX_PRELOAD_PROBE_FILE;
  if (probe && String(process.env.BUN_OPTIONS || '').includes('--preload')) fs.writeFileSync(probe, 'ok\n');
  process.stdout.write('--model --agents --append-system-prompt --permission-mode --settings --effort --add-dir --plugin-dir\n');
  return;
}
if (args[0] === 'auto-mode' && args[1] === 'defaults') {
  process.stdout.write(JSON.stringify({ allow: ['a'], environment: ['e'], soft_deny: ['s'], hard_deny: ['h'] }) + '\n');
  return;
}
'@, $utf8)
    [IO.File]::WriteAllText((Join-Path $cacheBin 'claude.cmd'), "@`"$([string] $nodeCommand.Source)`" `"$cacheClaudeJs`" %*`r`n", $utf8)
    $cacheCodexHelper = Join-Path $temporary 'cache-codex-session.ps1'
    [IO.File]::WriteAllText($cacheCodexHelper, "Write-Output 'Codex: authenticated'; exit 0`n", $utf8)
    $cacheEnv = Get-TestEnvironment
    $cacheEnv['CLAUDEX_CONFIG_DIR'] = $cacheConfig
    $cacheEnv['CLAUDEX_TEST_MODE'] = '0'
    $cacheEnv['CLAUDEX_CODEX_SESSION_HELPER'] = $cacheCodexHelper
    $cacheEnv['CACHE_PROBE_LOG'] = $cacheLog
    $cacheEnv['PATH'] = "$cacheBin;$($cacheEnv['PATH'])"
    $c1 = Invoke-Launcher $shell @('--sol', 'cold-run') $cacheEnv
    Assert-LauncherTest ($c1.ExitCode -eq 0) "cold cached launch succeeded; $(Format-Result $c1)"
    $log1 = @([IO.File]::ReadAllLines($cacheLog))
    Assert-LauncherTest (@($log1 | Where-Object { $_ -eq '--help' }).Count -eq 1) "cold launch invoked --help once; got $($log1 -join ' | ')"
    Assert-LauncherTest (@($log1 | Where-Object { $_ -eq 'auto-mode defaults' }).Count -eq 1) "cold launch invoked auto-mode defaults once; got $($log1 -join ' | ')"
    [IO.File]::WriteAllText($cacheLog, '', $utf8)
    $c2 = Invoke-Launcher $shell @('--sol', 'warm-run') $cacheEnv
    Assert-LauncherTest ($c2.ExitCode -eq 0) "warm cached launch succeeded; $(Format-Result $c2)"
    $log2 = @([IO.File]::ReadAllLines($cacheLog) | Where-Object { $_ })
    Assert-LauncherTest (@($log2 | Where-Object { $_ -eq '--help' }).Count -eq 0) "warm launch skipped --help; got $($log2 -join ' | ')"
    Assert-LauncherTest (@($log2 | Where-Object { $_ -eq 'auto-mode defaults' }).Count -eq 0) "warm launch skipped auto-mode defaults; got $($log2 -join ' | ')"
    # Mutating settings.json invalidates the auto-mode cache without invalidating capabilities.
    [IO.File]::AppendAllText((Join-Path $cacheConfig 'settings.json'), "`n", $utf8)
    [IO.File]::WriteAllText($cacheLog, '', $utf8)
    $c3 = Invoke-Launcher $shell @('--sol', 'settings-edited') $cacheEnv
    Assert-LauncherTest ($c3.ExitCode -eq 0) "post-edit launch succeeded; $(Format-Result $c3)"
    $log3 = @([IO.File]::ReadAllLines($cacheLog) | Where-Object { $_ })
    Assert-LauncherTest (@($log3 | Where-Object { $_ -eq '--help' }).Count -eq 0) "settings edit kept capability cache; got $($log3 -join ' | ')"
    Assert-LauncherTest (@($log3 | Where-Object { $_ -eq 'auto-mode defaults' }).Count -eq 1) "settings edit invalidated auto-mode cache; got $($log3 -join ' | ')"
    # --doctor always bypasses both caches.
    [IO.File]::WriteAllText($cacheLog, '', $utf8)
    $c4 = Invoke-Launcher $shell @('--doctor') $cacheEnv
    Assert-LauncherTest ($c4.ExitCode -eq 0) "doctor bypass launch succeeded; $(Format-Result $c4)"
    $log4 = @([IO.File]::ReadAllLines($cacheLog) | Where-Object { $_ })
    Assert-LauncherTest (@($log4 | Where-Object { $_ -eq '--help' }).Count -eq 1) "doctor bypassed capability cache; got $($log4 -join ' | ')"
    Assert-LauncherTest (@($log4 | Where-Object { $_ -eq 'auto-mode defaults' }).Count -eq 1) "doctor bypassed auto-mode cache; got $($log4 -join ' | ')"

    Write-Output 'Windows launcher regression tests passed'
} finally {
    if ($env:CLAUDEX_KEEP_TEST_TEMP -eq '1') { [Console]::Error.WriteLine("kept test folder: $temporary") }
    else { Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction SilentlyContinue }
}
