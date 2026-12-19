const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawn } = require('node:child_process');
const { pathToFileURL } = require('node:url');

const temporary = fs.mkdtempSync(path.join(os.tmpdir(), 'claudex-package-lock-'));

function writeOwner(lockPath, owner, ageMs = 0) {
  fs.mkdirSync(lockPath, { recursive: true, mode: 0o700 });
  fs.writeFileSync(path.join(lockPath, 'owner.json'), `${JSON.stringify(owner)}\n`, { mode: 0o600 });
  if (ageMs > 0) {
    const timestamp = new Date(Date.now() - ageMs);
    fs.utimesSync(lockPath, timestamp, timestamp);
  }
}

function readOwner(lockPath) {
  return JSON.parse(fs.readFileSync(path.join(lockPath, 'owner.json'), 'utf8'));
}

function runPackageSetup(wrapper, env) {
  return new Promise((resolve, reject) => {
    const child = spawn(process.execPath, [wrapper, '--package-setup'], {
      env: { ...process.env, ...env },
      stdio: 'ignore',
      windowsHide: true,
    });
    child.once('error', reject);
    child.once('exit', (code, signal) => {
      if (signal) reject(new Error(`package setup terminated by ${signal}`));
      else resolve(code);
    });
  });
}

(async () => {
  const modulePath = path.resolve(__dirname, '..', 'bin', 'package-setup-lock.mjs');
  const { acquireSetupLock, releaseSetupLock } = await import(pathToFileURL(modulePath));

  const normalLock = path.join(temporary, 'normal.lock');
  const normalGeneration = acquireSetupLock(normalLock, { generation: 'normal-generation' });
  assert.equal(normalGeneration, 'normal-generation');
  assert.deepEqual(readOwner(normalLock).generation, normalGeneration);
  assert.equal(releaseSetupLock(normalLock, normalGeneration), true);
  assert.equal(fs.existsSync(normalLock), false);

  const publicationLock = path.join(temporary, 'publication.lock');
  const displacedLock = path.join(temporary, 'publication.displaced');
  const publishedReplacement = {
    pid: process.pid,
    generation: 'published-replacement',
    startedAt: new Date().toISOString(),
  };
  let publicationRaceInjected = false;
  const lostPublication = acquireSetupLock(publicationLock, {
    generation: 'lost-publication',
    isProcessAlive: () => true,
    shouldContinue: () => false,
    sleep: () => {},
    beforeOwnerWrite: () => {
      if (publicationRaceInjected) return;
      fs.renameSync(publicationLock, displacedLock);
      writeOwner(publicationLock, publishedReplacement);
      publicationRaceInjected = true;
    },
  });
  assert.equal(lostPublication, null);
  assert.equal(readOwner(publicationLock).generation, publishedReplacement.generation,
    'owner publication must not overwrite a replacement generation');

  // Five-party schedule: an original stale owner is removed by one reclaimer;
  // a second, delayed observer has already published its intent; fresh owner B
  // creates canonical; that observer moves B; then contender C takes canonical
  // before B can be restored. B must wait on the intent and never proceed, so C
  // is the only generation that can own setup after the observer withdraws.
  const fencedLock = path.join(temporary, 'five-party.lock');
  const displacedFreshLock = path.join(temporary, 'five-party.displaced');
  const intentDirectory = `${fencedLock}.reclaim-intents`;
  const delayedIntent = path.join(intentDirectory, 'delayed-observer.json');
  const contenderC = {
    pid: process.pid,
    generation: 'contender-c',
    startedAt: new Date().toISOString(),
  };
  let fenceScheduleRan = false;
  const displacedGeneration = acquireSetupLock(fencedLock, {
    generation: 'fresh-owner-b',
    isProcessAlive: () => true,
    shouldContinue: () => false,
    sleep: () => {},
    beforeOwnerWrite: () => {
      fs.mkdirSync(intentDirectory, { recursive: true, mode: 0o700 });
      fs.writeFileSync(delayedIntent, `${JSON.stringify({
        pid: process.pid,
        generation: 'delayed-observer',
        startedAt: new Date().toISOString(),
      })}\n`);
    },
    whileWaitingForReclaimers: () => {
      if (fenceScheduleRan) return;
      fs.renameSync(fencedLock, displacedFreshLock);
      writeOwner(fencedLock, contenderC);
      fs.unlinkSync(delayedIntent);
      fenceScheduleRan = true;
    },
  });
  assert.equal(fenceScheduleRan, true);
  assert.equal(displacedGeneration, null,
    'a displaced fresh owner must not proceed after losing canonical');
  assert.equal(readOwner(fencedLock).generation, contenderC.generation,
    'the third contender must remain the sole canonical owner');

  const reclaimLock = path.join(temporary, 'reclaim.lock');
  const staleOwner = { pid: 99999999, generation: 'stale-generation', startedAt: '2020-01-01T00:00:00.000Z' };
  const freshOwner = { pid: process.pid, generation: 'fresh-generation', startedAt: new Date().toISOString() };
  writeOwner(reclaimLock, staleOwner, 10_000);
  let replacedDuringReclaim = false;
  const reclaimedGeneration = acquireSetupLock(reclaimLock, {
    generation: 'observer-generation',
    staleGraceMs: 1,
    isProcessAlive: () => false,
    shouldContinue: () => false,
    sleep: () => {},
    beforeReclaimRename: () => {
      fs.rmSync(reclaimLock, { recursive: true, force: true });
      writeOwner(reclaimLock, freshOwner);
      replacedDuringReclaim = true;
    },
  });
  assert.equal(replacedDuringReclaim, true);
  assert.equal(reclaimedGeneration, null);
  assert.equal(readOwner(reclaimLock).generation, freshOwner.generation,
    'a stale observer must restore rather than delete a newer generation');

  const releaseLock = path.join(temporary, 'release.lock');
  const ownedGeneration = 'owned-generation';
  writeOwner(releaseLock, { pid: process.pid, generation: ownedGeneration, startedAt: new Date().toISOString() });
  const replacementOwner = { pid: process.pid, generation: 'replacement-generation', startedAt: new Date().toISOString() };
  const released = releaseSetupLock(releaseLock, ownedGeneration, {
    beforeReleaseRename: () => {
      fs.rmSync(releaseLock, { recursive: true, force: true });
      writeOwner(releaseLock, replacementOwner);
    },
  });
  assert.equal(released, false);
  assert.equal(readOwner(releaseLock).generation, replacementOwner.generation,
    'a releasing process must not delete a replacement generation');

  const legacyLock = path.join(temporary, 'legacy.lock');
  writeOwner(legacyLock, { pid: 99999998, startedAt: '2020-01-01T00:00:00.000Z' }, 10_000);
  const migratedGeneration = acquireSetupLock(legacyLock, {
    generation: 'migrated-generation',
    staleGraceMs: 1,
    isProcessAlive: () => false,
    sleep: () => {},
  });
  assert.equal(migratedGeneration, 'migrated-generation');
  assert.equal(readOwner(legacyLock).generation, migratedGeneration);
  assert.equal(releaseSetupLock(legacyLock, migratedGeneration), true);

  const fixture = path.join(temporary, 'failure-wave-fixture');
  const fixtureBin = path.join(fixture, 'bin');
  const fixtureConfig = path.join(temporary, 'failure-wave-config');
  const attemptsPath = path.join(temporary, 'failure-wave-attempts.txt');
  fs.mkdirSync(fixtureBin, { recursive: true });
  fs.copyFileSync(path.resolve(__dirname, '..', 'bin', 'claudex-package.mjs'), path.join(fixtureBin, 'claudex-package.mjs'));
  fs.copyFileSync(modulePath, path.join(fixtureBin, 'package-setup-lock.mjs'));
  fs.writeFileSync(path.join(fixture, 'package.json'), JSON.stringify({
    name: 'claudex-lock-test',
    version: '9.9.9',
    type: 'module',
  }));
  if (process.platform === 'win32') {
    fs.writeFileSync(path.join(fixture, 'install.ps1'), [
      "Add-Content -LiteralPath $env:CLAUDEX_TEST_ATTEMPTS -Value 'attempt'",
      'Start-Sleep -Milliseconds 2000',
      'exit 23',
      '',
    ].join('\r\n'));
  } else {
    fs.writeFileSync(path.join(fixture, 'install.sh'), [
      '#!/usr/bin/env bash',
      'set -euo pipefail',
      "printf 'attempt\\n' >> \"$CLAUDEX_TEST_ATTEMPTS\"",
      'sleep 2',
      'exit 23',
      '',
    ].join('\n'));
  }
  const wrapper = path.join(fixtureBin, 'claudex-package.mjs');
  const failureEnvironment = {
    CLAUDEX_CONFIG_DIR: fixtureConfig,
    CLAUDEX_INSTALL_METHOD: 'homebrew',
    CLAUDEX_TEST_ATTEMPTS: attemptsPath,
  };
  const waveStatuses = await Promise.all(Array.from(
    { length: 5 },
    () => runPackageSetup(wrapper, failureEnvironment),
  ));
  assert.deepEqual(waveStatuses, [23, 23, 23, 23, 23]);
  assert.equal(fs.readFileSync(attemptsPath, 'utf8').trim().split(/\r?\n/).length, 1,
    'concurrent waiters must share one failed installer attempt');

  const retryStatus = await runPackageSetup(wrapper, failureEnvironment);
  assert.equal(retryStatus, 23);
  assert.equal(fs.readFileSync(attemptsPath, 'utf8').trim().split(/\r?\n/).length, 2,
    'a later invocation must be allowed to start a new failure wave');

  // Wrapper setup runs after every brew or scoop upgrade, often offline. Its
  // installer must not run the live network doctor, whose failure would
  // block every launch (even --version and native mode) without a marker.
  const serviceFixture = path.join(temporary, 'service-fixture');
  const serviceBin = path.join(serviceFixture, 'bin');
  const serviceConfig = path.join(temporary, 'service-config');
  const serviceRecord = path.join(temporary, 'service-record.txt');
  fs.mkdirSync(serviceBin, { recursive: true });
  fs.copyFileSync(path.resolve(__dirname, '..', 'bin', 'claudex-package.mjs'), path.join(serviceBin, 'claudex-package.mjs'));
  fs.copyFileSync(modulePath, path.join(serviceBin, 'package-setup-lock.mjs'));
  fs.writeFileSync(path.join(serviceFixture, 'package.json'), JSON.stringify({ name: 'claudex-service-test', version: '9.9.8', type: 'module' }));
  if (process.platform === 'win32') {
    fs.writeFileSync(path.join(serviceFixture, 'install.ps1'), [
      "Set-Content -LiteralPath $env:CLAUDEX_TEST_SERVICE_RECORD -Value ('skip=' + $env:CLAUDEX_SKIP_SERVICE_START)",
      "if ($env:CLAUDEX_SKIP_SERVICE_START -ne '1') { [Console]::Error.WriteLine('live doctor failed'); exit 41 }",
      'exit 0',
      '',
    ].join('\r\n'));
  } else {
    fs.writeFileSync(path.join(serviceFixture, 'install.sh'), [
      '#!/usr/bin/env bash',
      "printf 'skip=%s\\n' \"${CLAUDEX_SKIP_SERVICE_START:-}\" > \"$CLAUDEX_TEST_SERVICE_RECORD\"",
      "[[ \"${CLAUDEX_SKIP_SERVICE_START:-}\" == 1 ]] || { echo 'live doctor failed' >&2; exit 41; }",
      '',
    ].join('\n'));
  }
  const serviceEnvironment = { ...process.env };
  delete serviceEnvironment.CLAUDEX_SKIP_SERVICE_START;
  Object.assign(serviceEnvironment, {
    CLAUDEX_CONFIG_DIR: serviceConfig,
    CLAUDEX_INSTALL_METHOD: process.platform === 'win32' ? 'scoop' : 'homebrew',
    CLAUDEX_TEST_SERVICE_RECORD: serviceRecord,
  });
  const serviceStatus = await new Promise((resolve, reject) => {
    const child = spawn(process.execPath, [path.join(serviceBin, 'claudex-package.mjs'), '--package-setup'], {
      env: serviceEnvironment, stdio: 'ignore', windowsHide: true,
    });
    child.once('error', reject);
    child.once('exit', (code) => resolve(code));
  });
  assert.equal(fs.readFileSync(serviceRecord, 'utf8').trim(), 'skip=1',
    'package setup must not start the live compatibility check');
  assert.equal(serviceStatus, 0, 'package setup failed when the live compatibility check would fail');
  assert.equal(JSON.parse(fs.readFileSync(path.join(serviceConfig, 'package-manager.json'), 'utf8')).version, '9.9.8',
    'package setup did not write its completion marker');

  // An owner waiting on an active reclaim intent that hits its deadline must
  // release its own lock instead of leaving an orphaned live-PID lock behind.
  const timeoutLock = path.join(temporary, 'timeout-release.lock');
  const timeoutIntentDir = `${timeoutLock}.reclaim-intents`;
  let clock = 1_000_000;
  const timedOutGen = acquireSetupLock(timeoutLock, {
    generation: 'timeout-owner',
    timeoutMs: 100,
    pollMs: 60,
    now: () => clock,
    sleep: (ms) => { clock += ms; },
    isProcessAlive: () => true,
    beforeOwnerWrite: () => {
      fs.mkdirSync(timeoutIntentDir, { recursive: true, mode: 0o700 });
      fs.writeFileSync(path.join(timeoutIntentDir, `${process.pid}.blocker.json`),
        `${JSON.stringify({ pid: process.pid, generation: 'blocker', startedAt: new Date(clock).toISOString() })}\n`);
    },
  });
  assert.equal(timedOutGen, null, 'timed-out acquisition must return null');
  assert.equal(fs.existsSync(timeoutLock), false, 'timed-out owner must release its own lock directory');

  // A waiter observing a live owner must not publish reclaim-intent churn on
  // every poll tick.
  const liveLock = path.join(temporary, 'live-peek.lock');
  writeOwner(liveLock, { pid: process.pid, generation: 'live-holder', startedAt: new Date().toISOString() });
  let livePolls = 0;
  const liveWait = acquireSetupLock(liveLock, {
    generation: 'live-waiter',
    staleGraceMs: 60_000,
    isProcessAlive: () => true,
    shouldContinue: () => { livePolls += 1; return livePolls < 3; },
    sleep: () => {},
  });
  assert.equal(liveWait, null);
  assert.equal(fs.existsSync(`${liveLock}.reclaim-intents`), false,
    'live waiter must not create reclaim-intents while holder is alive and fresh');

  // A leftover intent file matching attempt 1 must not deadlock later retries.
  const retryLock = path.join(temporary, 'retry-intent.lock');
  const retryIntentDir = `${retryLock}.reclaim-intents`;
  writeOwner(retryLock, { pid: 99999997, generation: 'dead-holder', startedAt: '2020-01-01T00:00:00.000Z' }, 10_000);
  fs.mkdirSync(retryIntentDir, { recursive: true, mode: 0o700 });
  const preExistingIntent = path.join(retryIntentDir, `${process.pid}.retry-gen.1.json`);
  fs.writeFileSync(preExistingIntent, `${JSON.stringify({ pid: 99999996, generation: 'stale-intent', startedAt: '2020-01-01T00:00:00.000Z' })}\n`);
  const oldTime = new Date(Date.now() - 10_000);
  fs.utimesSync(preExistingIntent, oldTime, oldTime);
  const recoveredGen = acquireSetupLock(retryLock, {
    generation: 'retry-gen',
    staleGraceMs: 1,
    isProcessAlive: (pid) => pid === process.pid,
    sleep: () => {},
  });
  assert.equal(recoveredGen, 'retry-gen', 'monotonically numbered intent retry must recover past a conflicting intent file');
  assert.equal(releaseSetupLock(retryLock, recoveredGen), true);

  fs.rmSync(temporary, { recursive: true, force: true });
  process.stdout.write('package setup lock tests passed\n');
})().catch((error) => {
  fs.rmSync(temporary, { recursive: true, force: true });
  console.error(error);
  process.exitCode = 1;
});
