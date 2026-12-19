'use strict';

const assert = require('assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const childProcess = require('child_process');
const crypto = require('crypto');

const root = path.resolve(__dirname, '..');
const helper = path.join(root, 'skill-bridge.cjs');
const temporary = fs.mkdtempSync(path.join(os.tmpdir(), 'claudex-skill-bridge-'));

function write(file, contents) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, contents);
}

function skill(directory, name, body = 'Follow this skill.') {
  write(path.join(directory, 'SKILL.md'), `---\nname: ${name}\ndescription: ${name} test skill\n---\n\n${body}\n`);
}

function digest(file) {
  return crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex');
}

function isWithinForTest(candidate, parent) {
  const relative = path.relative(path.resolve(parent), path.resolve(candidate));
  return relative === '' || (!relative.startsWith(`..${path.sep}`) && relative !== '..' && !path.isAbsolute(relative));
}

function invoke(command, environment, cwd, extraArguments = []) {
  const result = childProcess.spawnSync(process.execPath, [helper, command, '--project', cwd, ...extraArguments], {
    encoding: 'utf8', env: { ...process.env, ...environment }, maxBuffer: 16 * 1024 * 1024,
  });
  assert.strictEqual(result.status, 0, result.stderr || result.stdout);
  return command === 'sync' ? JSON.parse(result.stdout) : result.stdout;
}

try {
  const home = path.join(temporary, 'home with spaces');
  const config = path.join(home, '.config', 'claudex');
  const claudeHome = path.join(home, '.claude');
  const codexHome = path.join(home, '.codex');
  const repo = path.join(temporary, 'repo');
  const project = path.join(repo, 'packages', 'web');
  fs.mkdirSync(path.join(repo, '.git'), { recursive: true });
  fs.mkdirSync(project, { recursive: true });

  write(path.join(codexHome, 'AGENTS.md'), 'SHADOWED_GLOBAL_INSTRUCTIONS\n');
  write(path.join(codexHome, 'AGENTS.override.md'), 'GLOBAL_OVERRIDE_INSTRUCTIONS\n');
  write(path.join(repo, 'AGENTS.md'), 'SHADOWED_ROOT_INSTRUCTIONS\n');
  write(path.join(repo, 'AGENTS.override.md'), 'ROOT_OVERRIDE_INSTRUCTIONS\n');
  write(path.join(repo, 'packages', 'AGENTS.md'), 'PACKAGE_INSTRUCTIONS\n');
  write(path.join(project, 'AGENTS.override.md'), '   \n');
  write(path.join(project, 'AGENTS.md'), 'PROJECT_FALLBACK_INSTRUCTIONS\n');
  const originalInstructionHash = digest(path.join(codexHome, 'AGENTS.override.md'));

  const claudeAlpha = path.join(claudeHome, 'skills', 'alpha');
  skill(claudeAlpha, 'alpha', 'Use the bundled asset.');
  write(path.join(claudeAlpha, 'assets', 'sample.txt'), 'alpha asset\n');
  write(path.join(claudeAlpha, 'SKILL.md'), '---\nname: alpha\ndescription: Claude alpha\nmodel: claude-sonnet-9-9\n---\n\nUse assets/sample.txt.\n');
  const originalAlphaHash = digest(path.join(claudeAlpha, 'SKILL.md'));
  write(path.join(claudeHome, 'commands', 'old-command.md'), '---\ndescription: Legacy Claude command\n---\n\nRun the legacy workflow.\n');
  const backendDeploy = path.join(claudeHome, 'commands', 'backend', 'deploy.md');
  const frontendDeploy = path.join(claudeHome, 'commands', 'frontend', 'deploy.md');
  write(backendDeploy, '---\ndescription: Backend deploy command\n---\n\nBACKEND_DEPLOY_BODY\n');
  write(frontendDeploy, '---\ndescription: Frontend deploy command\n---\n\nFRONTEND_DEPLOY_BODY\n');

  const codexAlpha = path.join(home, '.agents', 'skills', 'alpha');
  skill(codexAlpha, 'alpha', 'Codex alpha instructions.');
  write(path.join(codexAlpha, 'agents', 'openai.yaml'), 'policy:\n  allow_implicit_invocation: false\n');
  write(path.join(codexAlpha, 'scripts', 'run.sh'), '#!/bin/sh\nexit 0\n');
  fs.chmodSync(path.join(codexAlpha, 'scripts', 'run.sh'), 0o755);
  skill(path.join(home, '.agents', 'skills', 'large-one'), 'large-one', `ONE_MARKER\n${'a'.repeat(50000)}`);
  skill(path.join(home, '.agents', 'skills', 'large-two'), 'large-two', `TWO_MARKER\n${'b'.repeat(50000)}`);
  skill(path.join(home, '.agents', 'skills', 'large-three'), 'large-three', `THREE_MARKER\n${'c'.repeat(50000)}`);
  skill(path.join(home, '.agents', 'skills', 'large-unicode'), 'large-unicode', `UNICODE_MARKER\n${'界'.repeat(50000)}`);
  skill(path.join(home, '.agents', 'skills', 'disabled'), 'disabled');
  write(path.join(codexHome, 'config.toml'), `[[skills.config]]\npath = ${JSON.stringify(path.join(home, '.agents', 'skills', 'disabled', 'SKILL.md'))}\nenabled = false\n`);
  skill(path.join(codexHome, 'skills', 'legacy-codex'), 'legacy-codex');
  const systemCodex = path.join(codexHome, 'skills', '.system', 'system-codex');
  skill(systemCodex, 'system-codex', 'Use references/system.md and scripts/system-check.sh.');
  write(path.join(systemCodex, 'references', 'system.md'), 'SYSTEM_REFERENCE_MARKER\n');
  write(path.join(systemCodex, 'scripts', 'system-check.sh'), '#!/bin/sh\nprintf "%s\\n" SYSTEM_SCRIPT_MARKER\n');
  fs.chmodSync(path.join(systemCodex, 'scripts', 'system-check.sh'), 0o755);
  skill(path.join(repo, '.agents', 'skills', 'root-skill'), 'root-skill');
  skill(path.join(project, '.agents', 'skills', 'nested-skill'), 'nested-skill');
  skill(path.join(repo, '.claude', 'skills', 'alpha'), 'alpha');
  skill(path.join(temporary, '.agents', 'skills', 'outside-repo'), 'outside-repo');

  const claudePlugin = path.join(claudeHome, 'plugins', 'cache', 'market', 'claude-plugin', '1.0.0');
  write(path.join(claudePlugin, '.claude-plugin', 'plugin.json'), '{"name":"claude-plugin"}\n');
  skill(path.join(claudePlugin, 'skills', 'plugin-skill'), 'plugin-skill');
  write(path.join(claudeHome, 'plugins', 'installed_plugins.json'), JSON.stringify({
    version: 2,
    plugins: { 'claude-plugin@market': [{ scope: 'user', installPath: claudePlugin, version: '1.0.0' }] },
  }));
  write(path.join(claudeHome, 'settings.json'), '{"enabledPlugins":{"claude-plugin@market":true}}\n');

  const codexPlugin = path.join(codexHome, 'plugins', 'cache', 'market', 'codex-plugin', '2.0.0');
  write(path.join(codexPlugin, '.codex-plugin', 'plugin.json'), '{"name":"codex-plugin","skills":["./workflows"]}\n');
  skill(path.join(codexPlugin, 'workflows', 'plugin-task'), 'plugin-task');
  const pluginInventory = path.join(temporary, 'plugins.json');
  write(pluginInventory, JSON.stringify({ installed: [{
    pluginId: 'codex-plugin@market', name: 'codex-plugin', marketplaceName: 'market',
    version: '2.0.0', installed: true, enabled: true,
  }] }));

  const environment = {
    HOME: home,
    USERPROFILE: home,
    CLAUDEX_CONFIG_DIR: config,
    CLAUDEX_CLAUDE_CONFIG_DIR: claudeHome,
    CODEX_HOME: codexHome,
    CLAUDEX_TEST_CODEX_PLUGIN_LIST_FILE: pluginInventory,
    CLAUDEX_SKILL_BRIDGE_NO_LINKS: '1',
    CLAUDEX_CODEX_ADMIN_SKILLS_DIR: path.join(temporary, 'missing-admin'),
  };

  const first = invoke('sync', environment, project);
  assert.strictEqual(first.enabled, true);
  assert.strictEqual(first.addDirs.length, 1);
  assert.strictEqual(first.instructions.length, 4, 'global and root-to-project Codex instructions should be snapshotted');
  const instructionSnapshot = fs.readFileSync(path.join(first.overlay, 'CLAUDE.md'), 'utf8');
  const instructionMarkers = [
    'GLOBAL_OVERRIDE_INSTRUCTIONS', 'ROOT_OVERRIDE_INSTRUCTIONS',
    'PACKAGE_INSTRUCTIONS', 'PROJECT_FALLBACK_INSTRUCTIONS',
  ];
  let previousMarker = -1;
  for (const marker of instructionMarkers) {
    const markerIndex = instructionSnapshot.indexOf(marker);
    assert(markerIndex > previousMarker, `Codex instruction precedence order is wrong for ${marker}`);
    previousMarker = markerIndex;
  }
  assert(!instructionSnapshot.includes('SHADOWED_GLOBAL_INSTRUCTIONS'), 'global AGENTS.override.md must replace AGENTS.md');
  assert(!instructionSnapshot.includes('SHADOWED_ROOT_INSTRUCTIONS'), 'project AGENTS.override.md must replace AGENTS.md');
  assert.strictEqual(digest(path.join(codexHome, 'AGENTS.override.md')), originalInstructionHash,
    'source instructions must never be rewritten');
  assert(!first.pluginDirs.includes(claudePlugin), 'source plugins must never be activated wholesale');
  assert(first.pluginDirs.some((directory) => {
    try { return JSON.parse(fs.readFileSync(path.join(directory, '.claude-plugin', 'plugin.json'), 'utf8')).name === 'claude-plugin'; }
    catch { return false; }
  }), 'enabled Claude plugin skills should be exposed through an isolated compatibility plugin');
  const aliases = new Set(first.skills.map((entry) => entry.alias));
  for (const expected of ['claude-alpha', 'codex-alpha', 'old-command', 'root-skill', 'nested-skill', 'legacy-codex', 'system-codex', 'claude-plugin:plugin-skill', 'codex-plugin:plugin-task']) {
    assert(aliases.has(expected), `missing bridged alias ${expected}`);
  }
  // Claude Code loads the project skill natively and gives a same-named skill
  // from an --add-dir view only a prefixed name, so no import may claim it.
  assert(!aliases.has('alpha'), 'an imported skill must not shadow or duplicate a native project skill name');
  assert(aliases.has('claude-alpha'), 'a personal/project collision must keep a deterministic imported alias');
  for (const expected of ['deploy', 'claude-command-deploy', 'claude-command-deploy-2']) {
    assert(aliases.has(expected), `same-basename nested commands lost deterministic alias ${expected}`);
  }
  assert(!aliases.has('backend-deploy') && !aliases.has('frontend-deploy'),
    'Claude command subdirectories are provenance only and must not change the documented basename command identity');
  const deployRecords = first.skills.filter((entry) => entry.kind === 'claude-command' && path.basename(entry.source) === 'deploy.md');
  assert.strictEqual(new Set(deployRecords.map((entry) => path.resolve(entry.source))).size, 2,
    'same-basename nested command discovery lost a source command');
  const collisionDeploys = deployRecords.filter((entry) => entry.collisionAlias);
  assert.deepStrictEqual(collisionDeploys.map((entry) => path.resolve(entry.source)).sort(),
    [path.resolve(backendDeploy), path.resolve(frontendDeploy)].sort(),
    'deterministic collision aliases must retain exact nested command provenance');
  assert(!aliases.has('disabled'), 'disabled Codex skill must stay disabled');
  assert(!aliases.has('outside-repo'), 'project discovery must stop at repository root');

  const dirtyOriginal = path.join(temporary, 'dirty-original');
  const cleanWorktree = path.join(temporary, 'clean-worktree');
  fs.mkdirSync(path.join(dirtyOriginal, '.git'), { recursive: true });
  fs.mkdirSync(path.join(cleanWorktree, '.git'), { recursive: true });
  write(path.join(dirtyOriginal, 'AGENTS.md'), 'DIRTY_ORIGINAL_INSTRUCTIONS\n');
  write(path.join(cleanWorktree, 'AGENTS.md'), 'CLEAN_WORKTREE_INSTRUCTIONS\n');
  skill(path.join(dirtyOriginal, '.agents', 'skills', 'dirty-only'), 'dirty-only', 'DIRTY_ONLY_SKILL\n');
  write(path.join(dirtyOriginal, '.claude', 'settings.json'), '{"skillOverrides":{"alpha":false}}\n');
  const projectPlugin = path.join(temporary, 'project-plugin');
  write(path.join(projectPlugin, '.claude-plugin', 'plugin.json'), '{"name":"project-only"}\n');
  skill(path.join(projectPlugin, 'skills', 'project-only-skill'), 'project-only-skill');
  const claudeRegistryFile = path.join(claudeHome, 'plugins', 'installed_plugins.json');
  const claudeRegistry = JSON.parse(fs.readFileSync(claudeRegistryFile, 'utf8'));
  claudeRegistry.plugins['project-only@market'] = [{
    scope: 'project', projectPath: dirtyOriginal, installPath: projectPlugin, version: '1.0.0',
  }];
  write(claudeRegistryFile, `${JSON.stringify(claudeRegistry)}\n`);

  const dirtyProjectResult = invoke('sync', environment, dirtyOriginal);
  const dirtyProjectAliases = new Set(dirtyProjectResult.skills.map((entry) => entry.alias));
  assert(dirtyProjectAliases.has('dirty-only'), 'ordinary bridge mode must remain project aware');
  assert(dirtyProjectResult.instructions.some((entry) => entry.source === path.join(dirtyOriginal, 'AGENTS.md')),
    'ordinary bridge mode must retain project instructions');
  assert(dirtyProjectResult.skills.some((entry) => entry.kind === 'claude-plugin'
      && entry.source.startsWith(projectPlugin)),
  'ordinary bridge mode must retain a matching project scoped Claude plugin');
  assert(!dirtyProjectResult.skills.some((entry) => path.resolve(entry.source) === path.resolve(claudeAlpha)),
    'ordinary bridge mode must honor project Claude settings');

  const dirtyGlobalResult = invoke('sync', environment, dirtyOriginal, ['--global-only']);
  const cleanGlobalResult = invoke('sync', environment, cleanWorktree, ['--global-only']);
  const globalAliases = new Set(dirtyGlobalResult.skills.map((entry) => entry.alias));
  assert(!globalAliases.has('dirty-only'), 'global-only bridge mode leaked an untracked project skill');
  assert(!dirtyGlobalResult.instructions.some((entry) => entry.scope === 'project'),
    'global-only bridge mode leaked project instructions');
  const globalInstructions = fs.readFileSync(path.join(dirtyGlobalResult.overlay, 'CLAUDE.md'), 'utf8');
  assert(globalInstructions.includes('GLOBAL_OVERRIDE_INSTRUCTIONS')
      && !globalInstructions.includes('DIRTY_ORIGINAL_INSTRUCTIONS')
      && !globalInstructions.includes('CLEAN_WORKTREE_INSTRUCTIONS'),
  'global-only bridge mode must retain only global instructions across worktree creation');
  assert(dirtyGlobalResult.skills.some((entry) => path.resolve(entry.source) === path.resolve(claudeAlpha)),
    'global-only bridge mode must ignore project Claude settings while retaining personal skills');
  assert(!dirtyGlobalResult.skills.some((entry) => entry.source.startsWith(projectPlugin)),
    'global-only bridge mode leaked a project scoped Claude plugin');
  assert.strictEqual(dirtyGlobalResult.overlay, cleanGlobalResult.overlay,
    'global-only cache identity must not depend on the original or new worktree path');
  assert.notStrictEqual(dirtyGlobalResult.overlay, dirtyProjectResult.overlay,
    'project-aware and global-only snapshots must use separate cache identities');
  {
    // The launch path never runs the Codex CLI (it can take minutes cold);
    // the plugin inventory comes from Codex config and its plugin cache.
    const fakeCodexBin = path.join(temporary, 'fake-codex-bin');
    const codexRunLog = path.join(temporary, 'codex-plugin-run.log');
    write(path.join(fakeCodexBin, 'codex'), '#!/bin/sh\npwd -P > "$CLAUDEX_TEST_CODEX_RUN_LOG"\nprintf \'%s\\n\' \'{"installed":[]}\'\n');
    write(path.join(fakeCodexBin, 'codex.cmd'), '@echo off\r\necho ran> "%CLAUDEX_TEST_CODEX_RUN_LOG%"\r\necho {"installed":[]}\r\n');
    fs.chmodSync(path.join(fakeCodexBin, 'codex'), 0o755);
    const configuredPlugin = path.join(codexHome, 'plugins', 'cache', 'market', 'codex-plugin', '2.0.0');
    const configEnvironment = {
      ...environment,
      CLAUDEX_CONFIG_DIR: path.join(temporary, 'neutral-config'),
      CLAUDEX_TEST_CODEX_PLUGIN_LIST_FILE: '',
      CLAUDEX_TEST_CODEX_RUN_LOG: codexRunLog,
      PATH: `${fakeCodexBin}${path.delimiter}${process.env.PATH || ''}`,
    };
    const configuredCodexHome = path.join(temporary, 'configured-codex-home');
    fs.cpSync(path.join(codexHome, 'plugins'), path.join(configuredCodexHome, 'plugins'), { recursive: true });
    write(path.join(configuredCodexHome, 'config.toml'), '[plugins."codex-plugin@market"]\nenabled = true\n');
    for (const extra of [['--global-only'], []]) {
      const configured = invoke('sync', { ...configEnvironment, CODEX_HOME: configuredCodexHome }, dirtyOriginal, extra);
      assert(configured.skills.some((entry) => entry.alias === 'codex-plugin:plugin-task'),
        'an enabled Codex plugin from config.toml and the plugin cache was not bridged');
    }
    assert(!fs.existsSync(codexRunLog), 'the skill bridge ran the Codex CLI on the launch path');
    assert(fs.existsSync(configuredPlugin));
  }

  const overlaySkills = path.join(first.overlay, '.claude', 'skills');
  const alphaMarkdown = fs.readFileSync(path.join(overlaySkills, 'claude-alpha', 'SKILL.md'), 'utf8');
  assert(alphaMarkdown.includes('model: gpt-6.2-sol'), 'Claude Sonnet skill should map to Terra');
  assert(alphaMarkdown.includes('name: claude-alpha'), 'qualified aliases must have matching frontmatter identity');
  const codexAlphaMarkdown = fs.readFileSync(path.join(overlaySkills, 'codex-alpha', 'SKILL.md'), 'utf8');
  assert(codexAlphaMarkdown.includes('disable-model-invocation: true'), 'Codex manual-only policy should translate');
  assert(fs.existsSync(path.join(overlaySkills, 'codex-alpha', 'scripts', 'run.sh')), 'support files should remain available');
  assert.strictEqual(
    fs.readFileSync(path.join(overlaySkills, 'system-codex', 'references', 'system.md'), 'utf8'),
    'SYSTEM_REFERENCE_MARKER\n',
    'Codex system-skill references should remain available',
  );
  assert(fs.existsSync(path.join(overlaySkills, 'system-codex', 'scripts', 'system-check.sh')),
    'Codex system-skill scripts should remain available');
  if (process.platform !== 'win32') {
    assert.strictEqual(fs.statSync(path.join(overlaySkills, 'codex-alpha', 'scripts', 'run.sh')).mode & 0o111, 0o111, 'script executable mode should survive copy fallback');
  }
  assert.strictEqual(digest(path.join(claudeAlpha, 'SKILL.md')), originalAlphaHash, 'source skill must never be rewritten');
  assert(first.modelMappings.some((entry) => entry.from === 'claude-sonnet-9-9' && entry.to === 'gpt-6.2-sol'));

  const referencePlugin = first.pluginDirs.find((directory) => {
    try { return JSON.parse(fs.readFileSync(path.join(directory, '.claude-plugin', 'plugin.json'), 'utf8')).name === 'claudex-codex-skill-references'; }
    catch { return false; }
  });
  assert(referencePlugin, 'Codex $skill reference compatibility plugin should be generated');
  const hook = childProcess.spawnSync(process.execPath, [path.join(referencePlugin, 'scripts', 'prompt-hook.cjs')], {
    encoding: 'utf8', input: JSON.stringify({ prompt: 'Please use $codex-alpha and $claude-alpha now.' }),
  });
  assert.strictEqual(hook.status, 0, hook.stderr);
  const hookOutput = JSON.parse(hook.stdout);
  assert(hookOutput.hookSpecificOutput.additionalContext.includes('Codex alpha instructions.'), '$skill hook should inject the explicitly referenced skill');
  assert(hookOutput.hookSpecificOutput.additionalContext.includes('Use assets/sample.txt.'),
    '$skill hook should inject an explicitly referenced installed Claude skill');
  assert(hookOutput.hookSpecificOutput.additionalContext.includes('installed Codex skill $codex-alpha'),
    '$skill hook should identify a Codex source accurately');
  assert(hookOutput.hookSpecificOutput.additionalContext.includes('installed Claude Code skill $claude-alpha'),
    '$skill hook should identify a Claude source accurately');

  const boundedHook = childProcess.spawnSync(process.execPath, [path.join(referencePlugin, 'scripts', 'prompt-hook.cjs')], {
    encoding: 'utf8', input: JSON.stringify({ prompt: 'Use $large-one, $large-two, and $large-three.' }),
  });
  assert.strictEqual(boundedHook.status, 0, boundedHook.stderr);
  const boundedContext = JSON.parse(boundedHook.stdout).hookSpecificOutput.additionalContext;
  assert(Buffer.byteLength(boundedContext, 'utf8') <= 10000,
    `skill hook context exceeded Claude Code's direct hook-context bound: ${Buffer.byteLength(boundedContext, 'utf8')}`);
  assert(boundedContext.includes('ONE_MARKER'), 'bounded hook should preserve the first explicitly referenced skill');
  assert(boundedContext.includes('complete file'), 'truncated or omitted skills should include a complete-file recovery path');

  const unicodeHook = childProcess.spawnSync(process.execPath, [path.join(referencePlugin, 'scripts', 'prompt-hook.cjs')], {
    encoding: 'utf8', input: JSON.stringify({ prompt: 'Use "$large-unicode".' }),
  });
  assert.strictEqual(unicodeHook.status, 0, unicodeHook.stderr);
  const unicodeContext = JSON.parse(unicodeHook.stdout).hookSpecificOutput.additionalContext;
  assert(Buffer.byteLength(unicodeContext, 'utf8') <= 10000,
    `Unicode skill hook context exceeded Claude Code's direct hook-context bound: ${Buffer.byteLength(unicodeContext, 'utf8')}`);
  assert(unicodeContext.includes('UNICODE_MARKER'), 'quoted $skill reference was not recognized');

  const second = invoke('sync', environment, project);
  assert.strictEqual(second.overlay, first.overlay, 'unchanged sources should reuse immutable generation');
  fs.appendFileSync(path.join(codexAlpha, 'SKILL.md'), '\nUpdated.\n');
  const third = invoke('sync', environment, project);
  assert.notStrictEqual(third.overlay, first.overlay, 'source edits should produce a fresh generation');
  fs.appendFileSync(path.join(project, 'AGENTS.md'), '\nUPDATED_PROJECT_INSTRUCTIONS\n');
  const fourth = invoke('sync', environment, project);
  assert.notStrictEqual(fourth.overlay, third.overlay, 'Codex instruction edits should produce a fresh immutable generation');
  assert(fs.readFileSync(path.join(fourth.overlay, 'CLAUDE.md'), 'utf8').includes('UPDATED_PROJECT_INSTRUCTIONS'));

  const listed = invoke('list', environment, project);
  assert(listed.includes('/codex-alpha'));
  assert(listed.includes('Claude alpha') === false, 'list output should not expose skill contents');

  const disabledBridge = invoke('sync', { ...environment, CLAUDEX_SKILL_BRIDGE: 'off' }, project);
  assert.strictEqual(disabledBridge.enabled, false);
  assert.deepStrictEqual(disabledBridge.skills, []);
  assert.deepStrictEqual(disabledBridge.instructions, []);

  const disabledInstructions = invoke('sync', { ...environment, CLAUDEX_INSTRUCTION_BRIDGE: 'off' }, project);
  assert.deepStrictEqual(disabledInstructions.instructions, []);
  assert(!fs.existsSync(path.join(disabledInstructions.overlay, 'CLAUDE.md')),
    'instruction-only opt-out must not publish a CLAUDE.md compatibility file');

  const boundedRepo = path.join(temporary, 'bounded-instruction-repo');
  fs.mkdirSync(path.join(boundedRepo, '.git'), { recursive: true });
  write(path.join(boundedRepo, 'AGENTS.md'), `UNICODE_INSTRUCTION_MARKER\n${'界'.repeat(20000)}\n`);
  const bounded = invoke('sync', environment, boundedRepo);
  const boundedFile = path.join(bounded.overlay, 'CLAUDE.md');
  const boundedBytes = fs.readFileSync(boundedFile);
  const boundedText = boundedBytes.toString('utf8');
  assert(boundedBytes.length <= 32 * 1024, `Codex instruction snapshot exceeded 32 KiB: ${boundedBytes.length}`);
  assert(boundedText.includes('UNICODE_INSTRUCTION_MARKER'));
  assert(!boundedText.includes('\uFFFD'), 'UTF-8 instruction truncation split a multibyte character');
  assert(bounded.instructions.some((entry) => entry.truncated), 'truncated instruction source was not diagnosed');
  assert(bounded.warnings.some((warning) => warning.includes('instructions exceeded')),
    'bounded instruction truncation warning is missing');

  const precedenceCodexHome = path.join(temporary, 'precedence-codex-home');
  const precedenceRepo = path.join(temporary, 'precedence-instruction-repo');
  const precedenceChild = path.join(precedenceRepo, 'nested');
  fs.mkdirSync(path.join(precedenceRepo, '.git'), { recursive: true });
  fs.mkdirSync(precedenceChild, { recursive: true });
  write(path.join(precedenceCodexHome, 'AGENTS.md'), `LOW_PRECEDENCE_GLOBAL\n${'g'.repeat(40000)}\n`);
  write(path.join(precedenceRepo, 'AGENTS.md'), 'ROOT_PRECEDENCE_INSTRUCTIONS\n');
  write(path.join(precedenceChild, 'AGENTS.md'), 'HIGHEST_PRECEDENCE_CWD_INSTRUCTIONS\n');
  const precedence = invoke('sync', { ...environment, CODEX_HOME: precedenceCodexHome }, precedenceChild);
  const precedenceText = fs.readFileSync(path.join(precedence.overlay, 'CLAUDE.md'), 'utf8');
  assert(precedenceText.includes('LOW_PRECEDENCE_GLOBAL'));
  assert(!precedenceText.includes('HIGHEST_PRECEDENCE_CWD_INSTRUCTIONS'),
    'Codex forward budgeting must stop after the earlier global layer consumes the cap');
  write(path.join(precedenceCodexHome, 'config.toml'), [
    '"project_doc_max_bytes" = 65536',
    '"project_doc_fallback_filenames" = ["TEAM_GUIDE.md"]',
    '',
  ].join('\n'));
  const expandedPrecedence = invoke('sync', { ...environment, CODEX_HOME: precedenceCodexHome }, precedenceChild);
  const expandedText = fs.readFileSync(path.join(expandedPrecedence.overlay, 'CLAUDE.md'), 'utf8');
  assert(expandedText.endsWith('HIGHEST_PRECEDENCE_CWD_INSTRUCTIONS'),
    'effective project_doc_max_bytes must preserve forward global-to-CWD order when the budget fits');

  const fallbackRepo = path.join(temporary, 'fallback-instruction-repo');
  fs.mkdirSync(path.join(fallbackRepo, '.git'), { recursive: true });
  write(path.join(fallbackRepo, '.codex', 'config.toml'), 'project_doc_fallback_filenames = ["TEAM_GUIDE.md"]\n');
  write(path.join(fallbackRepo, 'TEAM_GUIDE.md'), 'FALLBACK_INSTRUCTION_MARKER\n');
  // Codex loads a project's .codex/config.toml only after the project is
  // explicitly trusted; a repository with no trust entry is not trusted.
  const untrustedFallback = invoke('sync', environment, fallbackRepo);
  assert(!fs.existsSync(path.join(untrustedFallback.overlay, 'CLAUDE.md'))
      || !fs.readFileSync(path.join(untrustedFallback.overlay, 'CLAUDE.md'), 'utf8').includes('FALLBACK_INSTRUCTION_MARKER'),
  'a project without a Codex trust entry must not apply its .codex/config.toml');
  const codexConfigFile = path.join(codexHome, 'config.toml');
  const originalCodexConfig = fs.readFileSync(codexConfigFile, 'utf8');
  write(codexConfigFile, `${originalCodexConfig}\n[projects.${JSON.stringify(fs.realpathSync.native(fallbackRepo))}]\ntrust_level = "trusted"\n`);
  const fallbackInstructions = invoke('sync', environment, fallbackRepo);
  assert(fs.readFileSync(path.join(fallbackInstructions.overlay, 'CLAUDE.md'), 'utf8').includes('FALLBACK_INSTRUCTION_MARKER'),
    'configured Codex project instruction fallback was not bridged for a trusted project');
  // A fallback file name that is a credential store never reaches CLAUDE.md.
  write(path.join(fallbackRepo, '.codex', 'config.toml'), 'project_doc_fallback_filenames = [".env"]\n');
  write(path.join(fallbackRepo, '.env'), 'SECRET_TOKEN=do-not-bridge\n');
  const sensitiveFallback = invoke('sync', environment, fallbackRepo);
  const sensitiveText = fs.existsSync(path.join(sensitiveFallback.overlay, 'CLAUDE.md'))
    ? fs.readFileSync(path.join(sensitiveFallback.overlay, 'CLAUDE.md'), 'utf8') : '';
  assert(!sensitiveText.includes('do-not-bridge'), 'a sensitive fallback instruction file was copied into CLAUDE.md');
  assert(sensitiveFallback.warnings.some((warning) => warning.includes('may contain credentials')),
    'a skipped sensitive instruction file must be diagnosed');
  assert(!JSON.stringify(sensitiveFallback).includes('do-not-bridge'));
  // An explicitly untrusted project keeps only global Codex instructions.
  write(path.join(fallbackRepo, 'AGENTS.md'), 'UNTRUSTED_PROJECT_AGENTS\n');
  write(codexConfigFile, `${originalCodexConfig}\n[projects.${JSON.stringify(fs.realpathSync.native(fallbackRepo))}]\ntrust_level = "untrusted"\n`);
  const explicitlyUntrusted = invoke('sync', environment, fallbackRepo);
  assert(!explicitlyUntrusted.instructions.some((entry) => entry.scope === 'project'),
    'Codex skips project AGENTS.md for an explicitly untrusted project');
  write(codexConfigFile, originalCodexConfig);

  fs.unlinkSync(boundedFile);
  const repairedInstructions = invoke('sync', environment, boundedRepo);
  assert.strictEqual(repairedInstructions.overlay, bounded.overlay,
    'a missing CLAUDE.md should rebuild the content-addressed generation');
  assert(fs.existsSync(boundedFile), 'cached manifest accepted a missing CLAUDE.md');

  const symlinkRepo = path.join(temporary, 'instruction-symlink-repo');
  const outsideInstructions = path.join(temporary, 'outside-AGENTS.md');
  fs.mkdirSync(path.join(symlinkRepo, '.git'), { recursive: true });
  write(path.join(symlinkRepo, 'AGENTS.md'), 'SAFE_SYMLINK_FALLBACK\n');
  write(outsideInstructions, 'ESCAPED_INSTRUCTIONS\n');
  let instructionSymlink = false;
  try {
    fs.symlinkSync(outsideInstructions, path.join(symlinkRepo, 'AGENTS.override.md'), 'file');
    instructionSymlink = true;
  } catch (error) {
    if (!['EPERM', 'EACCES', 'ENOTSUP'].includes(error.code)) throw error;
  }
  if (instructionSymlink) {
    const safeInstructions = invoke('sync', environment, symlinkRepo);
    const safeText = fs.readFileSync(path.join(safeInstructions.overlay, 'CLAUDE.md'), 'utf8');
    assert(safeText.includes('SAFE_SYMLINK_FALLBACK'));
    assert(!safeText.includes('ESCAPED_INSTRUCTIONS'));
    assert(safeInstructions.warnings.some((warning) => warning.includes('instruction symlink outside')),
      'escaping Codex instruction symlink was not diagnosed');
  }

  const api = require(helper);
  assert.strictEqual(api.safeName('CON'), 'skill-CON');
  assert.strictEqual(api.skillAlias('CON'), 'skill-con');
  assert.strictEqual(api.skillAlias('com1'), 'skill-com1');
  assert.strictEqual(api.safeName('d\u00e9ploiement'), 'd\u00e9ploiement');
  assert(api.ensureManualOnly('---\nname: x\n---\nbody').includes('disable-model-invocation: true'));
  const quotedIdentity = api.codexSkillIdentity('---\n"name": "quoted-name"\n\'description\': "quoted description"\n---\n');
  assert.deepStrictEqual(quotedIdentity, { valid: true, name: 'quoted-name', description: 'quoted description' });
  const quotedManual = api.ensureManualOnly('---\n"disable-model-invocation": false\n---\nbody');
  assert.strictEqual((quotedManual.match(/disable-model-invocation/g) || []).length, 1,
    'quoted YAML keys must be replaced rather than duplicated');
  assert.strictEqual(api.remapClaudeModel('---\nmodel: claude-opus-4\n---\n').mappings[0].to, 'gpt-6.3-astra');
  assert.strictEqual(api.remapClaudeModel('---\nmodel: claude-3-opus-20240229\n---\n').mappings[0].to, 'gpt-6.3-astra');
  const nestedModelMetadata = api.remapClaudeModel([
    '---',
    'name: nested-model-metadata',
    'description: Keep nested metadata exact.',
    'metadata:',
    '  model: opus',
    'hooks:',
    '  worker:',
    '    model: sonnet',
    '---',
    '',
  ].join('\n'));
  assert.strictEqual(nestedModelMetadata.mappings.length, 0,
    'nested frontmatter model keys must not be treated as Claude skill model pins');
  assert(nestedModelMetadata.markdown.includes('  model: opus'));
  assert(nestedModelMetadata.markdown.includes('    model: sonnet'));
  const mixedModelMetadata = api.remapClaudeModel([
    '---',
    'model: haiku',
    'metadata:',
    '  model: opus',
    '---',
    '',
  ].join('\n'));
  assert(mixedModelMetadata.markdown.includes('model: gpt-6-luna'));
  assert(mixedModelMetadata.markdown.includes('  model: opus'),
    'top-level model remapping must leave nested metadata unchanged');
  const quotedModelMetadata = api.remapClaudeModel('---\n"model": "opus" # quoted key\n---\n');
  assert.strictEqual(quotedModelMetadata.mappings.length, 1, 'quoted top-level YAML model keys must be remapped');
  assert(quotedModelMetadata.markdown.includes('"model": "gpt-6.3-astra" # quoted key'));
  for (const model of ['opus[1m]', 'sonnet[1m]', 'opusplan[1m]', 'claude-opus-4-8[1m]', 'best']) {
    const mapped = api.remapClaudeModel(`---\nmodel: ${model}\n---\n`);
    assert.strictEqual(mapped.mappings.length, 1, `${model} should map to a managed OpenAI model`);
    assert(!mapped.markdown.includes(`model: ${model}`), `${model} was left in the adapted skill`);
  }
  const commentedPolicy = path.join(temporary, 'commented-policy');
  write(path.join(commentedPolicy, 'agents', 'openai.yaml'), '# policy: { allow_implicit_invocation: false }\n');
  assert.strictEqual(api.codexPolicyDisablesImplicit(commentedPolicy), false, 'commented policy must stay inactive');

  const isolated = (name) => {
    const isolatedHome = path.join(temporary, name, 'home');
    const isolatedRepo = path.join(temporary, name, 'repo');
    const isolatedInventory = path.join(temporary, name, 'plugins.json');
    fs.mkdirSync(path.join(isolatedRepo, '.git'), { recursive: true });
    write(isolatedInventory, '[]\n');
    return {
      home: isolatedHome,
      claudeHome: path.join(isolatedHome, '.claude'),
      repo: isolatedRepo,
      environment: {
        ...environment,
        HOME: isolatedHome,
        USERPROFILE: isolatedHome,
        CLAUDEX_CONFIG_DIR: path.join(isolatedHome, '.config', 'claudex'),
        CLAUDEX_CLAUDE_CONFIG_DIR: path.join(isolatedHome, '.claude'),
        CODEX_HOME: path.join(isolatedHome, '.codex'),
        CLAUDEX_TEST_CODEX_PLUGIN_LIST_FILE: isolatedInventory,
      },
    };
  };
  const manifestOf = (result) => JSON.parse(fs.readFileSync(path.join(result.overlay, 'manifest.json'), 'utf8'));

  // Collision suffixes must already be normalized aliases. A truncated base
  // ending in a hyphen used to produce `...a--2`, which failed manifest
  // validation and forced a rebuild (and deletion) on every launch.
  const suffixFixture = isolated('normalized-collision-suffix');
  const longCommand = `${'a'.repeat(45)}-${'b'.repeat(10)}`;
  for (const folder of ['first', 'second', 'third']) {
    write(path.join(suffixFixture.claudeHome, 'commands', folder, `${longCommand}.md`),
      `---\ndescription: ${folder} long command\n---\n\nRun ${folder}.\n`);
  }
  const suffixFirst = invoke('sync', suffixFixture.environment, suffixFixture.repo);
  for (const entry of suffixFirst.skills) {
    assert.strictEqual(api.skillAlias(entry.alias), entry.alias, `collision alias is not normalized: ${entry.alias}`);
  }
  assert.strictEqual(suffixFirst.skills.filter((entry) => entry.kind === 'claude-command').length, 4,
    'every colliding command needs a published alias');
  const suffixSecond = invoke('sync', suffixFixture.environment, suffixFixture.repo);
  assert.strictEqual(suffixSecond.overlay, suffixFirst.overlay);
  assert.strictEqual(manifestOf(suffixSecond).publishedAt, manifestOf(suffixFirst).publishedAt,
    'an unchanged snapshot with long collision aliases must be reused rather than rebuilt');

  // Frontmatter fences may carry trailing whitespace and the block may be
  // empty. Neither may cause a second frontmatter block to be prepended.
  assert(api.frontmatter('--- \nname: spaced\n---  \nbody\n'), 'trailing whitespace on fences must be accepted');
  assert(api.frontmatter('---\r\n---\r\nbody\r\n'), 'an empty CRLF frontmatter block must be accepted');
  assert(api.frontmatter('---\n---\nbody\n'), 'an empty frontmatter block must be accepted');
  assert(api.frontmatter('﻿---\t\n---\n'), 'a BOM and tab padded fence must be accepted');
  assert.strictEqual(api.frontmatter('---\n---\nbody\n').rest, 'body\n');
  const spacedManual = api.ensureManualOnly('--- \ndescription: spaced\n---\nbody\n');
  assert.strictEqual(spacedManual, '---\ndisable-model-invocation: true\ndescription: spaced\n---\nbody\n');
  assert.strictEqual(api.ensureManualOnly('---\n---\nbody\n'), '---\ndisable-model-invocation: true\n---\nbody\n');
  const fenceFixture = isolated('frontmatter-fences');
  write(path.join(fenceFixture.claudeHome, 'skills', 'spaced-fence', 'SKILL.md'),
    '--- \ndescription: SPACED_FENCE_DESCRIPTION\nallowed-tools: Read\nmodel: opus\n---   \n\nSpaced body.\n');
  write(path.join(fenceFixture.claudeHome, 'commands', 'empty-fence.md'), '---\n---\n\nEMPTY_FENCE_BODY\n');
  const fenceResult = invoke('sync', fenceFixture.environment, fenceFixture.repo);
  const fenceSkills = path.join(fenceResult.overlay, '.claude', 'skills');
  for (const [alias, expected] of [
    ['spaced-fence', ['name: spaced-fence', 'description: SPACED_FENCE_DESCRIPTION', 'allowed-tools: Read']],
    ['empty-fence', ['name: empty-fence', 'description: Imported Claude command empty-fence']],
  ]) {
    const published = fs.readFileSync(path.join(fenceSkills, alias, 'SKILL.md'), 'utf8');
    const parsed = api.frontmatter(published);
    assert(parsed, `${alias} lost its frontmatter`);
    for (const field of expected) {
      assert(parsed.body.split('\n').includes(field), `${alias} frontmatter is missing ${field}: ${JSON.stringify(published)}`);
    }
    assert(!api.frontmatter(parsed.rest.replace(/^\s+/, '')), `${alias} received a second frontmatter block`);
    if (alias === 'spaced-fence') {
      assert(parsed.body.split('\n').some((line) => /^model: \S/.test(line) && line !== 'model: opus'),
        'a model pin behind a spaced fence must be remapped inside the frontmatter');
    }
  }
  assert(fenceResult.modelMappings.some((entry) => entry.from === 'opus'), 'model pins behind a spaced fence must be remapped');

  // The published SKILL.md must be the exact file that discovery validated.
  // On a case-sensitive filesystem a stray lowercase skill.md sorts first.
  const caseFixture = isolated('skill-file-case');
  const caseSkill = path.join(caseFixture.home, '.agents', 'skills', 'case-skill');
  skill(caseSkill, 'case-skill', 'VALIDATED_SKILL_BODY');
  write(path.join(caseSkill, 'skill.md'), '---\nname: stray\ndescription: stray file\n---\n\nSTRAY_SKILL_BODY\n');
  if (fs.readdirSync(caseSkill).length === 2) {
    const caseResult = invoke('sync', caseFixture.environment, caseFixture.repo);
    const published = fs.readFileSync(path.join(caseResult.overlay, '.claude', 'skills', 'case-skill', 'SKILL.md'), 'utf8');
    assert(published.includes('VALIDATED_SKILL_BODY') && !published.includes('STRAY_SKILL_BODY'),
      'a stray lowercase skill.md replaced the validated SKILL.md');
  }
  assert.strictEqual(api.primarySkillFile([
    { relative: 'skill.md' }, { relative: 'SKILL.md' }, { relative: 'Skill.md' },
  ]).relative, 'SKILL.md', 'the exact SKILL.md entry must be preferred');
  assert.strictEqual(api.primarySkillFile([{ relative: 'notes/SKILL.md' }, { relative: 'Skill.md' }]).relative, 'Skill.md',
    'a case-insensitive filesystem spelling remains usable when it is the only root skill file');

  // Alias normalization and ordering must not depend on the host locale.
  // Simulate a default locale by routing locale-sensitive String methods
  // called without an explicit locale through the requested one.
  const localeShim = path.join(temporary, 'locale-shim.cjs');
  write(localeShim, [
    "'use strict';",
    'const locale = process.env.CLAUDEX_TEST_DEFAULT_LOCALE;',
    'const lower = String.prototype.toLocaleLowerCase;',
    'const upper = String.prototype.toLocaleUpperCase;',
    'const compare = String.prototype.localeCompare;',
    'String.prototype.toLocaleLowerCase = function (locales) { return lower.call(this, locales === undefined ? locale : locales); };',
    'String.prototype.toLocaleUpperCase = function (locales) { return upper.call(this, locales === undefined ? locale : locales); };',
    'String.prototype.localeCompare = function (other, locales, options) { return compare.call(this, other, locales === undefined ? locale : locales, options); };',
    '',
  ].join('\n'));
  if ('I'.toLocaleLowerCase('tr') === 'ı' && 'ö'.localeCompare('z', 'sv') > 0 && 'ö'.localeCompare('z', 'en') < 0) {
    const localeFixture = isolated('locale-independence');
    write(path.join(localeFixture.claudeHome, 'skills', 'ISSUE', 'SKILL.md'), '---\ndescription: uppercase skill\n---\n\nIssue body.\n');
    write(path.join(localeFixture.claudeHome, 'skills', 'ISSUE', 'zeta.txt'), 'zeta\n');
    write(path.join(localeFixture.claudeHome, 'skills', 'ISSUE', 'öst.txt'), 'ost\n');
    write(path.join(localeFixture.claudeHome, 'commands', 'zeta', 'deploy.md'), '---\ndescription: zeta deploy\n---\n\nZeta.\n');
    write(path.join(localeFixture.claudeHome, 'commands', 'öst', 'deploy.md'), '---\ndescription: ost deploy\n---\n\nOst.\n');
    const syncWithLocale = (locale) => {
      const result = childProcess.spawnSync(process.execPath, ['-r', localeShim, helper, 'sync', '--project', localeFixture.repo], {
        encoding: 'utf8', env: { ...process.env, ...localeFixture.environment, CLAUDEX_TEST_DEFAULT_LOCALE: locale },
        maxBuffer: 16 * 1024 * 1024,
      });
      assert.strictEqual(result.status, 0, result.stderr || result.stdout);
      return JSON.parse(result.stdout);
    };
    const describe = (result) => result.skills.map((entry) => `${entry.alias}=${path.resolve(entry.source)}`).sort();
    const english = syncWithLocale('en-US');
    assert(english.skills.some((entry) => entry.alias === 'issue'), 'uppercase skill name lost its letters');
    for (const locale of ['tr-TR', 'sv-SE']) {
      const localized = syncWithLocale(locale);
      assert.deepStrictEqual(describe(localized), describe(english), `${locale} changed published aliases or their sources`);
      assert.strictEqual(localized.overlay, english.overlay, `${locale} changed the snapshot identity`);
      assert.strictEqual(manifestOf(localized).publishedAt, manifestOf(english).publishedAt,
        `${locale} invalidated a snapshot published under another locale`);
    }
  } else {
    process.stdout.write('skill bridge locale independence skipped (Intl locale data unavailable)\n');
  }

  // Hardening regressions: YAML quoted comments + block scalars, exact `best`
  // model check, TOML bracketed paths + multiline strings, and prompt-hook
  // backtick/colon triggers.
  assert.deepStrictEqual(
    api.codexSkillIdentity('---\nname: "commented-skill" # trailing note\ndescription: |\n  Multi line\n  description.\n---\nBody\n', 'fallback'),
    { valid: true, name: 'commented-skill', description: 'Multi line\ndescription.' },
    'YAML quoted scalars with trailing comments and block scalar descriptions must parse cleanly',
  );
  assert.strictEqual(
    api.codexSkillIdentity('---\nname: empty-desc\ndescription: "" # empty\n---\nBody\n', 'fallback').valid,
    false,
    'empty quoted description followed by comment must remain invalid',
  );
  assert.strictEqual(
    api.remapClaudeModel('---\nmodel: custom-best-v1\n---\nBody\n').changed,
    false,
    'custom model names containing the substring best must not be remapped',
  );
  assert.strictEqual(
    api.remapClaudeModel('---\nmodel: best[1m]\n---\nBody\n').markdown.includes('model: gpt-6.3-astra'),
    true,
    'exact best alias must still remap to gpt-6.3-astra',
  );
  {
    const bracketFixture = isolated('bracket-and-multiline-toml');
    const bracketRepo = path.join(path.dirname(bracketFixture.repo), 'app', '[locale]');
    fs.mkdirSync(path.join(bracketRepo, '.git'), { recursive: true });
    write(path.join(bracketRepo, '.codex', 'config.toml'), 'project_doc_fallback_filenames = ["TEAM.md"]\n');
    write(path.join(bracketRepo, 'TEAM.md'), 'Bracketed route instructions.\n');
    const escapedBracketRepo = bracketRepo.replace(/\\/g, '\\\\');
    write(path.join(bracketFixture.environment.CODEX_HOME, 'config.toml'), [
      'developer_instructions = """',
      '[[skills.config]]',
      'name = "should-not-trigger"',
      'enabled = false',
      '"""',
      `[projects."${escapedBracketRepo}"]`,
      'trust_level = "trusted"',
      '',
    ].join('\n'));
    skill(path.join(bracketFixture.home, '.agents', 'skills', 'should-not-trigger'), 'should-not-trigger', 'Still active.');
    const bracketResult = invoke('sync', bracketFixture.environment, bracketRepo);
    assert(bracketResult.skills.some((entry) => entry.alias === 'should-not-trigger'),
      '[[skills.config]] inside a multiline TOML string must not disable skills');
    assert(bracketResult.instructions.some((entry) => entry.name === 'TEAM.md'),
      'TOML trust header with bracketed path [locale] must trust the project config');
    const hookPluginDir = bracketResult.pluginDirs.find((dir) => dir.endsWith('claudex-codex-skill-references'));
    assert(hookPluginDir, 'dollar reference hook plugin must be present');
    const hookScript = path.join(hookPluginDir, 'scripts', 'prompt-hook.cjs');
    for (const promptText of ['Run `$should-not-trigger` now', '$should-not-trigger: check this']) {
      const hookRun = childProcess.spawnSync(process.execPath, [hookScript], {
        input: JSON.stringify({ prompt: promptText }),
        encoding: 'utf8',
      });
      assert.strictEqual(hookRun.status, 0, hookRun.stderr);
      const hookOut = JSON.parse(hookRun.stdout);
      assert(hookOut.hookSpecificOutput.additionalContext.includes('Still active.'),
        `prompt hook must match ${promptText}`);
    }
  }

  process.stdout.write('skill bridge tests passed\n');
} finally {
  fs.rmSync(temporary, { recursive: true, force: true });
}
