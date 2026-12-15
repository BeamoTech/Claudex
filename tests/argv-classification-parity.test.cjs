#!/usr/bin/env node
'use strict';

// Runs the Unix classify_claude_argv and the Windows
// Get-ClaudeArgvClassification on one table of argument vectors and checks
// both against the same expected classification. Each launcher is exercised
// where its shell exists: Bash on Unix (or CLAUDEX_TEST_BASH), and Windows
// PowerShell or pwsh wherever one is installed.

const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const root = path.resolve(__dirname, '..');
const unixLauncher = fs.readFileSync(path.join(root, 'claudex'), 'utf8');
const windowsLauncher = fs.readFileSync(path.join(root, 'claudex.ps1'), 'utf8');

const fields = [
  'MaintenanceCommand', 'FirstPartyRoute', 'AgentOption', 'AgentsOption', 'LifecycleToolsRestricted',
  'PermissionOption', 'EffortOption', 'SettingsOption', 'ModelOption', 'ModelValue',
  'FallbackModelOption', 'FallbackModelValue', 'NoSessionPersistence', 'SafeMode', 'Background', 'Worktree',
  'FirstPartyToken', 'ManagedOnlyOption',
];
const textFields = new Set(['MaintenanceCommand', 'FirstPartyToken', 'ManagedOnlyOption']);
const defaults = Object.fromEntries(fields.map((field) => [field, field.endsWith('Value') || textFields.has(field) ? '' : false]));

// [description, argv, expected fields that differ from the defaults]
const cases = [
  ['plain prompt', ['fix the bug'], {}],
  ['help', ['--help'], { MaintenanceCommand: '--help' }],
  ['help after a flag', ['--verbose', '-h'], { MaintenanceCommand: '-h' }],
  ['subcommand after a global option', ['--verbose', 'doctor'], { MaintenanceCommand: 'doctor' }],
  ['subcommand only as the first positional', ['prompt', 'doctor'], {}],
  ['hosted subcommand', ['remote-control'], { MaintenanceCommand: 'remote-control', FirstPartyRoute: true, FirstPartyToken: 'remote-control' }],
  ['hosted option', ['--rc'], { FirstPartyRoute: true, FirstPartyToken: '--rc' }],
  ['hosted option with an inline value', ['--remote-control=name'], { FirstPartyRoute: true, FirstPartyToken: '--remote-control' }],
  // A managed only Claudex option conflicts with a hosted route in either order.
  ['managed option before a hosted option', ['--sol', '--rc'], { FirstPartyRoute: true, FirstPartyToken: '--rc', ManagedOnlyOption: '--sol' }],
  ['managed option after a hosted option', ['--rc', '--sol'], { FirstPartyRoute: true, FirstPartyToken: '--rc', ManagedOnlyOption: '--sol' }],
  ['managed option after an inline hosted value', ['--rc=abc', '--manual'], { FirstPartyRoute: true, FirstPartyToken: '--rc', ManagedOnlyOption: '--manual' }],
  ['managed option without a hosted route', ['--luna', 'prompt'], { ManagedOnlyOption: '--luna' }],
  ['Chrome option is not managed only', ['--claude-chrome', 'prompt'], {}],
  // Options added in Claude Code 2.1.347 keep later flags inspected.
  ['autocompact value keeps inspection', ['--autocompact', '150000', '--model', 'haiku'], { ModelOption: true, ModelValue: 'haiku' }],
  ['inline autocompact value', ['--autocompact=auto', '--model=haiku'], { ModelOption: true, ModelValue: 'haiku' }],
  ['permission prompts value', ['--permission-prompts', '--model', '--model', 'x'], { ModelOption: true, ModelValue: 'x' }],
  ['system prompt snapshot value', ['--system-prompt-snapshot', 'on', '--effort', 'max'], { EffortOption: true }],
  ['restricted and account switch flags', ['--restricted', '--allow-account-switch', '--model', 'haiku'], { ModelOption: true, ModelValue: 'haiku' }],
  ['cloud session is hosted', ['--cloud'], { FirstPartyRoute: true, FirstPartyToken: '--cloud' }],
  ['cloud description is hosted', ['--cloud', 'fix the bug'], { FirstPartyRoute: true, FirstPartyToken: '--cloud' }],
  ['teleport is hosted', ['--teleport=abc'], { FirstPartyRoute: true, FirstPartyToken: '--teleport' }],
  ['desktop is hosted', ['--desktop'], { FirstPartyRoute: true, FirstPartyToken: '--desktop' }],
  ['cloud environment is hosted', ['--environment', 'env_1'], { FirstPartyRoute: true, FirstPartyToken: '--environment' }],
  ['purge is maintenance', ['purge'], { MaintenanceCommand: 'purge' }],
  ['import is maintenance', ['import'], { MaintenanceCommand: 'import' }],
  ['accept program is maintenance', ['accept-program'], { MaintenanceCommand: 'accept-program' }],
  // Claude Code matches option and subcommand names case sensitively.
  ['uppercase Claudex shortcut is a Claude argument', ['--SOL', '--model', 'x'], {}],
  ['mixed case model option is unknown', ['--Model', 'gpt-6.2-sol'], {}],
  ['uppercase subcommand is a prompt', ['DOCTOR'], {}],
  ['uppercase help is unknown', ['--HELP'], {}],
  ['uppercase short print is unknown', ['-P', 'doctor'], {}],
  ['uppercase hosted option is unknown', ['--RC'], {}],
  // Required values are data even when they look like options.
  ['model value', ['--model', 'gpt-6.2-sol'], { ModelOption: true, ModelValue: 'gpt-6.2-sol' }],
  ['inline model value', ['--model=gpt-6-luna'], { ModelOption: true, ModelValue: 'gpt-6-luna' }],
  ['option shaped prompt value', ['--append-system-prompt', '--model', 'x'], {}],
  ['option shaped agent value', ['--agent', '--permission-mode', 'p'], { AgentOption: true }],
  ['fallback model', ['--fallback-model', 'sonnet,haiku'], { FallbackModelOption: true, FallbackModelValue: 'sonnet,haiku' }],
  ['effort and settings', ['--effort', 'max', '--settings', '{}'], { EffortOption: true, SettingsOption: true }],
  ['inline permission mode', ['--permission-mode=plan'], { PermissionOption: true }],
  ['skip permissions', ['--dangerously-skip-permissions'], { PermissionOption: true }],
  ['agents definition', ['--agents', '{}'], { AgentsOption: true }],
  ['Claudex shortcuts are skipped', ['--sol', '--ultracode', 'doctor'], { MaintenanceCommand: 'doctor', ManagedOnlyOption: '--sol' }],
  // Variadic options consume every following token that does not start with "-".
  ['variadic directories swallow a subcommand name', ['--add-dir', 'a', 'b', 'update'], {}],
  ['variadic stops at the next option', ['--add-dir', 'a', '--model', 'haiku'], { ModelOption: true, ModelValue: 'haiku' }],
  ['variadic tools keep lifecycle tools', ['--tools', 'Read', 'Agent', 'TaskList'], {}],
  ['single tools value lacks lifecycle tools', ['--tools', 'Read'], { LifecycleToolsRestricted: true }],
  ['comma separated lifecycle tools', ['--tools=Agent,TaskList'], {}],
  ['default tools', ['--tools', 'default'], {}],
  ['empty tools', ['--tools', '', '--print'], { LifecycleToolsRestricted: true }],
  ['tool names are case sensitive', ['--tools', 'agent', 'tasklist'], { LifecycleToolsRestricted: true }],
  ['variadic denial reaches a later lifecycle tool', ['--disallowedTools', 'Bash', 'Agent'], { LifecycleToolsRestricted: true }],
  ['unrelated denial', ['--disallowed-tools', 'Bash', 'WebFetch'], {}],
  ['scoped subagent denial keeps lifecycle', ['--disallowedTools', 'Agent(Explore)'], {}],
  ['inline denial', ['--disallowed-tools=TaskList'], { LifecycleToolsRestricted: true }],
  ['allowed tools do not restrict', ['--allowedTools', 'Read'], {}],
  // Optional values.
  ['resume with a value', ['--resume', 'abc', 'doctor'], { MaintenanceCommand: 'doctor' }],
  ['resume without a value', ['--resume', '--model', 'opus'], { ModelOption: true, ModelValue: 'opus' }],
  ['worktree', ['-w', 'feature'], { Worktree: true }],
  ['attached worktree', ['-wfeature'], { Worktree: true }],
  ['inline worktree', ['--worktree=feature'], { Worktree: true }],
  ['debug filter', ['--debug', 'api', 'mcp'], { MaintenanceCommand: 'mcp' }],
  // Flags.
  ['bare mode', ['--bare'], { SafeMode: true }],
  ['background', ['--bg'], { Background: true }],
  ['no session persistence', ['--no-session-persistence'], { NoSessionPersistence: true }],
  ['print flag then subcommand name', ['-p', 'doctor'], { MaintenanceCommand: 'doctor' }],
  // Claude Code 2.1.347 options.
  ['autocompact value', ['--autocompact', '150000', '--model', 'haiku'], { ModelOption: true, ModelValue: 'haiku' }],
  ['inline autocompact value', ['--autocompact=auto', '--model=haiku'], { ModelOption: true, ModelValue: 'haiku' }],
  ['permission prompts value', ['--permission-prompts', '--model', '--model', 'x'], { ModelOption: true, ModelValue: 'x' }],
  ['system prompt snapshot value', ['--system-prompt-snapshot', 'on', '--effort', 'max'], { EffortOption: true }],
  ['restricted and account switch flags', ['--restricted', '--allow-account-switch', '--model', 'haiku'], { ModelOption: true, ModelValue: 'haiku' }],
  ['cloud session', ['--cloud'], { FirstPartyRoute: true, FirstPartyToken: '--cloud' }],
  ['cloud session with a description', ['--cloud', 'fix the bug'], { FirstPartyRoute: true, FirstPartyToken: '--cloud' }],
  ['teleport with an inline value', ['--teleport=abc'], { FirstPartyRoute: true, FirstPartyToken: '--teleport' }],
  ['desktop handoff', ['--desktop'], { FirstPartyRoute: true, FirstPartyToken: '--desktop' }],
  ['cloud environment', ['--environment', 'env_1'], { FirstPartyRoute: true, FirstPartyToken: '--environment' }],
  ['purge subcommand', ['purge'], { MaintenanceCommand: 'purge' }],
  ['import subcommand', ['import'], { MaintenanceCommand: 'import' }],
  ['accept-program subcommand', ['accept-program'], { MaintenanceCommand: 'accept-program' }],
  // An unknown option stops inspection; the delimiter ends it.
  ['unknown option stops inspection', ['--future-flag', '--model', 'x'], {}],
  ['short name is not an inline option', ['-n=name', '--model', 'x'], {}],
  ['delimiter ends inspection', ['--', '--model', 'x', 'doctor'], {}],
];

function bashCommand() {
  if (process.env.CLAUDEX_TEST_BASH) return process.env.CLAUDEX_TEST_BASH;
  // On Windows a bare "bash" may resolve to WSL rather than a Bash for this
  // checkout; the Unix suites cover the Bash classifier there.
  if (process.platform === 'win32') return '';
  return 'bash';
}

function powerShellCommand() {
  for (const candidate of process.platform === 'win32' ? ['powershell.exe', 'pwsh'] : ['pwsh']) {
    const probe = spawnSync(candidate, ['-NoLogo', '-NoProfile', '-Command', 'exit 0'], { stdio: 'ignore' });
    if (!probe.error && probe.status === 0) return candidate;
  }
  return '';
}

function slice(source, startMarker, endMarker, label) {
  const start = source.indexOf(startMarker);
  const end = source.indexOf(endMarker, start);
  assert.ok(start >= 0 && end > start, `${label} classifier source was found`);
  return source.slice(start, end);
}

const temporary = fs.mkdtempSync(path.join(os.tmpdir(), 'claudex-argv-parity-'));
process.on('exit', () => fs.rmSync(temporary, { recursive: true, force: true }));
const casesFile = path.join(temporary, 'cases.json');
fs.writeFileSync(casesFile, JSON.stringify(cases.map(([, argv]) => argv)));

function runBash(command) {
  const classifier = slice(unixLauncher, 'claudex_is_maintenance_command() {', 'strip_managed_bun_preload() {', 'Unix');
  const casesNul = path.join(temporary, 'cases.nul');
  // One record per case: the argument count, then each argument, NUL separated.
  fs.writeFileSync(casesNul, cases.map(([, argv]) => [String(argv.length), ...argv].map((value) => `${value}\0`).join('')).join(''));
  const script = path.join(temporary, 'classify.sh');
  fs.writeFileSync(script, `set -euo pipefail
${classifier}
bool() { if [[ "$1" == 1 ]]; then printf true; else printf false; fi; }
while IFS= read -r -d '' count; do
  argv=()
  while (( count > 0 )); do IFS= read -r -d '' value; argv+=("$value"); count=$((count - 1)); done
  classify_claude_argv \${argv[@]+"\${argv[@]}"}
  printf '%s\\t%s\\t%s\\t%s\\t%s\\t%s\\t%s\\t%s\\t%s\\t%s\\t%s\\t%s\\t%s\\t%s\\t%s\\t%s\\t%s\\t%s\\n' \\
    "$claude_maintenance_command" "$(bool "$claude_first_party_route")" "$(bool "$parsed_agent_option")" \\
    "$(bool "$parsed_agents_option")" "$(bool "$parsed_lifecycle_tools_restricted")" "$(bool "$parsed_permission_option")" \\
    "$(bool "$parsed_effort_option")" "$(bool "$parsed_settings_option")" "$(bool "$parsed_model_option")" \\
    "$parsed_model_value" "$(bool "$parsed_fallback_model_option")" "$parsed_fallback_model_value" \\
    "$(bool "$parsed_no_session_persistence")" "$(bool "$parsed_safe_mode")" "$(bool "$parsed_background")" \\
    "$(bool "$parsed_worktree")" "$claude_first_party_token" "$parsed_claudex_managed_flag"
done < "$1"
`);
  const result = spawnSync(command, [script, casesNul], { encoding: 'utf8' });
  assert.equal(result.status, 0, `Bash classifier ran: ${result.stderr}`);
  return result.stdout.split('\n').filter((line) => line.length > 0).map((line) => {
    const values = line.split('\t');
    return Object.fromEntries(fields.map((field, index) => [field, defaults[field] === false ? values[index] === 'true' : values[index]]));
  });
}

function runPowerShell(command) {
  const classifier = slice(windowsLauncher, '$claudexPrefixOptions = @(', 'function Remove-ProcessEnvironmentVariables', 'Windows');
  const script = path.join(temporary, 'classify.ps1');
  fs.writeFileSync(script, `param([string] $CasesFile)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
${classifier}
$fields = @(${fields.map((field) => `'${field}'`).join(', ')})
$output = New-Object 'System.Collections.Generic.List[object]'
$cases = Get-Content -LiteralPath $CasesFile -Raw -Encoding UTF8 | ConvertFrom-Json
foreach ($case in $cases) {
    $classification = Get-ClaudeArgvClassification ([string[]] @($case | ForEach-Object { [string] $_ }))
    $record = [ordered]@{}
    foreach ($field in $fields) { $record[$field] = $classification[$field] }
    $output.Add([pscustomobject] $record)
}
[Console]::Out.Write((ConvertTo-Json -InputObject $output.ToArray() -Depth 4 -Compress))
`, { encoding: 'utf8' });
  const result = spawnSync(command, ['-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', script, casesFile], {
    encoding: 'utf8', maxBuffer: 16 * 1024 * 1024,
  });
  assert.equal(result.status, 0, `PowerShell classifier ran: ${result.stderr}`);
  return JSON.parse(result.stdout);
}

function check(label, actual) {
  assert.equal(actual.length, cases.length, `${label} classified every case`);
  cases.forEach(([description, argv, expected], index) => {
    assert.deepEqual(actual[index], { ...defaults, ...expected }, `${label}: ${description} (${JSON.stringify(argv)})`);
  });
}

let ran = 0;
const bash = bashCommand();
if (bash) { check('Unix launcher', runBash(bash)); ran += 1; }
const powerShell = powerShellCommand();
if (powerShell) { check(`Windows launcher (${powerShell})`, runPowerShell(powerShell)); ran += 1; }
assert.ok(ran > 0, 'at least one launcher classifier was exercised');
console.log(`argv classification parity tests passed (${ran} launcher${ran === 1 ? '' : 's'}, ${cases.length} cases)`);
