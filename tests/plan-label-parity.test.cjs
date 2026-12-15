#!/usr/bin/env node
'use strict';

// Runs the Unix prepare_chatgpt_plan_label and the Windows Set-ChatGptPlanLabel
// against the same usage snapshots and checks both against one table: every
// current Codex plan value gets a label the preload accepts, and only a
// missing or malformed snapshot starts a foreground usage refresh. A readable
// snapshot with an unknown plan must not refresh on every launch. Bash runs on
// Unix (or CLAUDEX_TEST_BASH); Windows PowerShell or pwsh runs wherever one is
// installed.

const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const { chatGptPlanLabel } = require('../preload.cjs');

const root = path.resolve(__dirname, '..');
const unixLauncher = fs.readFileSync(path.join(root, 'claudex'), 'utf8');
const windowsLauncher = fs.readFileSync(path.join(root, 'claudex.ps1'), 'utf8');

const snapshot = (plan) => JSON.stringify({ version: 1, fetched_at: 1, source: 'web', plan_type: plan });

// [description, cache file text or null for none, expected label, expected refreshes]
const cases = [
  ['free', snapshot('free'), 'ChatGPT Free', 0],
  ['free workspace', snapshot('free_workspace'), 'ChatGPT Free', 0],
  ['go', snapshot('go'), 'ChatGPT Go', 0],
  ['plus', snapshot('plus'), 'ChatGPT Plus', 0],
  ['pro', snapshot('pro'), 'ChatGPT Pro', 0],
  ['pro lite', snapshot('prolite'), 'ChatGPT Pro Lite', 0],
  ['pro max', snapshot('promax'), 'ChatGPT Pro Max', 0],
  ['team', snapshot('team'), 'ChatGPT Business', 0],
  ['business', snapshot('business'), 'ChatGPT Business', 0],
  ['self serve business pro lite', snapshot('self_serve_business_prolite'), 'ChatGPT Business', 0],
  ['self serve business usage based', snapshot('self_serve_business_usage_based'), 'ChatGPT Business', 0],
  ['enterprise', snapshot('enterprise'), 'ChatGPT Enterprise', 0],
  ['ent26', snapshot('ent26'), 'ChatGPT Enterprise', 0],
  ['hc', snapshot('hc'), 'ChatGPT Enterprise', 0],
  ['hc consumption', snapshot('hc_consumption'), 'ChatGPT Enterprise', 0],
  ['law', snapshot('law'), 'ChatGPT Enterprise', 0],
  ['finserv', snapshot('finserv'), 'ChatGPT Enterprise', 0],
  ['enterprise cbp automation', snapshot('enterprise_cbp_automation'), 'ChatGPT Enterprise', 0],
  ['enterprise cbp usage based', snapshot('enterprise_cbp_usage_based'), 'ChatGPT Enterprise', 0],
  ['edu', snapshot('edu'), 'ChatGPT Edu', 0],
  ['education', snapshot('education'), 'ChatGPT Edu', 0],
  ['edu plus', snapshot('edu_plus'), 'ChatGPT Edu', 0],
  ['edu pro', snapshot('edu_pro'), 'ChatGPT Edu', 0],
  ['sci', snapshot('sci'), 'ChatGPT Academic', 0],
  ['sci plus', snapshot('sci_plus'), 'ChatGPT Academic', 0],
  ['k12', snapshot('k12'), 'ChatGPT K-12', 0],
  ['teachers', snapshot('teachers'), 'ChatGPT Teachers', 0],
  ['healthcare', snapshot('healthcare'), 'ChatGPT Healthcare', 0],
  ['unknown plan keeps the neutral label', snapshot('quorum'), 'ChatGPT', 0],
  ['guest keeps the neutral label', snapshot('guest'), 'ChatGPT', 0],
  ['null plan keeps the neutral label', snapshot(null), 'ChatGPT', 0],
  ['missing snapshot refreshes once', null, 'ChatGPT Pro', 1],
  ['malformed snapshot refreshes once', '{malformed', 'ChatGPT Pro', 1],
  ['non object snapshot refreshes once', '"pro"', 'ChatGPT Pro', 1],
];

function bashCommand() {
  if (process.env.CLAUDEX_TEST_BASH) return process.env.CLAUDEX_TEST_BASH;
  // On Windows a bare "bash" may resolve to WSL rather than a Bash for this
  // checkout; the Unix suites cover the Bash launcher there.
  if (process.platform === 'win32') return '';
  return 'bash';
}

// A PowerShell 7 parent (test.ps1 under pwsh) exports its own module path,
// which Windows PowerShell 5.1 cannot load; each host finds its own default.
const powerShellEnvironment = Object.fromEntries(
  Object.entries(process.env).filter(([name]) => name.toLowerCase() !== 'psmodulepath'),
);

function powerShellCommand() {
  for (const candidate of process.platform === 'win32' ? ['powershell.exe', 'pwsh'] : ['pwsh']) {
    const probe = spawnSync(candidate, ['-NoLogo', '-NoProfile', '-Command', 'exit 0'], { stdio: 'ignore', env: powerShellEnvironment });
    if (!probe.error && probe.status === 0) return candidate;
  }
  return '';
}

function slice(source, startMarker, endMarker, label) {
  const start = source.indexOf(startMarker);
  const end = source.indexOf(endMarker, start);
  assert.ok(start >= 0 && end > start, `${label} plan label source was found`);
  return source.slice(start, end);
}

const temporary = fs.mkdtempSync(path.join(os.tmpdir(), 'claudex-plan-label-'));
process.on('exit', () => fs.rmSync(temporary, { recursive: true, force: true }));
const refreshedSnapshot = path.join(temporary, 'refreshed.json');
fs.writeFileSync(refreshedSnapshot, snapshot('pro'));

function prepareCase(platform, index, cacheText) {
  const config = path.join(temporary, `${platform}-${index}`);
  fs.mkdirSync(path.join(config, 'usage-cache'), { recursive: true });
  if (cacheText !== null) fs.writeFileSync(path.join(config, 'usage-cache', 'limits.json'), cacheText);
  return config;
}

function readRefreshes(config) {
  const log = path.join(config, 'refresh.log');
  return fs.existsSync(log) ? fs.readFileSync(log, 'utf8').split('\n').filter(Boolean).length : 0;
}

function runBash(command) {
  const labelSource = slice(unixLauncher, 'chatgpt_plan_label_from_cache() {', '# The preload provides', 'Unix');
  const results = [];
  cases.forEach(([, cacheText], index) => {
    const config = prepareCase('bash', index, cacheText);
    const helper = path.join(config, 'usage-limit');
    fs.writeFileSync(helper, `#!/usr/bin/env bash\nprintf '%s\\n' "$*" >> "${path.join(config, 'refresh.log')}"\ncp "${refreshedSnapshot}" "${path.join(config, 'usage-cache', 'limits.json')}"\n`);
    fs.chmodSync(helper, 0o755);
    const script = path.join(config, 'label.sh');
    fs.writeFileSync(script, `set -euo pipefail\nclaudex_config_dir="$1"\nexport CLAUDEX_INTERACTIVE_TUI=1\n${labelSource}\nprepare_chatgpt_plan_label\nprintf '%s' "$CLAUDEX_CHATGPT_PLAN_LABEL"\n`);
    const result = spawnSync(command, [script, config], { encoding: 'utf8' });
    assert.equal(result.status, 0, `Bash plan label ran: ${result.stderr}`);
    results.push({ label: result.stdout, refreshes: readRefreshes(config) });
  });
  return results;
}

function runPowerShell(command) {
  const labelSource = slice(windowsLauncher, 'function Get-ChatGptPlanLabelFromCache {', 'if ($useProxy) {', 'Windows');
  const results = [];
  cases.forEach(([, cacheText], index) => {
    const config = prepareCase('powershell', index, cacheText);
    const log = path.join(config, 'refresh.log').replace(/'/g, "''");
    const target = path.join(config, 'usage-cache', 'limits.json').replace(/'/g, "''");
    const source = refreshedSnapshot.replace(/'/g, "''");
    fs.writeFileSync(path.join(config, 'usage-limit.ps1'), `param([switch] $RefreshCache)\n[IO.File]::AppendAllText('${log}', "refresh\`n")\nCopy-Item -LiteralPath '${source}' -Destination '${target}' -Force\n`);
    const script = path.join(config, 'label.ps1');
    fs.writeFileSync(script, `param([string] $ConfigDirectory)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$configDir = $ConfigDirectory
$env:CLAUDEX_INTERACTIVE_TUI = '1'
function Invoke-WithoutPrivateManagedEnvironment([string[]] $PreserveNames, [scriptblock] $Action) { & $Action }
${labelSource}
Set-ChatGptPlanLabel
[Console]::Out.Write($env:CLAUDEX_CHATGPT_PLAN_LABEL)
`);
    const result = spawnSync(command, ['-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', script, config], {
      encoding: 'utf8', env: powerShellEnvironment,
    });
    assert.equal(result.status, 0, `PowerShell plan label ran: ${result.stderr}`);
    results.push({ label: result.stdout, refreshes: readRefreshes(config) });
  });
  return results;
}

function check(label, actual) {
  assert.equal(actual.length, cases.length, `${label} labeled every case`);
  cases.forEach(([description, , expectedLabel, expectedRefreshes], index) => {
    assert.deepEqual(actual[index], { label: expectedLabel, refreshes: expectedRefreshes }, `${label}: ${description}`);
  });
}

for (const [, , expectedLabel] of cases) {
  assert.equal(chatGptPlanLabel(expectedLabel), expectedLabel, `the preload accepts ${expectedLabel}`);
}

let ran = 0;
const bash = bashCommand();
if (bash) { check('Unix launcher', runBash(bash)); ran += 1; }
const powerShell = powerShellCommand();
if (powerShell) { check(`Windows launcher (${powerShell})`, runPowerShell(powerShell)); ran += 1; }
assert.ok(ran > 0, 'at least one launcher was exercised');
console.log(`plan label parity tests passed (${ran} launcher${ran === 1 ? '' : 's'}, ${cases.length} cases)`);
