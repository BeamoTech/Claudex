$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

# Windows PowerShell 5.1 writes the console input encoding's byte order mark
# into a redirected stdin when a process starts. With a UTF-8 console that mark
# precedes the first JSON-RPC line and codex app-server never answers, so the
# token refresh and the usage fallback start their child without it.

$root = Split-Path -Parent $PSScriptRoot
$node = Get-Command node -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $node) {
    Write-Output 'app-server stdin preamble tests skipped: Node.js is not available'
    return
}
try {
    $originalInputEncoding = [Console]::InputEncoding
    [Console]::InputEncoding = [Text.Encoding]::UTF8
} catch {
    Write-Output 'app-server stdin preamble tests skipped: this host has no console input encoding'
    return
}

$temporary = Join-Path ([IO.Path]::GetTempPath()) ('claudex-stdin-preamble-' + [guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($temporary) | Out-Null
try {
    $dumpScript = Join-Path $temporary 'dump-stdin.js'
    [IO.File]::WriteAllText($dumpScript,
        "let b=[];process.stdin.on('data',d=>b.push(d));process.stdin.on('end',()=>process.stdout.write(Buffer.concat(b).toString('hex')));",
        (New-Object Text.UTF8Encoding($false)))
    foreach ($helper in @('codex-session.ps1', 'usage-limit.ps1')) {
        $tokens = $null
        $errors = $null
        $syntax = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root $helper), [ref] $tokens, [ref] $errors)
        $definition = $syntax.Find({
            param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Start-ProcessWithoutInputPreamble'
        }, $true)
        if (-not $definition) { throw "$helper does not define Start-ProcessWithoutInputPreamble" }
        . ([scriptblock]::Create($definition.Extent.Text))

        $startInfo = New-Object Diagnostics.ProcessStartInfo
        $startInfo.FileName = $node.Source
        $startInfo.Arguments = '"' + $dumpScript + '"'
        $startInfo.UseShellExecute = $false
        $startInfo.CreateNoWindow = $true
        $startInfo.RedirectStandardInput = $true
        $startInfo.RedirectStandardOutput = $true
        $process = New-Object Diagnostics.Process
        $process.StartInfo = $startInfo
        if (-not (Start-ProcessWithoutInputPreamble $process)) { throw "$helper could not start the stdin probe" }
        $process.StandardInput.Write('{"id":1}' + "`n")
        $process.StandardInput.Close()
        $received = $process.StandardOutput.ReadToEnd()
        $process.WaitForExit()
        if ($received -ne '7b226964223a317d0a') {
            throw "$helper sent '$received' to app-server stdin instead of the bare JSON line"
        }
        if ([Console]::InputEncoding.GetPreamble().Length -eq 0) {
            throw "$helper did not restore the caller's console input encoding"
        }
    }
    Write-Output 'app-server stdin preamble tests passed'
} finally {
    try { [Console]::InputEncoding = $originalInputEncoding } catch { }
    Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction SilentlyContinue
}
