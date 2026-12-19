#!/usr/bin/env node
'use strict';

// Allow launchers to skip a separate pre-flight `node --version` spawn on the
// happy path while still reporting a clear compatibility error on Node < 18.
if (Number(String(process.versions.node || '0').split('.')[0]) < 18) {
  process.stderr.write('claudex skill bridge: Node.js 18 or newer is required\n');
  process.exit(78);
}

const fs = require('fs');
const os = require('os');
const path = require('path');
const crypto = require('crypto');

const BRIDGE_SCHEMA = 3;
const BRIDGE_FORMAT = 'skills-v8-stable-snapshots-20261214';
const MAX_FILES = 4096;
const MAX_FILE_BYTES = 16 * 1024 * 1024;
const MAX_TREE_BYTES = 64 * 1024 * 1024;
const MAX_DEPTH = 32;
// One published generation holds every bridged skill, so it has its own,
// larger bounds. Skills that would exceed them are left out in precedence
// order with a warning instead of failing the launch.
const MAX_GENERATION_FILES = 32768;
const MAX_GENERATION_BYTES = 512 * 1024 * 1024;
// Room kept for the manifest, plugin manifests, and the reference hook.
const GENERATION_RESERVED_FILES = 64;
const GENERATION_RESERVED_BYTES = 4 * 1024 * 1024;
// Adapting SKILL.md frontmatter can grow it slightly.
const GENERATION_SKILL_SLACK_BYTES = 4096;
// Codex scans ordinary skill roots recursively to this depth and skips hidden
// folders below the root (codex-rs ext/skills loader/discovery.rs).
const CODEX_SKILL_SCAN_DEPTH = 6;
const CODEX_SKILL_SCAN_DIRECTORIES = 2000;
const MAX_GENERATIONS_PER_PROJECT = 8;
const MAX_TOTAL_GENERATIONS = 256;
const MAX_STAGE_DIRECTORIES = 8;
const STALE_STAGE_MS = 24 * 60 * 60 * 1000;
// A staging folder younger than this may belong to a launch that is still
// writing it, so the count limit never removes it.
const ACTIVE_STAGE_MS = 60 * 60 * 1000;
// Every launch refreshes the timestamp of the generation it uses. Nothing
// tracks live sessions, so a generation used within this window is retained
// even beyond the per-project count limit.
const RECENT_GENERATION_MS = 24 * 60 * 60 * 1000;
const STALE_GC_LOCK_MS = 10 * 60 * 1000;
const FILE_FINGERPRINT_VERSION = 4;
const RACY_CLEAN_MS = 2000;
const DIGEST_CACHE_MAX_ENTRIES = 50000;
const DIGEST_CACHE_PRUNE_TARGET = 40000;
const TOUCH_GENERATION_INTERVAL_MS = 60 * 60 * 1000;
const DEFAULT_MAX_INSTRUCTION_BYTES = 32 * 1024;
const MAX_WARNING_COUNT = 128;
const MAX_WARNING_BYTES = 2048;
const SCOPE_PROJECT = 'project';
const SCOPE_GLOBAL_ONLY = 'global-only';
const isWindows = process.platform === 'win32';
const home = path.resolve(isWindows
  ? (process.env.USERPROFILE || os.homedir())
  : (process.env.HOME || os.homedir()));
function expandHome(value) {
  const text = String(value || '');
  return text === '~' ? home : text.startsWith(`~${path.sep}`) || text.startsWith('~/') || text.startsWith('~\\')
    ? path.join(home, text.slice(2)) : text;
}
const configDir = path.resolve(expandHome(process.env.CLAUDEX_CONFIG_DIR || path.join(home, '.config', 'claudex')));
const claudeHome = path.resolve(expandHome(process.env.CLAUDEX_CLAUDE_CONFIG_DIR || path.join(home, '.claude')));
const codexHome = path.resolve(expandHome(process.env.CODEX_HOME || path.join(home, '.codex')));
const bridgeEnabled = (process.env.CLAUDEX_SKILL_BRIDGE || 'on') !== 'off';
const pluginEnabled = (process.env.CLAUDEX_SKILL_PLUGINS || 'on') !== 'off';
const dollarReferencesEnabled = (process.env.CLAUDEX_SKILL_DOLLAR_REFERENCES || 'on') !== 'off';
const instructionBridgeEnabled = (process.env.CLAUDEX_INSTRUCTION_BRIDGE || 'on') !== 'off';

class SourceChangedError extends Error { }

function existsDirectory(candidate) {
  try { return fs.statSync(candidate).isDirectory(); } catch { return false; }
}

function existsFile(candidate) {
  try { return fs.statSync(candidate).isFile(); } catch { return false; }
}

// Codex ignores a SKILL.md that is itself a symbolic link (codex-rs
// exec-server local_file_system.rs); a linked skill folder still counts.
function existsRegularFile(candidate) {
  try { return fs.lstatSync(candidate).isFile(); } catch { return false; }
}

function readJson(candidate, fallback) {
  try {
    const value = JSON.parse(fs.readFileSync(candidate, 'utf8'));
    return value === null ? fallback : value;
  } catch { return fallback; }
}

let digestCache;
let digestCacheDirty = false;
let runCanonicalCache = null;
let runTextFileCache = null;
let runTomlCache = null;
let runClaudeSettingsLayerCache = null;

function resetRunCaches() {
  runCanonicalCache = new Map();
  runTextFileCache = new Map();
  runTomlCache = new Map();
  runClaudeSettingsLayerCache = new Map();
}

function readCachedTextFile(file) {
  const key = path.resolve(file);
  if (runTextFileCache && runTextFileCache.has(key)) return runTextFileCache.get(key);
  let value = null;
  try { value = fs.readFileSync(key, 'utf8'); } catch { value = null; }
  if (runTextFileCache) runTextFileCache.set(key, value);
  return value;
}

function ensureDigestCacheLoaded() {
  if (!digestCache) {
    const loaded = readJson(path.join(configDir, 'skill-bridge', 'digest-cache.json'), {});
    digestCache = loaded && typeof loaded === 'object' && !Array.isArray(loaded) ? loaded : {};
  }
  return digestCache;
}

function fileStamp(stat) {
  return [FILE_FINGERPRINT_VERSION, stat.size, stat.mtimeMs, stat.ctimeMs, stat.ino || 0, stat.mode & 0o777].join(':');
}

function statIsRacyClean(stat, now = Date.now()) {
  const latest = Math.max(stat.mtimeMs || 0, stat.ctimeMs || 0);
  return now - latest > RACY_CLEAN_MS && latest <= now + 1000;
}

function cachedFileFingerprint(file, stat, knownCanonical = null) {
  const cache = ensureDigestCacheLoaded();
  const key = knownCanonical || canonical(file);
  const stamp = fileStamp(stat);
  const now = Date.now();
  const racyClean = statIsRacyClean(stat, now);
  const cached = cache[key];
  if (racyClean && cached && cached.stamp === stamp &&
      typeof cached.digest === 'string' && typeof cached.sensitive === 'boolean') {
    if (!cached.lastUsed || now - cached.lastUsed > 60 * 60 * 1000) {
      cached.lastUsed = now;
    }
    return cached;
  }
  const bytes = fs.readFileSync(file);
  if (bytes.length !== stat.size) throw new SourceChangedError(`skill changed while reading: ${file}`);
  const record = {
    ...(cached && cached.stamp === stamp ? cached : {}),
    stamp,
    digest: crypto.createHash('sha256').update(bytes).digest('hex'),
    sensitive: sensitiveContent(bytes),
    lastUsed: now,
  };
  if (racyClean) {
    cache[key] = record;
    digestCacheDirty = true;
  }
  return record;
}

function cachedPublishedDigest(file, stat, knownCanonical = null) {
  const cache = ensureDigestCacheLoaded();
  const key = knownCanonical || file;
  const stamp = fileStamp(stat);
  const now = Date.now();
  const cached = cache[key];
  if (cached && cached.stamp === stamp && typeof cached.digest === 'string' && statIsRacyClean(stat, now)) {
    return cached.digest;
  }
  const bytes = fs.readFileSync(file);
  if (bytes.length !== stat.size) throw new SourceChangedError(`published file changed while reading: ${file}`);
  const digest = crypto.createHash('sha256').update(bytes).digest('hex');
  if (statIsRacyClean(stat, now)) {
    cache[key] = { stamp, digest, lastUsed: now };
    digestCacheDirty = true;
  }
  return digest;
}

function readBoundedUtf8(file, maxBytes, options = {}) {
  let linkStat;
  try { linkStat = fs.lstatSync(file); }
  catch (error) { return { ok: false, missing: true, error }; }
  const resolved = linkStat.isSymbolicLink() ? canonical(file) : canonical(file);
  if (options.boundary && !isWithin(resolved, options.boundary)) {
    return { ok: false, reason: 'boundary', resolved };
  }
  if (options.checkSensitive && (sensitivePath(file) || sensitivePath(resolved))) {
    return { ok: false, reason: 'sensitive', resolved };
  }
  let stat = linkStat;
  if (linkStat.isSymbolicLink()) {
    try { stat = fs.statSync(resolved); }
    catch (error) { return { ok: false, missing: true, error }; }
  }
  if (!stat.isFile()) return { ok: false, reason: 'not-file', resolved };
  if (stat.size > maxBytes) return { ok: false, reason: 'size', size: stat.size, resolved };
  try {
    const bytes = fs.readFileSync(resolved);
    if (bytes.length !== stat.size) throw new SourceChangedError(`file changed while reading: ${file}`);
    return { ok: true, text: bytes.toString('utf8'), bytes, stat, resolved };
  } catch (error) {
    if (error instanceof SourceChangedError) throw error;
    return { ok: false, error, resolved };
  }
}

function sleepSyncMs(ms) {
  try {
    const shared = new Int32Array(new SharedArrayBuffer(4));
    Atomics.wait(shared, 0, 0, ms);
  } catch {
    const end = Date.now() + ms;
    while (Date.now() < end) { /* bounded fallback */ }
  }
}

function saveDigestCache() {
  if (!digestCacheDirty || !digestCache) return;
  const directory = path.join(configDir, 'skill-bridge');
  let temporary = '';
  try {
    const keys = Object.keys(digestCache);
    if (keys.length > DIGEST_CACHE_MAX_ENTRIES) {
      keys.sort((left, right) => (digestCache[right].lastUsed || 0) - (digestCache[left].lastUsed || 0));
      const pruned = {};
      for (let i = 0; i < DIGEST_CACHE_PRUNE_TARGET; i += 1) pruned[keys[i]] = digestCache[keys[i]];
      digestCache = pruned;
    }
    fs.mkdirSync(directory, { recursive: true, mode: 0o700 });
    temporary = path.join(directory, `.digest-cache-${process.pid}-${crypto.randomBytes(4).toString('hex')}`);
    fs.writeFileSync(temporary, `${JSON.stringify(digestCache)}\n`, { mode: 0o600, flag: 'wx' });
    const destination = path.join(directory, 'digest-cache.json');
    fs.renameSync(temporary, destination);
    temporary = '';
    digestCacheDirty = false;
  } catch { }
  finally { if (temporary) fs.rmSync(temporary, { force: true }); }
}

// Ordinal UTF-16 comparison: aliases, snapshot signatures, and published
// inventories must not depend on the host locale's collation rules.
function compareOrdinal(left, right) {
  return left < right ? -1 : left > right ? 1 : 0;
}

function canonical(candidate) {
  const key = path.resolve(candidate);
  if (runCanonicalCache && runCanonicalCache.has(key)) return runCanonicalCache.get(key);
  let resolved;
  try { resolved = fs.realpathSync.native(key); } catch { resolved = key; }
  if (runCanonicalCache) runCanonicalCache.set(key, resolved);
  return resolved;
}

function isWithin(candidate, parent) {
  const relative = path.relative(canonical(parent), canonical(candidate));
  return relative === '' || (!relative.startsWith(`..${path.sep}`) && relative !== '..' && !path.isAbsolute(relative));
}

function safeName(value, fallback = 'skill') {
  let name = String(value || '').normalize('NFC').trim();
  name = name.replace(/[<>:"/\\|?*\u0000-\u001f\u007f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]/g, '-');
  name = name.replace(/[^\p{L}\p{N}._-]+/gu, '-').replace(/-+/g, '-');
  name = name.replace(/^[. -]+|[. -]+$/g, '').slice(0, 64) || fallback;
  if (/^(con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)/i.test(name)) name = `skill-${name}`.slice(0, 64);
  return name;
}

function safeWarning(value) {
  let warning = String(value || '').normalize('NFC')
    .replace(/[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]/g, '')
    .replace(/[\r\n\t]+/g, ' ').replace(/\s+/g, ' ').trim();
  if (Buffer.byteLength(warning, 'utf8') > MAX_WARNING_BYTES) {
    warning = Buffer.from(warning, 'utf8').subarray(0, MAX_WARNING_BYTES - 3).toString('utf8').replace(/\uFFFD$/, '') + '...';
  }
  return warning;
}

function boundedWarnings(values) {
  const result = [];
  const seen = new Set();
  for (const value of values || []) {
    const warning = safeWarning(value);
    if (!warning || seen.has(warning)) continue;
    seen.add(warning);
    if (result.length >= MAX_WARNING_COUNT) break;
    result.push(warning);
  }
  return result;
}

function skillAlias(value, fallback = 'skill') {
  let name = String(value || '').normalize('NFKD').toLowerCase();
  name = name.replace(/[^a-z0-9]+/g, '-').replace(/-+/g, '-').replace(/^-|-$/g, '').slice(0, 64);
  name = name || safeName(fallback).toLowerCase().replace(/[^a-z0-9-]/g, '-') || 'skill';
  if (/^(?:con|prn|aux|nul|com[1-9]|lpt[1-9])(?:-|$)/i.test(name)) name = `skill-${name}`.slice(0, 64);
  return name;
}

function safeCacheSegment(value) {
  if (typeof value !== 'string' || value.length === 0 || value === '.' || value === '..') return null;
  if (value.includes('/') || value.includes('\\') || value.includes('\0')) return null;
  return value;
}

function findRepoRoot(start) {
  let cursor = path.resolve(start);
  while (true) {
    if (fs.existsSync(path.join(cursor, '.git'))) return cursor;
    const parent = path.dirname(cursor);
    if (parent === cursor) return path.resolve(start);
    cursor = parent;
  }
}

function ancestry(start, stop) {
  const result = [];
  let cursor = path.resolve(start);
  const boundary = path.resolve(stop);
  while (true) {
    result.push(cursor);
    if (cursor === boundary) return result;
    const parent = path.dirname(cursor);
    if (parent === cursor) return result;
    cursor = parent;
  }
}

function instructionAt(directory, boundary, scope, warnings, fallbackFilenames = []) {
  const names = scope === 'global' ? ['AGENTS.override.md', 'AGENTS.md']
    : ['AGENTS.override.md', 'AGENTS.md', ...fallbackFilenames];
  for (const name of names) {
    const candidate = path.join(directory, name);
    let linkStat;
    try { linkStat = fs.lstatSync(candidate); }
    catch { continue; }
    let resolved = candidate;
    let stat = linkStat;
    try {
      resolved = canonical(candidate);
      if (!isWithin(resolved, boundary)) {
        warnings.push(`Ignored Codex instruction symlink outside its ${scope} boundary: ${candidate}`);
        continue;
      }
      // A configured fallback name such as .env, or a harmless name linked to
      // a credential file, must never reach the model's instruction context.
      if (sensitivePath(candidate) || sensitivePath(resolved)) {
        warnings.push(`Ignored Codex instruction file that may contain credentials: ${candidate}`);
        continue;
      }
      if (linkStat.isSymbolicLink()) stat = fs.statSync(resolved);
      if (!stat.isFile()) {
        warnings.push(`Ignored unsupported Codex instruction file: ${candidate}`);
        continue;
      }
      if (stat.size > MAX_FILE_BYTES) {
        warnings.push(`Ignored Codex instruction file larger than ${MAX_FILE_BYTES} bytes: ${candidate}`);
        continue;
      }
      const cache = ensureDigestCacheLoaded();
      const stamp = fileStamp(stat);
      const now = Date.now();
      const cached = cache[resolved];
      let digest;
      let sensitive;
      let renderedSize;
      if (cached && cached.stamp === stamp && typeof cached.digest === 'string'
          && typeof cached.renderedSize === 'number' && typeof cached.sensitive === 'boolean'
          && statIsRacyClean(stat, now)) {
        digest = cached.digest;
        sensitive = cached.sensitive;
        renderedSize = cached.renderedSize;
      } else {
        const bytes = fs.readFileSync(resolved);
        if (bytes.length !== stat.size) throw new SourceChangedError(`Codex instructions changed while reading: ${candidate}`);
        sensitive = sensitiveContent(bytes);
        digest = crypto.createHash('sha256').update(bytes).digest('hex');
        renderedSize = Buffer.byteLength(bytes.toString('utf8').trim(), 'utf8');
        if (statIsRacyClean(stat, now)) {
          cache[resolved] = { ...(cached && cached.stamp === stamp ? cached : {}), stamp, digest, sensitive, renderedSize, lastUsed: now };
          digestCacheDirty = true;
        }
      }
      if (sensitive) {
        warnings.push(`Ignored Codex instruction file containing material that resembles a private key: ${candidate}`);
        continue;
      }
      if (renderedSize === 0) continue;
      return {
        scope, directory: path.resolve(directory), name, source: path.resolve(candidate), realSource: resolved,
        size: stat.size, digest, renderedSize,
      };
    } catch (error) {
      if (error instanceof SourceChangedError) throw error;
      warnings.push(`Could not read Codex instruction file ${candidate}: ${error.message}`);
    }
  }
  return null;
}

function discoverInstructions(projectDir, repoRoot, warnings, config = effectiveCodexProjectConfig(projectDir, repoRoot), globalOnly = false) {
  if (!instructionBridgeEnabled) return {
    files: [], signature: 'off', renderedBytes: 0, truncated: false,
    maxBytes: config.projectDocMaxBytes, fallbackFilenames: config.fallbackFilenames,
    projectTrusted: config.projectTrusted,
  };
  const files = [];
  const global = instructionAt(codexHome, codexHome, 'global', warnings);
  if (global) files.push(global);
  const projectAllowed = !config.projectTrusted || config.projectTrusted.active !== 'untrusted';
  if (!globalOnly && !projectAllowed) {
    warnings.push('Codex marks this project untrusted, so its AGENTS.md instructions were not bridged.');
  }
  if (!globalOnly && projectAllowed) {
    for (const directory of ancestry(projectDir, repoRoot).reverse()) {
      const project = instructionAt(directory, repoRoot, 'project', warnings, config.fallbackFilenames);
      if (project) files.push(project);
    }
  }

  let renderedBytes = 0;
  let truncated = false;
  let remaining = config.projectDocMaxBytes;
  let hasContent = false;
  // Match Codex's forward concatenation contract exactly: global first, then
  // repository root toward the current directory, stopping at the byte cap.
  for (const file of files) {
    const separatorBytes = hasContent ? 2 : 0;
    const available = Math.max(0, remaining - separatorBytes);
    file.includedBytes = Math.min(file.renderedSize, available);
    file.truncated = file.includedBytes < file.renderedSize;
    if (file.includedBytes > 0) {
      renderedBytes += separatorBytes + file.includedBytes;
      remaining -= separatorBytes + file.includedBytes;
      hasContent = true;
    }
    if (file.truncated || file.includedBytes === 0) truncated = true;
  }
  if (truncated) warnings.push(`Codex instructions exceeded ${config.projectDocMaxBytes} bytes and were truncated in the compatibility snapshot.`);
  const signature = crypto.createHash('sha256').update(JSON.stringify({
    files: files.map((file) => ({
      scope: file.scope, source: file.realSource, size: file.size, digest: file.digest,
      renderedSize: file.renderedSize, includedBytes: file.includedBytes,
    })),
    maxBytes: config.projectDocMaxBytes,
    fallbackFilenames: config.fallbackFilenames,
    projectTrusted: config.projectTrusted,
  })).digest('hex');
  return {
    files, signature, renderedBytes, truncated, maxBytes: config.projectDocMaxBytes,
    fallbackFilenames: config.fallbackFilenames, projectTrusted: config.projectTrusted,
  };
}

function decodeQuotedScalar(raw) {
  const value = String(raw || '').trim();
  if (value.startsWith('"')) {
    let escaped = false;
    for (let index = 1; index < value.length; index += 1) {
      const character = value[index];
      if (escaped) { escaped = false; continue; }
      if (character === '\\') { escaped = true; continue; }
      if (character === '"') {
        const trailing = value.slice(index + 1).trim();
        if (!trailing || trailing.startsWith('#')) {
          const token = value.slice(0, index + 1);
          try { return JSON.parse(token); } catch { return token.slice(1, -1); }
        }
        break;
      }
    }
  }
  if (value.startsWith("'")) {
    for (let index = 1; index < value.length; index += 1) {
      if (value[index] === "'") {
        if (value[index + 1] === "'") { index += 1; continue; }
        const trailing = value.slice(index + 1).trim();
        if (!trailing || trailing.startsWith('#')) {
          return value.slice(1, index).replace(/''/g, "'");
        }
        break;
      }
    }
  }
  const comment = value.search(/[ \t]#/);
  return (comment >= 0 ? value.slice(0, comment) : value).trim();
}

// Fence lines may carry trailing spaces or tabs, and the block may be empty.
// Rewritten documents use a normalized opening fence without that padding.
function frontmatter(markdown) {
  const match = String(markdown).match(/^(\uFEFF?---)[ \t]*(\r?\n)(?:([\s\S]*?)(\r?\n))?---[ \t]*(\r?\n|$)/);
  if (!match) return null;
  return {
    open: match[1], eol: match[2], body: match[3] || '', closePrefix: match[4] || '', closeEol: match[5],
    full: match[0], rest: markdown.slice(match[0].length),
  };
}

function yamlTopLevelScalar(markdown, key) {
  const parsed = frontmatter(markdown);
  if (!parsed) return null;
  const expected = String(key).toLowerCase();
  const lines = parsed.body.split(/\r?\n/);
  for (let index = 0; index < lines.length; index += 1) {
    const entry = yamlMappingEntry(lines[index]);
    if (!entry || entry.indent !== 0 || entry.key.toLowerCase() !== expected) continue;
    const scalar = entry.value.trimStart();
    if (/^[|>][+-]?(?:\d)?(?:\s*(?:#.*)?)?$/.test(scalar)) {
      const folded = scalar[0] === '>';
      const collected = [];
      let blockIndent = null;
      for (let cursor = index + 1; cursor < lines.length; cursor += 1) {
        const next = lines[cursor];
        if (next.trim() === '') { collected.push(''); continue; }
        const indentMatch = next.match(/^( +)/);
        if (!indentMatch) break;
        if (blockIndent === null) blockIndent = indentMatch[1].length;
        if (indentMatch[1].length < blockIndent) break;
        collected.push(next.slice(blockIndent));
      }
      const joined = folded ? collected.join(' ').trim() : collected.join('\n').trim();
      return joined || null;
    }
    if (!scalar) {
      const collected = [];
      for (let cursor = index + 1; cursor < lines.length; cursor += 1) {
        const next = lines[cursor];
        if (next.trim() === '') { if (collected.length) break; continue; }
        if (!/^[ \t]/.test(next)) break;
        collected.push(next.trim());
      }
      if (!collected.length) return null;
      const decoded = decodeQuotedScalar(collected.join(' '));
      return decoded || null;
    }
    const decoded = decodeQuotedScalar(scalar);
    return decoded || null;
  }
  return null;
}

function replaceFrontmatterField(markdown, key, value) {
  const parsed = frontmatter(markdown);
  if (!parsed) return markdown;
  const line = `${key}: ${value}`;
  const lines = parsed.body.split(/\r?\n/);
  const index = lines.findIndex((entry) => {
    const mapping = yamlMappingEntry(entry);
    return mapping && mapping.indent === 0 && mapping.key.toLowerCase() === String(key).toLowerCase();
  });
  if (index >= 0) {
    const scalar = yamlMappingEntry(lines[index]).value.trim();
    // A top-level value continues on every following line that is indented
    // (plain, quoted, and block scalars alike), and an empty value may also
    // own a block sequence at column zero. Replace all of it so no orphan
    // continuation line is left behind as invalid YAML.
    let end = index + 1;
    let last = index;
    while (end < lines.length) {
      const next = lines[end];
      if (next.trim() === '') { end++; continue; }
      if (/^[ \t]/.test(next) || (scalar === '' && /^-(?:[ \t]|$)/.test(next))) { last = end; end++; continue; }
      break;
    }
    lines.splice(index, last - index + 1, line);
  } else lines.unshift(line);
  const body = lines.join(parsed.eol);
  return `${parsed.open}${parsed.eol}${body}${parsed.closePrefix}---${parsed.closeEol}${parsed.rest}`;
}

function yamlMappingEntry(line) {
  const text = String(line || '');
  const indentMatch = text.match(/^ */);
  const indent = indentMatch ? indentMatch[0].length : 0;
  let quote = null;
  let escaped = false;
  for (let index = indent; index < text.length; index += 1) {
    const character = text[index];
    if (escaped) { escaped = false; continue; }
    if (quote === '"' && character === '\\') { escaped = true; continue; }
    if (quote) { if (character === quote) quote = null; continue; }
    if (character === '"' || character === "'") { quote = character; continue; }
    if (character !== ':') continue;
    const rawKey = text.slice(indent, index).trim();
    if (!rawKey) return null;
    let decoded = rawKey;
    if ((rawKey.startsWith('"') && rawKey.endsWith('"')) || (rawKey.startsWith("'") && rawKey.endsWith("'"))) {
      decoded = decodeQuotedScalar(rawKey);
    }
    if (typeof decoded !== 'string') return null;
    return { indent, key: decoded, value: text.slice(index + 1) };
  }
  return null;
}

function setFrontmatterField(markdown, key, value) {
  if (!frontmatter(markdown)) return `---\n${key}: ${value}\n---\n\n${markdown}`;
  return replaceFrontmatterField(markdown, key, value);
}

// Codex names a skill by its frontmatter `name`, or by its folder when the
// name is missing or blank, and rejects names over 64 characters
// (codex-rs skills/src/parser.rs). A description is required.
const CODEX_SKILL_NAME_MAX = 64;
function codexSkillIdentity(markdown, folderName) {
  const name = yamlTopLevelScalar(markdown, 'name') || String(folderName || '');
  const description = yamlTopLevelScalar(markdown, 'description');
  if (!name || !description) return { valid: false, reason: 'Codex skills require description frontmatter' };
  if ([...name].length > CODEX_SKILL_NAME_MAX || /[\u0000-\u001f/\\]/.test(name)) return { valid: false, reason: `Codex skill name is invalid: ${name}` };
  return { valid: true, name, description };
}

function tomlString(raw) {
  const value = String(raw || '').trim();
  if (value.startsWith('"')) {
    const match = value.match(/^"(?:\\.|[^"\\])*"/);
    if (!match) return null;
    try { return JSON.parse(match[0]); } catch { return null; }
  }
  if (value.startsWith("'")) {
    const end = value.indexOf("'", 1);
    return end < 0 ? null : value.slice(1, end);
  }
  return null;
}

function tomlKey(raw) {
  const value = String(raw || '').trim();
  return value.startsWith('"') || value.startsWith("'") ? tomlString(value) : /^[A-Za-z0-9_-]+$/.test(value) ? value : null;
}

function splitTomlDottedKey(raw) {
  const parts = [];
  let start = 0;
  let quote = null;
  let escaped = false;
  const text = String(raw || '').trim();
  for (let index = 0; index <= text.length; index += 1) {
    const character = text[index];
    if (escaped) { escaped = false; continue; }
    if (quote === '"' && character === '\\') { escaped = true; continue; }
    if (quote) { if (character === quote) quote = null; continue; }
    if (character === '"' || character === "'") { quote = character; continue; }
    if (character !== '.' && index !== text.length) continue;
    const part = tomlKey(text.slice(start, index));
    if (part === null) return null;
    parts.push(part);
    start = index + 1;
  }
  return parts;
}

function stripTomlComment(raw) {
  let quote = null;
  let escaped = false;
  const text = String(raw || '');
  let result = '';
  let comment = false;
  for (let index = 0; index < text.length; index += 1) {
    const character = text[index];
    if (comment) {
      if (character === '\n') { comment = false; result += character; }
      continue;
    }
    if (escaped) { escaped = false; result += character; continue; }
    if (quote === '"' && character === '\\') { escaped = true; result += character; continue; }
    if (quote) { if (character === quote) quote = null; result += character; continue; }
    if (character === '"' || character === "'") { quote = character; result += character; continue; }
    if (character === '#') { comment = true; continue; }
    result += character;
  }
  return result.trim();
}

function tomlAssignment(line) {
  let quote = null;
  let escaped = false;
  for (let index = 0; index < line.length; index += 1) {
    const character = line[index];
    if (escaped) { escaped = false; continue; }
    if (quote === '"' && character === '\\') { escaped = true; continue; }
    if (quote) { if (character === quote) quote = null; continue; }
    if (character === '"' || character === "'") { quote = character; continue; }
    if (character !== '=') continue;
    const keys = splitTomlDottedKey(line.slice(0, index));
    return keys && keys.length ? { keys, value: stripTomlComment(line.slice(index + 1)) } : null;
  }
  return null;
}

function tomlStringArray(raw) {
  const text = stripTomlComment(raw);
  if (!text.startsWith('[') || !text.endsWith(']')) return null;
  const result = [];
  let index = 1;
  while (index < text.length - 1) {
    while (/[\s,]/.test(text[index] || '')) index += 1;
    if (index >= text.length - 1) break;
    const rest = text.slice(index);
    const value = tomlString(rest);
    if (value === null) return null;
    result.push(value);
    if (rest[0] === '"') {
      const token = rest.match(/^"(?:\\.|[^"\\])*"/);
      if (!token) return null;
      index += token[0].length;
    } else {
      const end = rest.indexOf("'", 1);
      if (end < 0) return null;
      index += end + 1;
    }
    while (/\s/.test(text[index] || '')) index += 1;
    if (text[index] !== ',' && index < text.length - 1) return null;
  }
  return result;
}

function tomlBalancedEnd(source, start, open, close) {
  let depth = 0;
  let quote = null;
  let escaped = false;
  let comment = false;
  for (let index = start; index < source.length; index += 1) {
    const character = source[index];
    if (comment) { if (character === '\n') comment = false; continue; }
    if (escaped) { escaped = false; continue; }
    if (quote === '"' && character === '\\') { escaped = true; continue; }
    if (quote) { if (character === quote) quote = null; continue; }
    if (character === '#') { comment = true; continue; }
    if (character === '"' || character === "'") { quote = character; continue; }
    if (character === open) depth += 1;
    else if (character === close && --depth === 0) return index;
  }
  return -1;
}

function splitTomlTopLevel(source) {
  const parts = [];
  let start = 0;
  let square = 0;
  let curly = 0;
  let quote = null;
  let escaped = false;
  for (let index = 0; index <= source.length; index += 1) {
    const character = source[index];
    if (escaped) { escaped = false; continue; }
    if (quote === '"' && character === '\\') { escaped = true; continue; }
    if (quote) { if (character === quote) quote = null; continue; }
    if (character === '"' || character === "'") { quote = character; continue; }
    if (character === '[') square += 1;
    else if (character === ']') square -= 1;
    else if (character === '{') curly += 1;
    else if (character === '}') curly -= 1;
    if ((character === ',' && square === 0 && curly === 0) || index === source.length) {
      parts.push(source.slice(start, index));
      start = index + 1;
    }
  }
  return parts;
}

// Codex's system folder is `<ProgramData>\OpenAI\Codex` on Windows (the
// ProgramData known folder, normally %ProgramData%) and `/etc/codex`
// elsewhere (codex-rs config/src/loader/mod.rs). Its admin skills live in the
// `skills` folder beside the system config.toml.
function codexSystemDirectory(platform = process.platform, programData = process.env.ProgramData) {
  return platform === 'win32'
    ? path.win32.join(programData || 'C:\\ProgramData', 'OpenAI', 'Codex')
    : '/etc/codex';
}

function codexSystemConfigFile() {
  if (process.env.CLAUDEX_CODEX_SYSTEM_CONFIG_FILE) return path.resolve(expandHome(process.env.CLAUDEX_CODEX_SYSTEM_CONFIG_FILE));
  return path.join(codexSystemDirectory(), 'config.toml');
}

function codexAdminSkillsRoot() {
  if (process.env.CLAUDEX_CODEX_ADMIN_SKILLS_DIR) return path.resolve(expandHome(process.env.CLAUDEX_CODEX_ADMIN_SKILLS_DIR));
  return path.join(path.dirname(codexSystemConfigFile()), 'skills');
}

// Parse a TOML table header (`[...]` or `[[...]]`) with quote awareness so
// paths containing brackets (such as Next.js `[id]` routes) are parsed intact.
function parseTomlHeader(line) {
  const trimmed = line.trimStart();
  if (!trimmed.startsWith('[')) return null;
  const array = trimmed.startsWith('[[');
  const start = array ? 2 : 1;
  let quote = null;
  let escaped = false;
  let close = -1;
  for (let index = start; index < trimmed.length; index += 1) {
    const character = trimmed[index];
    if (escaped) { escaped = false; continue; }
    if (quote === '"' && character === '\\') { escaped = true; continue; }
    if (quote) { if (character === quote) quote = null; continue; }
    if (character === '"' || character === "'") { quote = character; continue; }
    if (character === ']') {
      if (array) {
        if (trimmed[index + 1] === ']') { close = index; break; }
        return null;
      }
      close = index;
      break;
    }
  }
  if (close < 0) return null;
  const trailing = trimmed.slice(close + (array ? 2 : 1)).trim();
  if (trailing && !trailing.startsWith('#')) return null;
  const keys = splitTomlDottedKey(trimmed.slice(start, close));
  return keys && keys.length ? { array, keys } : null;
}

// Split TOML source into top-level lines while skipping lines that fall inside
// multiline basic (`"""`) or literal (`'''`) strings so embedded `[headers]`
// cannot corrupt table state.
function tomlLogicalLines(source) {
  const result = [];
  let lineStart = 0;
  let multilineQuote = null;
  let inlineQuote = null;
  let escaped = false;
  let comment = false;
  let currentStartedOutside = true;
  for (let index = 0; index <= source.length; index += 1) {
    const character = source[index];
    if (index === source.length || character === '\n') {
      const end = index > lineStart && source[index - 1] === '\r' ? index - 1 : index;
      if (currentStartedOutside) {
        result.push({ line: source.slice(lineStart, end), offset: lineStart });
      }
      lineStart = index + 1;
      comment = false;
      inlineQuote = null;
      escaped = false;
      currentStartedOutside = multilineQuote === null;
      continue;
    }
    if (comment) continue;
    if (multilineQuote) {
      if (multilineQuote === '"' && escaped) { escaped = false; continue; }
      if (multilineQuote === '"' && character === '\\') { escaped = true; continue; }
      if (character === multilineQuote && source[index + 1] === multilineQuote && source[index + 2] === multilineQuote) {
        multilineQuote = null;
        index += 2;
      }
      continue;
    }
    if (inlineQuote) {
      if (inlineQuote === '"' && escaped) { escaped = false; continue; }
      if (inlineQuote === '"' && character === '\\') { escaped = true; continue; }
      if (character === inlineQuote) inlineQuote = null;
      continue;
    }
    if (character === '#') { comment = true; continue; }
    if ((character === '"' || character === "'") && source[index + 1] === character && source[index + 2] === character) {
      multilineQuote = character;
      index += 2;
      continue;
    }
    if (character === '"' || character === "'") inlineQuote = character;
  }
  return result;
}

// Codex records trust as `[projects."<path>"] trust_level = "trusted"` in its
// system or user config (codex-rs config/src/project_trust.rs). Keys are
// compared as written, ignoring ASCII case only on Windows, against the
// canonical and the original spelling of the looked up directory.
function codexProjectTrustEntries() {
  const entries = new Map();
  for (const file of [codexSystemConfigFile(), path.join(codexHome, 'config.toml')]) {
    const source = readCachedTextFile(file);
    if (source === null) continue;
    let table = [];
    for (const { line } of tomlLogicalLines(source)) {
      const header = parseTomlHeader(line);
      if (header) {
        table = header.array ? null : header.keys;
        if (table && table.length === 2 && table[0] === 'projects' && !entries.has(table[1])) entries.set(table[1], null);
        continue;
      }
      if (/^\s*\[/.test(line)) { table = null; continue; }
      if (!table) continue;
      const assignment = tomlAssignment(line);
      if (!assignment) continue;
      const fullKeys = [...table, ...assignment.keys];
      let key = null;
      let value = null;
      if (fullKeys.length === 3 && fullKeys[0] === 'projects' && fullKeys[2] === 'trust_level') {
        key = fullKeys[1];
        value = assignment.value;
      } else if (fullKeys.length === 2 && fullKeys[0] === 'projects') {
        const inline = assignment.value.match(/^\{([\s\S]*)\}$/);
        if (!inline) continue;
        key = fullKeys[1];
        entries.set(key, entries.get(key) || null);
        for (const piece of splitTomlTopLevel(inline[1])) {
          const field = tomlAssignment(piece);
          if (field && field.keys.length === 1 && field.keys[0] === 'trust_level') value = field.value;
        }
        if (value === null) continue;
      } else continue;
      const level = tomlString(value);
      entries.set(key, level === 'trusted' || level === 'untrusted' ? level : null);
    }
  }
  return entries;
}

function trustLookupSpellings(directory) {
  if (!directory) return [];
  const spellings = [];
  for (const candidate of [canonical(directory), path.resolve(directory)]) {
    if (!spellings.includes(candidate)) spellings.push(candidate);
  }
  return spellings;
}

function trustEntryFor(entries, spelling) {
  if (entries.has(spelling)) return { found: true, level: entries.get(spelling) };
  if (isWindows) {
    const folded = spelling.toLowerCase();
    const matches = [...entries.keys()].filter((key) => key.toLowerCase() === folded).sort(compareOrdinal);
    if (matches.length) return { found: true, level: entries.get(matches[0]) };
  }
  return { found: false, level: null };
}

// The main repository root of a linked Git worktree, where Codex saves trust
// for every worktree of that repository; otherwise the repository root.
function mainRepositoryRoot(repoRoot) {
  if (!repoRoot) return null;
  const dotGit = path.join(repoRoot, '.git');
  try {
    const stat = fs.statSync(dotGit);
    if (stat.isDirectory()) return repoRoot;
    if (!stat.isFile()) return null;
    const pointer = fs.readFileSync(dotGit, 'utf8').match(/^gitdir:\s*(.+?)\s*$/m);
    if (!pointer) return null;
    const gitDir = path.resolve(repoRoot, pointer[1]);
    const common = fs.readFileSync(path.join(gitDir, 'commondir'), 'utf8').trim();
    const commonDir = path.resolve(gitDir, common);
    return path.basename(commonDir) === '.git' ? path.dirname(commonDir) : null;
  } catch { return null; }
}

// Returns 'trusted', 'untrusted', or null when Codex has no decision. The
// first configured key wins, in Codex's order of lookup directories.
function codexTrustDecision(directories, entries = codexProjectTrustEntries()) {
  for (const directory of directories) {
    for (const spelling of trustLookupSpellings(directory)) {
      const entry = trustEntryFor(entries, spelling);
      if (entry.found) return entry.level;
    }
  }
  return null;
}

function forcedCodexTrust() {
  const forced = String(process.env.CLAUDEX_CODEX_PROJECT_TRUST || '').toLowerCase();
  return forced === 'trusted' || forced === 'untrusted' ? forced : null;
}

// A project `.codex/config.toml` layer loads only when Codex has an explicit
// trusted decision for it; no entry is treated exactly like untrusted.
function codexLayerTrusted(directory, repoRoot, entries) {
  const forced = forcedCodexTrust();
  if (forced) return forced === 'trusted';
  return codexTrustDecision([directory, repoRoot, mainRepositoryRoot(repoRoot)], entries) === 'trusted';
}

// Codex skips project AGENTS.md documents only for an explicitly untrusted
// active project (cwd, then the main repository root).
function codexActiveProjectTrust(projectDir, repoRoot, entries) {
  const forced = forcedCodexTrust();
  if (forced) return forced;
  return codexTrustDecision([projectDir, mainRepositoryRoot(repoRoot)], entries);
}

function codexConfigFiles(projectDir, repoRoot, globalOnly = false, entries = null) {
  const files = [codexSystemConfigFile(), path.join(codexHome, 'config.toml')];
  if (!globalOnly && projectDir && repoRoot) {
    const resolvedEntries = entries || codexProjectTrustEntries();
    for (const directory of ancestry(projectDir, repoRoot).reverse()) {
      const file = path.join(directory, '.codex', 'config.toml');
      if (existsFile(file) && codexLayerTrusted(directory, repoRoot, resolvedEntries)) files.push(file);
    }
  }
  return files;
}

function effectiveCodexProjectConfig(projectDir, repoRoot, globalOnly = false) {
  const entries = globalOnly ? new Map() : codexProjectTrustEntries();
  const activeTrust = globalOnly ? null : codexActiveProjectTrust(projectDir, repoRoot, entries);
  const files = codexConfigFiles(projectDir, repoRoot, globalOnly, entries);
  // Recorded in the policy fingerprint: the active decision and every
  // project layer that was trusted and applied.
  const projectTrusted = {
    active: activeTrust,
    layers: files.slice(2).map((file) => path.dirname(path.dirname(file))),
  };
  let projectDocMaxBytes = DEFAULT_MAX_INSTRUCTION_BYTES;
  let fallbackFilenames = [];
  for (const file of files) {
    const source = readCachedTextFile(file);
    if (source === null) continue;
    let inTopLevel = true;
    const logical = tomlLogicalLines(source);
    for (let index = 0; index < logical.length; index += 1) {
      const { line } = logical[index];
      if (parseTomlHeader(line) || /^\s*\[/.test(line)) { inTopLevel = false; continue; }
      if (!inTopLevel) continue;
      const assignment = tomlAssignment(line);
      if (!assignment || assignment.keys.length !== 1) continue;
      if (assignment.keys[0] === 'project_doc_max_bytes' && /^\d+$/.test(assignment.value)) {
        projectDocMaxBytes = Math.min(MAX_TREE_BYTES, Number(assignment.value));
      } else if (assignment.keys[0] === 'project_doc_fallback_filenames') {
        let rawValue = assignment.value;
        if (rawValue.trimStart().startsWith('[') && tomlBalancedEnd(rawValue, rawValue.indexOf('['), '[', ']') < 0) {
          while (++index < logical.length) {
            rawValue += `\n${logical[index].line}`;
            if (tomlBalancedEnd(rawValue, rawValue.indexOf('['), '[', ']') >= 0) break;
          }
        }
        const parsed = tomlStringArray(rawValue);
        if (parsed) {
          fallbackFilenames = [...new Set(parsed.filter((name) => typeof name === 'string' && name
            && name !== '.' && name !== '..' && !name.includes('\0') && path.basename(name) === name))];
        }
      }
    }
  }
  return { projectTrusted, projectDocMaxBytes, fallbackFilenames, configFiles: files };
}

// Codex reads `[[skills.config]]` rules only from the user config layer
// (codex-rs config/src/skills_config.rs skill_config_rules_from_stack); system
// and project config files never enable or disable a skill. Each rule selects
// a skill by `path` (its SKILL.md file; `~` and paths relative to the config
// folder are resolved) or by `name` (exact, plugin skills as `plugin:skill`),
// never both, and a later rule overrides an earlier one. A rule without a
// boolean `enabled`, or a selector of the wrong type, makes Codex reject the
// whole `[skills]` table, so every rule of that file is then ignored.
function readCodexSkillRules(file) {
  const cacheKey = `rules:${path.resolve(file)}`;
  if (runTomlCache && runTomlCache.has(cacheKey)) return runTomlCache.get(cacheKey);
  const source = readCachedTextFile(file);
  if (source === null) {
    const empty = { events: [], invalid: false, present: false };
    if (runTomlCache) runTomlCache.set(cacheKey, empty);
    return empty;
  }
  const events = [];
  let invalid = false;
  const readField = (config, assignment) => {
    if (!assignment || assignment.keys.length !== 1) return;
    const [key] = assignment.keys;
    if (key === 'path' || key === 'name') {
      const value = tomlString(assignment.value);
      if (value === null) invalid = true;
      else config[key] = value;
    } else if (key === 'enabled') {
      if (/^(?:true|false)$/.test(assignment.value.trim())) config.enabled = assignment.value.trim() === 'true';
      else invalid = true;
    }
  };
  let table = [];
  let currentArrayEvent = null;
  const logical = tomlLogicalLines(source);
  for (let index = 0; index < logical.length; index += 1) {
    const { line, offset } = logical[index];
    const header = parseTomlHeader(line);
    if (header) {
      currentArrayEvent = null;
      if (header.array) {
        table = null;
        if (header.keys.length === 2 && header.keys[0] === 'skills' && header.keys[1] === 'config') {
          currentArrayEvent = { index: offset };
          events.push(currentArrayEvent);
        }
      } else {
        table = header.keys;
      }
      continue;
    }
    if (currentArrayEvent) {
      readField(currentArrayEvent, tomlAssignment(line));
      continue;
    }
    if (!table) continue;
    const assignment = tomlAssignment(line);
    if (!assignment) continue;
    const fullKeys = [...table, ...assignment.keys];
    if (fullKeys.length === 2 && fullKeys[0] === 'skills' && fullKeys[1] === 'config') {
      const rawStart = line.indexOf('=');
      const valStart = offset + rawStart + 1;
      const trimmedVal = assignment.value.trimStart();
      if (!trimmedVal.startsWith('[')) {
        invalid = true;
        continue;
      }
      const open = source.indexOf('[', valStart);
      const close = open >= 0 ? tomlBalancedEnd(source, open, '[', ']') : -1;
      if (close < 0) {
        invalid = true;
        continue;
      }
      const body = source.slice(open + 1, close);
      for (const piece of splitTomlTopLevel(body)) {
        const cleaned = stripTomlComment(piece);
        if (!cleaned) continue;
        if (!cleaned.startsWith('{') || !cleaned.endsWith('}')) {
          invalid = true;
          continue;
        }
        const entry = { index: open + 1 };
        for (const fieldPiece of splitTomlTopLevel(cleaned.slice(1, -1))) {
          readField(entry, tomlAssignment(fieldPiece));
        }
        events.push(entry);
      }
      // Advance past any lines consumed by the balanced `[...]` array.
      while (index + 1 < logical.length && logical[index + 1].offset <= close) index += 1;
    }
  }

  invalid = invalid || events.some((event) => typeof event.enabled !== 'boolean')
    || codexBundledSetting(source) === 'invalid';
  const result = { events: events.sort((left, right) => left.index - right.index), invalid, present: true };
  if (runTomlCache) runTomlCache.set(cacheKey, result);
  return result;
}

function parseDisabledCodexSkills(warnings = []) {
  const rules = [];
  for (const file of [path.join(codexHome, 'config.toml')]) {
    const baseDirectory = path.dirname(file);
    const { events, invalid } = readCodexSkillRules(file);
    if (invalid) continue;
    for (const event of events) {
      const hasPath = typeof event.path === 'string';
      const name = typeof event.name === 'string' ? event.name.trim() : '';
      if (hasPath === Boolean(typeof event.name === 'string')) continue;
      if (hasPath) {
        const expanded = expandHome(event.path);
        const configured = path.isAbsolute(expanded) ? expanded : path.resolve(baseDirectory, expanded);
        if (existsDirectory(configured)) {
          warnings.push(`Codex [[skills.config]] path ${event.path} names a folder and selects nothing; name the skill's SKILL.md file.`);
        }
        rules.push({ path: canonical(configured), enabled: event.enabled });
      } else if (name) {
        rules.push({ name, enabled: event.enabled });
      }
    }
  }
  return rules;
}

// `[skills.bundled] enabled` in one Codex config file: true, false, null when
// unset, or 'invalid' for a value Codex cannot parse.
function codexBundledSetting(source) {
  let setting = null;
  let table = [];
  for (const { line } of tomlLogicalLines(source)) {
    const header = parseTomlHeader(line);
    if (header) { table = header.array ? null : header.keys; continue; }
    if (/^\s*\[/.test(line)) { table = null; continue; }
    if (!table) continue;
    const assignment = tomlAssignment(line);
    if (!assignment) continue;
    const keys = [...table, ...assignment.keys];
    let value = null;
    if (keys.length === 3 && keys[0] === 'skills' && keys[1] === 'bundled' && keys[2] === 'enabled') value = assignment.value;
    else if (keys.length === 2 && keys[0] === 'skills' && keys[1] === 'bundled') {
      const inline = assignment.value.match(/^\{([\s\S]*)\}$/);
      for (const piece of inline ? splitTomlTopLevel(inline[1]) : []) {
        const field = tomlAssignment(piece);
        if (field && field.keys.length === 1 && field.keys[0] === 'enabled') value = field.value;
      }
    }
    if (value === null) continue;
    if (!/^(?:true|false)$/.test(value.trim())) return 'invalid';
    setting = value.trim() === 'true';
  }
  return setting;
}

// `[skills.bundled] enabled = false` in the effective Codex config hides the
// bundled skills in CODEX_HOME/skills/.system (codex-rs skills_config.rs
// bundled_skills_enabled_from_stack); the last layer that sets it wins. A
// `[skills]` table Codex cannot parse leaves bundled skills on.
function codexBundledSkillsEnabled(files) {
  let enabled = true;
  for (const file of files) {
    const source = readCachedTextFile(file);
    if (source === null) continue;
    if (readCodexSkillRules(file).invalid) return true;
    const setting = codexBundledSetting(source);
    if (setting !== null && setting !== 'invalid') enabled = setting;
  }
  return enabled;
}

function codexPolicyDisablesImplicit(skillRoot) {
  const policyFile = path.join(skillRoot, 'agents', 'openai.yaml');
  let stat;
  try { stat = fs.statSync(policyFile); } catch { return false; }
  if (!stat.isFile() || stat.size > MAX_FILE_BYTES) return false;
  const resolved = canonical(policyFile);
  const cache = ensureDigestCacheLoaded();
  const stamp = fileStamp(stat);
  const now = Date.now();
  const cached = cache[resolved];
  if (cached && cached.stamp === stamp && typeof cached.manualOnly === 'boolean' && statIsRacyClean(stat, now)) {
    return cached.manualOnly;
  }
  let source = '';
  try {
    const bytes = fs.readFileSync(resolved);
    if (bytes.length !== stat.size) throw new SourceChangedError(`openai.yaml changed while reading: ${policyFile}`);
    source = bytes.toString('utf8');
  } catch (error) {
    if (error instanceof SourceChangedError) throw error;
    return false;
  }
  const lines = source.split(/\r?\n/);
  let policyIndent = -1;
  let disables = false;
  for (const line of lines) {
    if (/^\s*(?:#.*)?$/.test(line)) continue;
    const entry = yamlMappingEntry(line);
    if (!entry) continue;
    if (entry.indent === 0 && entry.key === 'policy') {
      policyIndent = entry.indent;
      const flow = entry.value.trim();
      if (flow.startsWith('{') && flow.endsWith('}')) {
        for (const piece of flow.slice(1, -1).split(',')) {
          const item = yamlMappingEntry(piece.trim());
          if (item && item.key === 'allow_implicit_invocation' && /^false(?:\s+#.*)?$/i.test(item.value.trim())) {
            disables = true;
            break;
          }
        }
      }
      if (disables) break;
      continue;
    }
    if (policyIndent >= 0 && entry.indent <= policyIndent) policyIndent = -1;
    if (policyIndent >= 0 && entry.key === 'allow_implicit_invocation' && /^false(?:\s+#.*)?$/i.test(entry.value.trim())) {
      disables = true;
      break;
    }
  }
  if (statIsRacyClean(stat, now)) {
    cache[resolved] = { ...(cached && cached.stamp === stamp ? cached : {}), stamp, manualOnly: disables, lastUsed: now };
    digestCacheDirty = true;
  }
  return disables;
}

function remapClaudeModel(markdown) {
  const parsed = frontmatter(markdown);
  if (!parsed) return { markdown, changed: false, mappings: [] };
  const mappings = [];
  const replaced = parsed.body.split(/\r?\n/).map((line) => {
    const entry = yamlMappingEntry(line);
    if (!entry || entry.indent !== 0 || entry.key.toLowerCase() !== 'model') return line;
    const scalar = entry.value.match(/^(\s*)(["']?)([^\s#"']+)\2(\s*(?:#.*)?)$/);
    if (!scalar) return line;
    const [, whitespace, quote, model, suffix] = scalar;
    const normalized = model.toLowerCase().replace(/\[1m\]$/, '');
    const isBest = normalized === 'best';
    if (!isBest && !/(?:opus|sonnet|haiku|fable)/.test(normalized)) return line;
    const family = (isBest || /(?:opus|fable)/.test(normalized)) ? 'gpt-6.3-astra' : /haiku/.test(normalized) ? 'gpt-6-luna' : 'gpt-6.2-sol';
    mappings.push({ from: model, to: family });
    const valueStart = line.length - entry.value.length;
    return `${line.slice(0, valueStart)}${whitespace}${quote}${family}${quote}${suffix}`;
  }).join(parsed.eol);
  const result = `${parsed.open}${parsed.eol}${replaced}${parsed.closePrefix}---${parsed.closeEol}${parsed.rest}`;
  return { markdown: result, changed: mappings.length > 0, mappings };
}

function ensureManualOnly(markdown) {
  const parsed = frontmatter(markdown);
  if (!parsed) return `---\ndisable-model-invocation: true\n---\n\n${markdown}`;
  return replaceFrontmatterField(markdown, 'disable-model-invocation', 'true');
}

// The last `[[skills.config]]` rule selecting a skill decides. A path rule
// names the SKILL.md file; a folder path selects nothing, as in Codex. Name
// rules apply to Codex skills only.
function isDisabled(rules, skillFile, codexName) {
  const file = canonical(skillFile);
  let disabled = false;
  for (const rule of rules) {
    if (rule.path ? rule.path === file : codexName !== null && rule.name === codexName) disabled = !rule.enabled;
  }
  return disabled;
}

function overrideState(value) {
  if (value === false || value === 'off' || (value && typeof value === 'object' && value.enabled === false)) return 'off';
  if (['on', 'name-only', 'user-invocable-only'].includes(value)) return value;
  return 'on';
}

// Codex finds skills in nested category folders up to six levels below an
// ordinary root, skips hidden folders below the root, and follows directory
// links with cycle detection. Like Codex, it keeps searching inside a skill
// folder, so a skill nested in another skill's folder is a skill of its own
// (codex-rs ext/skills/src/loader/discovery.rs).
function codexSkillDirectories(root, boundary, warnings) {
  const result = [];
  const visited = new Set([canonical(root)]);
  let scanned = 0;
  const queue = [{ directory: root, depth: 0 }];
  while (queue.length) {
    const { directory, depth } = queue.shift();
    let entries;
    try { entries = fs.readdirSync(directory, { withFileTypes: true }); }
    catch (error) {
      if (directory === root) throw error;
      warnings.push(`Could not read skill directory ${directory}: ${error.message}`);
      continue;
    }
    entries.sort((left, right) => compareOrdinal(left.name, right.name));
    for (const entry of entries) {
      if (entry.name.startsWith('.')) continue;
      const child = path.join(directory, entry.name);
      const symbolic = entry.isSymbolicLink();
      if (!entry.isDirectory() && !(symbolic && existsDirectory(child))) continue;
      const real = canonical(child);
      if (visited.has(real)) continue;
      visited.add(real);
      if (existsRegularFile(path.join(child, 'SKILL.md'))) {
        result.push({ name: entry.name, root: child, symbolic: symbolic || depth > 0 });
      }
      if (depth + 1 >= CODEX_SKILL_SCAN_DEPTH) continue;
      if (boundary && !isWithin(real, boundary)) continue;
      if (++scanned > CODEX_SKILL_SCAN_DIRECTORIES) {
        warnings.push(`Stopped scanning ${root} after ${CODEX_SKILL_SCAN_DIRECTORIES} folders.`);
        return result;
      }
      queue.push({ directory: child, depth: depth + 1 });
    }
  }
  return result;
}

function discoverSkillRoot(root, metadata, candidates, disabled, warnings) {
  if (!existsDirectory(root)) return;
  if (metadata.projectBoundary && !isWithin(root, metadata.projectBoundary)) {
    warnings.push(`Ignored project skill directory outside the repository: ${root}`);
    return;
  }
  let entries = [];
  // A SKILL.md directly in a root is a single skill only where the root names
  // one skill (an extra directory or a plugin skill path). Elsewhere it is a
  // stray file and must not hide the skills beside it.
  const directSkillRoot = existsFile(path.join(root, 'SKILL.md')) && Boolean(metadata.allowDirectSkillRoot);
  if (!directSkillRoot && existsFile(path.join(root, 'SKILL.md'))) {
    warnings.push(`Ignored SKILL.md placed directly in the skill directory ${root}; move it into its own skill folder.`);
  }
  if (directSkillRoot) entries = [{ name: path.basename(root), root }];
  else {
    try {
      entries = metadata.recursive
        ? codexSkillDirectories(root, metadata.projectBoundary || metadata.pluginRootBoundary || null, warnings)
        : fs.readdirSync(root, { withFileTypes: true })
          .filter((entry) => entry.isDirectory() || entry.isSymbolicLink())
          .map((entry) => ({ name: entry.name, root: path.join(root, entry.name), symbolic: entry.isSymbolicLink() }));
    } catch (error) {
      warnings.push(`Could not read skill directory ${root}: ${error.message}`);
      return;
    }
  }
  for (const entry of entries) {
    const skillFile = path.join(entry.root, 'SKILL.md');
    if (!(metadata.provider === 'codex' ? existsRegularFile(skillFile) : existsFile(skillFile))) continue;
    // Claude Code keeps account skills synced from claude.ai in
    // skills/synced/ and never loads a skill authored under that name.
    if (metadata.provider === 'claude' && !directSkillRoot && entry.name.toLowerCase() === 'synced') continue;
    if (metadata.skipSources && metadata.skipSources.has(canonical(entry.root))) continue;
    const realRoot = canonical(entry.root);
    if (metadata.projectBoundary && (entry.symbolic || metadata.recursive) && !isWithin(realRoot, metadata.projectBoundary)) {
      warnings.push(`Ignored project skill symlink outside the repository: ${entry.root}`);
      continue;
    }
    if (metadata.pluginRootBoundary && !isWithin(realRoot, metadata.pluginRootBoundary)) {
      warnings.push(`Ignored plugin skill symlink outside its plugin: ${entry.root}`);
      continue;
    }
    const skillBoundary = metadata.pluginRootBoundary || metadata.projectBoundary || null;
    let skillStat;
    try {
      const linkStat = fs.lstatSync(skillFile);
      const resolvedSkill = linkStat.isSymbolicLink() ? canonical(skillFile) : path.join(realRoot, 'SKILL.md');
      if (skillBoundary && !isWithin(resolvedSkill, skillBoundary)) {
        warnings.push(`Ignored skill symlink outside its boundary: ${skillFile}`);
        continue;
      }
      if (sensitivePath(skillFile) || sensitivePath(resolvedSkill)) {
        warnings.push(`Ignored skill file that may contain credentials: ${skillFile}`);
        continue;
      }
      skillStat = linkStat.isSymbolicLink() ? fs.statSync(resolvedSkill) : linkStat;
      if (!skillStat.isFile()) continue;
      if (skillStat.size > MAX_FILE_BYTES) {
        warnings.push(`Ignored ${skillFile}: file exceeds ${MAX_FILE_BYTES} bytes`);
        continue;
      }
      const cache = ensureDigestCacheLoaded();
      const stamp = fileStamp(skillStat);
      const now = Date.now();
      const cached = cache[resolvedSkill];
      let parsedCodex = null;
      let declaredClaude = undefined;
      if (cached && cached.stamp === stamp && statIsRacyClean(skillStat, now)) {
        if (metadata.provider === 'codex' && cached.codexMeta && cached.codexMeta.folder === path.basename(entry.root)) {
          parsedCodex = cached.codexMeta.parsed;
        } else if (metadata.provider !== 'codex' && Object.prototype.hasOwnProperty.call(cached, 'claudeName')) {
          declaredClaude = cached.claudeName;
        }
      }
      if ((metadata.provider === 'codex' && !parsedCodex) || (metadata.provider !== 'codex' && declaredClaude === undefined)) {
        const bytes = fs.readFileSync(resolvedSkill);
        if (bytes.length !== skillStat.size) throw new SourceChangedError(`skill changed while reading: ${skillFile}`);
        const markdown = bytes.toString('utf8');
        if (metadata.provider === 'codex') {
          parsedCodex = codexSkillIdentity(markdown, path.basename(entry.root));
          if (statIsRacyClean(skillStat, now)) {
            cache[resolvedSkill] = {
              ...(cached && cached.stamp === stamp ? cached : {
                stamp,
                digest: crypto.createHash('sha256').update(bytes).digest('hex'),
                sensitive: sensitiveContent(bytes),
              }),
              codexMeta: { folder: path.basename(entry.root), parsed: parsedCodex },
              lastUsed: now,
            };
            digestCacheDirty = true;
          }
        } else {
          declaredClaude = yamlTopLevelScalar(markdown, 'name');
          if (statIsRacyClean(skillStat, now)) {
            cache[resolvedSkill] = {
              ...(cached && cached.stamp === stamp ? cached : {
                stamp,
                digest: crypto.createHash('sha256').update(bytes).digest('hex'),
                sensitive: sensitiveContent(bytes),
              }),
              claudeName: declaredClaude,
              lastUsed: now,
            };
            digestCacheDirty = true;
          }
        }
      }
      let identity;
      let skillOverride = 'on';
      if (metadata.provider === 'codex') {
        if (!parsedCodex.valid) { warnings.push(`Ignored ${skillFile}: ${parsedCodex.reason}`); continue; }
        // Codex matches `[[skills.config]] name` against the plugin qualified
        // name, such as `github:yeet` (codex-rs ext/skills/src/host.rs).
        const qualified = metadata.codexNamespace ? `${metadata.codexNamespace}:${parsedCodex.name}` : parsedCodex.name;
        if (isDisabled(disabled, skillFile, qualified)) continue;
        identity = skillAlias(parsedCodex.name);
      } else {
        if (isDisabled(disabled, skillFile, null)) continue;
        // Claude Code names a skill directory by its frontmatter `name`, which
        // defaults to the folder name.
        identity = skillAlias(declaredClaude || entry.name);
        const overrides = metadata.skillOverrides || {};
        const configured = Object.prototype.hasOwnProperty.call(overrides, entry.name) ? overrides[entry.name]
          : declaredClaude && Object.prototype.hasOwnProperty.call(overrides, declaredClaude) ? overrides[declaredClaude] : undefined;
        skillOverride = overrideState(configured);
        if (skillOverride === 'off') continue;
      }
      candidates.push({
        ...metadata,
        baseName: identity,
        source: path.resolve(entry.root),
        realSource: realRoot,
        skillFile: path.resolve(skillFile),
        commandFile: null,
        manualOnly: metadata.provider === 'codex' && codexPolicyDisablesImplicit(entry.root),
        overrideState: skillOverride,
        excludePluginRuntime: Boolean(metadata.pluginRootBoundary && realRoot === canonical(metadata.pluginRootBoundary)),
        scanBoundary: metadata.pluginRootBoundary || metadata.projectBoundary || null,
      });
    } catch (error) {
      if (error instanceof SourceChangedError) throw error;
      warnings.push(`Could not read skill ${skillFile}: ${error.message}`);
    }
  }
}

function discoverClaudeCommands(root, candidates, warnings, metadata = {}, disabled = []) {
  const boundary = metadata.pluginRootBoundary || metadata.commandBoundary || (existsDirectory(root) ? root : path.dirname(root));
  const depth = metadata.commandDepth || 0;
  if (depth > MAX_DEPTH) {
    warnings.push(`Stopped scanning Claude commands past ${MAX_DEPTH} levels: ${root}`);
    return;
  }
  const scanCounter = metadata.commandScanCounter || { count: 0 };
  if (!isWithin(root, boundary)) {
    warnings.push(`Ignored Claude command path outside its command boundary: ${root}`);
    return;
  }
  if (existsFile(root)) {
    if (!/\.md$/i.test(root)) return;
    const realCommand = canonical(root);
    if (!isWithin(realCommand, boundary)) {
      warnings.push(`Ignored Claude command symlink outside its command boundary: ${root}`);
      return;
    }
    if (sensitivePath(root) || sensitivePath(realCommand)) {
      warnings.push(`Ignored Claude command that may contain credentials: ${root}`);
      return;
    }
    const commandName = metadata.commandName || path.basename(root).replace(/\.md$/i, '');
    const skillOverride = overrideState(metadata.skillOverrides && metadata.skillOverrides[commandName]);
    if (skillOverride === 'off') return;
    candidates.push({
      provider: 'claude', kind: metadata.kind || 'claude-command', sourceTag: metadata.sourceTag || 'claude-command',
      priority: metadata.priority || 2000, namespace: metadata.namespace || null,
      baseName: skillAlias(commandName), source: root,
      realSource: realCommand, skillFile: root, commandFile: root, commandBoundary: boundary, manualOnly: false,
      overrideState: skillOverride,
    });
    return;
  }
  if (!existsDirectory(root)) return;
  if (++scanCounter.count > CODEX_SKILL_SCAN_DIRECTORIES) {
    if (scanCounter.count === CODEX_SKILL_SCAN_DIRECTORIES + 1) {
      warnings.push(`Stopped scanning Claude commands after ${CODEX_SKILL_SCAN_DIRECTORIES} folders.`);
    }
    return;
  }
  const realRoot = canonical(root);
  const visited = metadata.commandVisited || new Set();
  if (visited.has(realRoot)) {
    warnings.push(`Ignored recursive Claude command directory cycle: ${root}`);
    return;
  }
  visited.add(realRoot);
  const recursiveMetadata = {
    ...metadata, commandBoundary: boundary, commandVisited: visited,
    commandDepth: depth + 1, commandScanCounter: scanCounter,
  };
  if (existsFile(path.join(root, 'SKILL.md'))) {
    discoverSkillRoot(root, {
      ...recursiveMetadata, provider: 'claude', kind: metadata.kind || 'claude-command',
      sourceTag: metadata.sourceTag || 'claude-command', priority: metadata.priority || 2000,
      allowDirectSkillRoot: true,
    }, candidates, disabled, warnings);
    return;
  }
  let entries;
  try { entries = fs.readdirSync(root, { withFileTypes: true }); }
  catch (error) { warnings.push(`Could not read Claude command directory ${root}: ${error.message}`); return; }
  for (const entry of entries) {
    const entryPath = path.join(root, entry.name);
    if (entry.isDirectory() || (entry.isSymbolicLink() && existsDirectory(entryPath))) {
      if (!isWithin(entryPath, boundary)) {
        warnings.push(`Ignored Claude command symlink outside its command boundary: ${entryPath}`);
        continue;
      }
      discoverClaudeCommands(entryPath, candidates, warnings, recursiveMetadata, disabled);
      continue;
    }
    if ((!entry.isFile() && !(entry.isSymbolicLink() && existsFile(entryPath))) || !/\.md$/i.test(entry.name)) continue;
    const realEntry = canonical(entryPath);
    if (!isWithin(realEntry, boundary)) {
      warnings.push(`Ignored Claude command symlink outside its command boundary: ${entryPath}`);
      continue;
    }
    if (sensitivePath(entryPath) || sensitivePath(realEntry)) {
      warnings.push(`Ignored Claude command that may contain credentials: ${entryPath}`);
      continue;
    }
    const commandName = entry.name.replace(/\.md$/i, '');
    const skillOverride = overrideState(metadata.skillOverrides && metadata.skillOverrides[commandName]);
    if (skillOverride === 'off') continue;
    const commandFile = entryPath;
    candidates.push({
      provider: 'claude', kind: metadata.kind || 'claude-command', sourceTag: metadata.sourceTag || 'claude-command',
      priority: metadata.priority || 2000, namespace: metadata.namespace || null,
      baseName: skillAlias(commandName), source: commandFile,
      realSource: realEntry, skillFile: commandFile, commandFile, commandBoundary: boundary, manualOnly: false,
      overrideState: skillOverride,
    });
  }
}

// Reserve every name Claude Code itself loads from a skills and commands
// folder pair: a skill folder answers to its folder name and to its
// frontmatter `name`, and a command (also in a subfolder) to its basename.
function discoverNativeNamesAt(root, names) {
  const skills = path.join(root, 'skills');
  if (existsDirectory(skills)) {
    try {
      for (const entry of fs.readdirSync(skills, { withFileTypes: true })) {
        if (entry.name.toLowerCase() === 'synced') continue;
        const skillFile = path.join(skills, entry.name, 'SKILL.md');
        if ((entry.isDirectory() || entry.isSymbolicLink()) && existsFile(skillFile)) {
          names.add(skillAlias(entry.name).toLowerCase());
          const bounded = readBoundedUtf8(skillFile, MAX_FILE_BYTES);
          if (bounded.ok) {
            const declared = yamlTopLevelScalar(bounded.text, 'name');
            if (declared) names.add(skillAlias(declared).toLowerCase());
          }
        }
      }
    } catch { }
  }
  const walkCommands = (directory, depth) => {
    let entries = [];
    try { entries = fs.readdirSync(directory, { withFileTypes: true }); } catch { return; }
    for (const entry of entries) {
      const entryPath = path.join(directory, entry.name);
      if (entry.isDirectory() && depth < MAX_DEPTH) walkCommands(entryPath, depth + 1);
      else if ((entry.isFile() || (entry.isSymbolicLink() && existsFile(entryPath))) && /\.md$/i.test(entry.name)) {
        names.add(skillAlias(entry.name.replace(/\.md$/i, '')).toLowerCase());
      }
    }
  };
  walkCommands(path.join(root, 'commands'), 0);
}

// Claude Code's administrator root. The 2.1 binary contains exactly
// `C:\Program Files\ClaudeCode` for Windows, not a %ProgramFiles% or
// %ProgramData% derived path. Managed settings and managed skills share it.
function claudeManagedRoot(platform = process.platform) {
  if (platform === 'win32') return 'C:\\Program Files\\ClaudeCode';
  if (platform === 'darwin') return '/Library/Application Support/ClaudeCode';
  return '/etc/claude-code';
}

function claudeManagedSettingsFile(platform = process.platform) {
  if (process.env.CLAUDEX_CLAUDE_MANAGED_SETTINGS_FILE) return process.env.CLAUDEX_CLAUDE_MANAGED_SETTINGS_FILE;
  return (platform === 'win32' ? path.win32 : path.posix).join(claudeManagedRoot(platform), 'managed-settings.json');
}

// Enterprise skills live in `.claude/skills` below the managed root
// (code.claude.com/docs/en/skills, "Choose where skills load").
function claudeManagedSkillsRoot(platform = process.platform) {
  if (process.env.CLAUDEX_CLAUDE_MANAGED_SKILLS_DIR) return path.resolve(expandHome(process.env.CLAUDEX_CLAUDE_MANAGED_SKILLS_DIR));
  return (platform === 'win32' ? path.win32 : path.posix).join(claudeManagedRoot(platform), '.claude', 'skills');
}

// Names an imported skill must never shadow or duplicate: the isolated Claudex
// profile, managed skills, and project skills Claude Code loads natively from
// the launch directory up to the repository root. Claude Code gives a
// same-named skill from an --add-dir view only a prefixed name, so the
// native skill keeps the short name.
function discoverNativeReservedNames(projectDir = null, repoRoot = null) {
  const names = new Set();
  discoverNativeNamesAt(configDir, names);
  discoverNativeNamesAt(path.dirname(claudeManagedSkillsRoot()), names);
  if (projectDir && repoRoot) {
    for (const directory of ancestry(projectDir, repoRoot)) discoverNativeNamesAt(path.join(directory, '.claude'), names);
  }
  return names;
}

function pluginInstallApplies(install, projectDir, globalOnly = false) {
  if (!install || typeof install !== 'object') return false;
  const scope = String(install.scope || 'user').toLowerCase();
  if (scope === 'user' || scope === 'managed') return true;
  if (globalOnly || typeof install.projectPath !== 'string') return false;
  return isWithin(projectDir, install.projectPath);
}

function discoverNativePluginNames(projectDir, globalOnly = false, settings = null) {
  const names = new Set();
  const registry = readJson(path.join(configDir, 'plugins', 'installed_plugins.json'), {});
  const plugins = registry && typeof registry.plugins === 'object' && registry.plugins ? registry.plugins : {};
  const enabled = settings && settings.enabledPlugins ? settings.enabledPlugins : {};
  for (const [pluginId, installs] of Object.entries(plugins)) {
    if (!Array.isArray(installs)) continue;
    for (const install of installs) {
      if (!pluginInstallApplies(install, projectDir, globalOnly)
          || typeof install.installPath !== 'string') continue;
      const installPath = path.resolve(install.installPath);
      if (!existsDirectory(installPath)) continue;
      const inspected = pluginManifest(installPath, 'claude');
      if (!inspected.valid || !inspected.present) continue;
      const manifest = inspected.value;
      if (enabled[pluginId] === false
          || (enabled[pluginId] === undefined && manifest.defaultEnabled === false)) continue;
      names.add(skillAlias(pluginId.split('@')[0], 'plugin'));
      if (manifest.name) names.add(skillAlias(manifest.name, 'plugin'));
    }
  }
  return names;
}

function readCachedJson(file, fallback) {
  const key = path.resolve(file);
  if (runClaudeSettingsLayerCache && runClaudeSettingsLayerCache.has(key)) {
    return runClaudeSettingsLayerCache.get(key);
  }
  const value = readJson(key, fallback);
  if (runClaudeSettingsLayerCache) runClaudeSettingsLayerCache.set(key, value);
  return value;
}

function mergedClaudeSettings(projectDir, repoRoot, globalOnly = false, userSettingsRoot = claudeHome) {
  const settings = { enabledPlugins: {}, skillOverrides: {}, disableSideloadFlags: false, strictPluginOnlyCustomization: false };
  const apply = (file) => {
    const value = readCachedJson(file, {});
    if (value && typeof value.enabledPlugins === 'object' && value.enabledPlugins) Object.assign(settings.enabledPlugins, value.enabledPlugins);
    if (value && typeof value.skillOverrides === 'object' && value.skillOverrides) Object.assign(settings.skillOverrides, value.skillOverrides);
    if (typeof value.disableSideloadFlags === 'boolean') settings.disableSideloadFlags = value.disableSideloadFlags;
    if (typeof value.strictPluginOnlyCustomization === 'boolean'
        || (Array.isArray(value.strictPluginOnlyCustomization)
          && value.strictPluginOnlyCustomization.every((entry) => typeof entry === 'string'))) {
      settings.strictPluginOnlyCustomization = value.strictPluginOnlyCustomization;
    }
  };
  apply(path.join(userSettingsRoot, 'settings.json'));
  if (!globalOnly) {
    apply(path.join(repoRoot, '.claude', 'settings.json'));
    // Claude still reads legacy nested local settings, but the repository-root
    // local file is authoritative when both forms exist.
    for (const directory of ancestry(projectDir, repoRoot).slice(0, -1).reverse()) {
      apply(path.join(directory, '.claude', 'settings.local.json'));
    }
    apply(path.join(repoRoot, '.claude', 'settings.local.json'));
  }
  const managed = claudeManagedSettingsFile();
  apply(managed);
  for (const dropInDirectory of [...new Set([
    path.join(path.dirname(managed), 'managed-settings.d'),
    `${managed}.d`,
  ])]) {
    if (!existsDirectory(dropInDirectory)) continue;
    let files = [];
    try { files = fs.readdirSync(dropInDirectory).filter((name) => /\.json$/i.test(name)).sort(); } catch { files = []; }
    for (const name of files) apply(path.join(dropInDirectory, name));
  }
  return settings;
}

function discoverClaudePersonalSkills(root, settings, candidates, disabled, warnings) {
  const pluginRoots = new Set();
  if (existsDirectory(root)) {
    let entries = [];
    try { entries = fs.readdirSync(root, { withFileTypes: true }); } catch { entries = []; }
    for (const entry of entries) {
      if (!entry.isDirectory() && !entry.isSymbolicLink()) continue;
      const pluginRoot = path.join(root, entry.name);
      if (!existsFile(path.join(pluginRoot, '.claude-plugin', 'plugin.json'))) continue;
      pluginRoots.add(canonical(pluginRoot));
      if (!pluginEnabled) continue;
      const { value: manifest } = pluginManifest(pluginRoot, 'claude');
      const pluginName = (manifest && manifest.name) || entry.name;
      const pluginId = `${pluginName}@skills-dir`;
      const configured = settings.enabledPlugins[pluginId];
      if (configured === false || (configured === undefined && manifest && manifest.defaultEnabled === false)) continue;
      discoverPluginContents(pluginRoot, {
        provider: 'claude', kind: 'claude-skills-plugin', sourceTag: skillAlias(pluginName),
        priority: 1500, pluginName,
      }, candidates, disabled, warnings);
    }
  }
  discoverSkillRoot(root, {
    provider: 'claude', kind: 'claude-personal', sourceTag: 'claude', priority: 1000,
    skillOverrides: settings.skillOverrides, skipSources: pluginRoots,
  }, candidates, disabled, warnings);
}

function commandMap(value) {
  return Boolean(value && typeof value === 'object' && !Array.isArray(value)
    && Object.values(value).every((entry) => entry && typeof entry === 'object' && !Array.isArray(entry)));
}

// Codex looks for `.codex-plugin`, then `.claude-plugin`, then
// `.cursor-plugin` manifests and reads all three the same way (codex-rs
// utils/plugins/src/plugin_namespace.rs). It ignores a `skills` value of the
// wrong type and falls back to the folder name for a missing plugin name.
function pluginManifest(pluginRoot, provider = 'codex') {
  const codex = path.join(pluginRoot, '.codex-plugin', 'plugin.json');
  const claude = path.join(pluginRoot, '.claude-plugin', 'plugin.json');
  const cursor = path.join(pluginRoot, '.cursor-plugin', 'plugin.json');
  const file = provider === 'claude'
    ? (existsFile(claude) ? claude : existsFile(codex) ? codex : null)
    : [codex, claude, cursor].find(existsFile) || null;
  if (!file) {
    return provider === 'claude'
      ? { file: null, value: {}, valid: true, present: false, error: null }
      : { file: null, value: {}, valid: false, present: false, error: 'required plugin manifest is missing' };
  }
  try {
    const value = JSON.parse(fs.readFileSync(file, 'utf8'));
    if (!value || typeof value !== 'object' || Array.isArray(value)) throw new Error('manifest root must be an object');
    if (provider === 'codex') {
      const ignored = [];
      if (value.name !== undefined && typeof value.name !== 'string') ignored.push('name');
      if (value.skills !== undefined && typeof value.skills !== 'string'
          && !(Array.isArray(value.skills) && value.skills.every((entry) => typeof entry === 'string'))) ignored.push('skills');
      const cleaned = { ...value };
      for (const field of ignored) delete cleaned[field];
      if (typeof cleaned.name === 'string' && !cleaned.name.trim()) delete cleaned.name;
      return { file, value: cleaned, valid: true, present: true, error: null, ignored };
    }
    if (typeof value.name !== 'string' || !/^[a-z0-9]+(?:-[a-z0-9]+)*$/.test(value.name)) {
      throw new Error('manifest name is required and must use lowercase words separated by hyphens');
    }
    for (const field of ['skills', 'commands']) {
      if (value[field] !== undefined && typeof value[field] !== 'string'
          && !(Array.isArray(value[field]) && value[field].every((entry) => typeof entry === 'string'))
          // Claude Code also accepts an object map of command name to a
          // `source` file or inline `content`.
          && !(field === 'commands' && commandMap(value[field]))) {
        throw new Error(`manifest ${field} must be a string or array of strings`);
      }
    }
    if (value.defaultEnabled !== undefined && typeof value.defaultEnabled !== 'boolean') {
      throw new Error('manifest defaultEnabled must be a boolean');
    }
    return { file, value, valid: true, present: true, error: null };
  } catch (error) {
    return { file, value: {}, valid: false, present: true, error: error.message };
  }
}

// A Codex plugin `skills` value replaces the default `skills` folder. Each
// entry must start with `./`, must not be `./` alone or contain `..`, and must
// stay inside the plugin; invalid entries are dropped, and when none remains
// the default folder is used. `.codex-plugin/migrated-command-skills` is added
// when present (codex-rs plugin-materialization manifest.rs, core-plugins
// loader.rs plugin_skill_roots).
function codexPluginSkillRoots(pluginRoot, manifest, warnings) {
  let configured = manifest && manifest.skills;
  if (typeof configured === 'string') configured = [configured];
  if (!Array.isArray(configured)) configured = [];
  const roots = [];
  for (const entry of configured) {
    if (!entry) continue;
    const relative = entry.startsWith('./') ? entry.slice(2) : null;
    if (relative === null || !relative || relative.split(isWindows ? /[\\/]/ : /\//).includes('..')
        || relative.startsWith('/') || (isWindows && (/^[\\]/.test(relative) || /^[A-Za-z]:/.test(relative)))) {
      warnings.push(`Ignored Codex plugin skill path ${entry}: it must start with ./ and stay inside the plugin.`);
      continue;
    }
    const candidate = path.resolve(pluginRoot, relative);
    if (!isWithin(candidate, pluginRoot)) {
      warnings.push(`Ignored plugin skill path outside its plugin: ${entry}`);
      continue;
    }
    roots.push(candidate);
  }
  if (!roots.length) roots.push(path.join(pluginRoot, 'skills'));
  roots.push(path.join(pluginRoot, '.codex-plugin', 'migrated-command-skills'));
  return [...new Set(roots)].filter(existsDirectory).sort(compareOrdinal);
}

function pluginSkillRoots(pluginRoot, provider, warnings, inspected = pluginManifest(pluginRoot, provider)) {
  const { file: manifestFile, value: manifest } = inspected;
  if (provider === 'codex') return codexPluginSkillRoots(pluginRoot, manifest, warnings);
  let configured = manifest && manifest.skills;
  if (typeof configured === 'string') configured = [configured];
  if (!Array.isArray(configured)) configured = [];
  const claudeManifest = !/\.codex-plugin[\\/]plugin\.json$/i.test(manifestFile || '');
  const hasConfiguredSkills = Object.prototype.hasOwnProperty.call(manifest || {}, 'skills');
  if (claudeManifest) configured = ['./skills', ...configured];
  else if (!claudeManifest && configured.length === 0) configured = ['skills'];
  configured = [...new Set(configured)];
  const roots = [];
  for (const relative of configured) {
    if (typeof relative !== 'string' || path.isAbsolute(relative)) continue;
    if (claudeManifest && !relative.startsWith('./') && relative !== '.') {
      warnings.push(`Ignored Claude plugin skill path that must start with ./: ${relative}`);
      continue;
    }
    const candidate = path.resolve(pluginRoot, relative);
    if (!isWithin(candidate, pluginRoot)) {
      warnings.push(`Ignored plugin skill path outside its plugin: ${relative}`);
      continue;
    }
    if (existsDirectory(candidate)) roots.push(candidate);
  }
  if (claudeManifest && !hasConfiguredSkills && !existsDirectory(path.join(pluginRoot, 'skills'))
      && existsFile(path.join(pluginRoot, 'SKILL.md'))) roots.unshift(pluginRoot);
  return roots;
}

function pluginRuntimeComponents(pluginRoot, manifest) {
  const components = [];
  if (manifest.mcpServers !== undefined || existsFile(path.join(pluginRoot, '.mcp.json'))) components.push('mcp');
  if (manifest.apps !== undefined || existsFile(path.join(pluginRoot, '.app.json'))) components.push('apps');
  if (manifest.hooks !== undefined || existsFile(path.join(pluginRoot, 'hooks', 'hooks.json'))) components.push('hooks');
  if (manifest.agents !== undefined || existsDirectory(path.join(pluginRoot, 'agents'))) components.push('agents');
  if (manifest.lspServers !== undefined || existsFile(path.join(pluginRoot, '.lsp.json'))) components.push('lsp');
  if (existsFile(path.join(pluginRoot, 'settings.json'))) components.push('settings');
  return components;
}

function discoverPluginContents(pluginRoot, metadata, candidates, disabled, warnings) {
  const inspected = pluginManifest(pluginRoot, metadata.provider);
  const { file: manifestFile, value: manifest } = inspected;
  if (!inspected.valid) {
    warnings.push(`Ignored malformed plugin manifest ${manifestFile || pluginRoot}: ${inspected.error}`);
    return;
  }
  for (const field of inspected.ignored || []) {
    warnings.push(`Ignored invalid ${field} in plugin manifest ${manifestFile}.`);
  }
  const namespace = skillAlias((manifest && manifest.name) || metadata.pluginName || path.basename(pluginRoot), 'plugin');
  // Codex qualifies plugin skill names with the manifest name, or the plugin
  // folder name without one.
  const codexNamespace = metadata.provider === 'codex' ? ((manifest && manifest.name) || path.basename(pluginRoot)) : null;
  const runtimeComponents = pluginRuntimeComponents(pluginRoot, manifest);
  for (const root of pluginSkillRoots(pluginRoot, metadata.provider, warnings, inspected)) {
    discoverSkillRoot(root, {
      ...metadata, namespace, codexNamespace, pluginName: namespace, pluginRootBoundary: pluginRoot, runtimeComponents,
      // A plugin skill path may name one folder holding SKILL.md directly.
      allowDirectSkillRoot: true,
      // Codex scans legacy plugin skill paths recursively.
      recursive: metadata.provider === 'codex' && canonical(root) !== canonical(pluginRoot),
    }, candidates, disabled, warnings);
  }
  // Codex exposes commands only through migrated-command-skills, so commands
  // folders are bridged for Claude manifests only, not Codex or Cursor ones.
  if (!/\.(?:codex|cursor)-plugin[\\/]plugin\.json$/i.test(manifestFile || '')) {
    // A manifest `commands` value replaces the default ./commands folder, as
    // Claude Code documents for plugin.json; list ./commands to keep it.
    const configuredCommands = manifest && manifest.commands;
    const commandEntries = [];
    if (commandMap(configuredCommands)) {
      for (const [name, entry] of Object.entries(configuredCommands).sort(([left], [right]) => compareOrdinal(left, right))) {
        if (typeof entry.source === 'string') commandEntries.push({ relative: entry.source, commandName: name });
        else warnings.push(`Ignored inline plugin command ${namespace}:${name}; only commands stored in a file are bridged.`);
      }
    } else {
      let commandRoots = configuredCommands;
      if (typeof commandRoots === 'string') commandRoots = [commandRoots];
      if (!Array.isArray(commandRoots)) commandRoots = ['./commands'];
      for (const relative of commandRoots) commandEntries.push({ relative, commandName: null });
    }
    for (const { relative, commandName } of commandEntries) {
      if (typeof relative !== 'string' || path.isAbsolute(relative)) continue;
      if (!relative.startsWith('./')) {
        warnings.push(`Ignored Claude plugin command path that must start with ./: ${relative}`);
        continue;
      }
      const commandRoot = path.resolve(pluginRoot, relative);
      if (commandName && !existsFile(commandRoot)) {
        warnings.push(`Ignored plugin command ${namespace}:${commandName}; its source is not a file: ${relative}`);
        continue;
      }
      if (isWithin(commandRoot, pluginRoot)) discoverClaudeCommands(commandRoot, candidates, warnings, {
        ...metadata, namespace, pluginRootBoundary: pluginRoot, runtimeComponents, commandName,
      }, disabled);
    }
  }
}

function discoverClaudePlugins(projectDir, repoRoot, candidates, disabled, warnings, globalOnly = false, settings = null) {
  if (!pluginEnabled) return;
  const registry = readJson(path.join(claudeHome, 'plugins', 'installed_plugins.json'), {});
  const enabled = (settings || mergedClaudeSettings(projectDir, repoRoot, globalOnly)).enabledPlugins;
  const plugins = registry && typeof registry.plugins === 'object' && registry.plugins ? registry.plugins : {};
  for (const [pluginId, installs] of Object.entries(plugins)) {
    if (!Array.isArray(installs)) continue;
    for (const install of installs) {
      if (!install || typeof install !== 'object') { warnings.push(`Ignored malformed Claude plugin record for ${pluginId}`); continue; }
      if (!pluginInstallApplies(install, projectDir, globalOnly)) continue;
      const installPath = typeof install.installPath === 'string' ? path.resolve(install.installPath) : null;
      if (!installPath || !existsDirectory(installPath)) continue;
      const { value: manifest } = pluginManifest(installPath, 'claude');
      if (enabled[pluginId] === false || (enabled[pluginId] === undefined && manifest && manifest.defaultEnabled === false)) continue;
      discoverPluginContents(installPath, {
        provider: 'claude', kind: 'claude-plugin', sourceTag: skillAlias(pluginId.split('@')[0]),
        priority: 7000, pluginName: pluginId.split('@')[0],
      }, candidates, disabled, warnings);
    }
  }
}

// Codex version directory names (codex-rs core-plugin-common installed.rs).
function validPluginVersionSegment(value) {
  return typeof value === 'string' && /^[A-Za-z0-9.+_-]+$/.test(value) && value !== '.' && value !== '..';
}

function parseSemver(value) {
  const match = String(value).match(/^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-((?:0|[1-9]\d*|\d*[A-Za-z-][0-9A-Za-z-]*)(?:\.(?:0|[1-9]\d*|\d*[A-Za-z-][0-9A-Za-z-]*))*))?(?:\+([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?$/);
  if (!match) return null;
  return {
    core: match.slice(1, 4).map((part) => BigInt(part)),
    pre: match[4] ? match[4].split('.') : [], build: match[5] ? match[5].split('.') : [],
  };
}

function compareIdentifiers(left, right) {
  for (let index = 0; index < Math.max(left.length, right.length); index += 1) {
    if (index >= left.length) return -1;
    if (index >= right.length) return 1;
    const leftNumeric = /^\d+$/.test(left[index]);
    const rightNumeric = /^\d+$/.test(right[index]);
    if (leftNumeric && rightNumeric) {
      const difference = BigInt(left[index]) - BigInt(right[index]);
      if (difference !== 0n) return difference < 0n ? -1 : 1;
    } else if (leftNumeric !== rightNumeric) return leftNumeric ? -1 : 1;
    else if (left[index] !== right[index]) return compareOrdinal(left[index], right[index]);
  }
  return 0;
}

// Semver ordering when both names parse (the Rust semver crate also orders
// build metadata), and plain ordinal comparison otherwise, like Codex.
function comparePluginVersions(left, right) {
  const a = parseSemver(left);
  const b = parseSemver(right);
  if (!a || !b) return compareOrdinal(left, right);
  for (let index = 0; index < 3; index += 1) {
    if (a.core[index] !== b.core[index]) return a.core[index] < b.core[index] ? -1 : 1;
  }
  if (a.pre.length === 0 || b.pre.length === 0) {
    if (a.pre.length !== b.pre.length) return a.pre.length === 0 ? 1 : -1;
  } else {
    const pre = compareIdentifiers(a.pre, b.pre);
    if (pre !== 0) return pre;
  }
  return compareIdentifiers(a.build, b.build);
}

// The version directory Codex loads: `local` when present, otherwise the
// highest version (codex-rs core-plugin-common installed.rs
// active_plugin_version).
function activePluginVersion(pluginBaseRoot) {
  let entries;
  try { entries = fs.readdirSync(pluginBaseRoot, { withFileTypes: true }); } catch { return null; }
  const versions = entries.filter((entry) => entry.isDirectory() && validPluginVersionSegment(entry.name))
    .map((entry) => entry.name).sort(comparePluginVersions);
  if (versions.length === 0) return null;
  return versions.includes('local') ? 'local' : versions[versions.length - 1];
}

function validCodexPluginName(value) {
  return /^[A-Za-z0-9._-]+$/.test(value) && !value.startsWith('.') && !value.endsWith('.') && !value.includes('..');
}

// Reads which plugins Codex has installed and enabled without running the
// Codex CLI: `[plugins."<name>@<marketplace>"]` entries (enabled unless
// `enabled = false`, with `[plugins._default]` as the fallback) across the
// system, user, and trusted project config layers, gated by
// `[features] plugins`. Content is the active version directory below
// `$CODEX_HOME/plugins/cache/<marketplace>/<name>/`.
function codexConfiguredPlugins(projectDir, repoRoot, globalOnly, configFiles = null) {
  const plugins = new Map();
  let defaultEnabled;
  let featureEnabled = true;
  const booleanValue = (raw) => (/^(?:true|false)$/.test(String(raw).trim()) ? String(raw).trim() === 'true' : undefined);
  const setPlugin = (id, enabled) => {
    if (id === '_default') { if (enabled !== undefined) defaultEnabled = enabled; return; }
    const current = plugins.has(id) ? plugins.get(id) : undefined;
    plugins.set(id, enabled === undefined ? current : enabled);
  };
  for (const file of (configFiles || codexConfigFiles(projectDir, repoRoot, globalOnly))) {
    const source = readCachedTextFile(file);
    if (source === null) continue;
    let table = [];
    for (const { line } of tomlLogicalLines(source)) {
      const header = parseTomlHeader(line);
      if (header) {
        table = header.array ? null : header.keys;
        if (table && table.length === 2 && table[0] === 'plugins') setPlugin(table[1], undefined);
        continue;
      }
      if (/^\s*\[/.test(line)) { table = null; continue; }
      if (!table) continue;
      const assignment = tomlAssignment(line);
      if (!assignment) continue;
      const keys = [...table, ...assignment.keys];
      if (keys.length === 2 && keys[0] === 'features' && keys[1] === 'plugins') {
        const value = booleanValue(assignment.value);
        if (value !== undefined) featureEnabled = value;
      } else if (keys.length === 3 && keys[0] === 'plugins' && keys[2] === 'enabled') {
        setPlugin(keys[1], booleanValue(assignment.value));
      } else if (keys.length === 2 && keys[0] === 'plugins') {
        const inline = assignment.value.match(/^\{([\s\S]*)\}$/);
        if (!inline) continue;
        let enabled;
        for (const piece of splitTomlTopLevel(inline[1])) {
          const field = tomlAssignment(piece);
          if (field && field.keys.length === 1 && field.keys[0] === 'enabled') enabled = booleanValue(field.value);
        }
        setPlugin(keys[1], enabled);
      }
    }
  }
  if (!featureEnabled) return { featureEnabled, plugins: [] };
  const cacheRoot = path.join(codexHome, 'plugins', 'cache');
  const result = [];
  for (const [pluginId, configured] of [...plugins].sort(([left], [right]) => compareOrdinal(left, right))) {
    const separator = pluginId.lastIndexOf('@');
    const name = separator > 0 ? pluginId.slice(0, separator) : '';
    const marketplaceName = separator > 0 ? pluginId.slice(separator + 1) : '';
    if (!validCodexPluginName(name) || !/^[A-Za-z0-9_-]+$/.test(marketplaceName)) continue;
    const enabled = configured !== undefined ? configured : defaultEnabled !== undefined ? defaultEnabled : true;
    if (!enabled) continue;
    const version = activePluginVersion(path.join(cacheRoot, marketplaceName, name));
    if (!version) continue;
    result.push({ pluginId, name, marketplaceName, version, installed: true, enabled: true });
  }
  return { featureEnabled, plugins: result };
}

function codexPluginInventory(warnings, projectDir, repoRoot, globalOnly = false, configFiles = null) {
  if (!pluginEnabled) return [];
  if (process.env.CLAUDEX_TEST_CODEX_PLUGIN_LIST_FILE) {
    const fixture = readJson(process.env.CLAUDEX_TEST_CODEX_PLUGIN_LIST_FILE, {});
    const list = Array.isArray(fixture) ? fixture : fixture && fixture.installed;
    return Array.isArray(list) ? list : [];
  }
  return codexConfiguredPlugins(projectDir, repoRoot, globalOnly, configFiles).plugins;
}

function discoverCodexPlugins(candidates, disabled, warnings, projectDir, repoRoot, globalOnly = false, configFiles = null) {
  const inventory = codexPluginInventory(warnings, projectDir, repoRoot, globalOnly, configFiles);
  const cacheRoot = path.join(codexHome, 'plugins', 'cache');
  for (const plugin of inventory) {
    if (!plugin || typeof plugin !== 'object') { warnings.push('Ignored malformed Codex plugin record.'); continue; }
    if (plugin.installed === false || plugin.enabled === false) continue;
    const marketplace = safeCacheSegment(plugin.marketplaceName || 'plugin');
    const rawPluginName = plugin.name || String(plugin.pluginId || '').split('@')[0] || 'plugin';
    const cachePluginName = safeCacheSegment(rawPluginName);
    const version = safeCacheSegment(plugin.version || 'local');
    const roots = [];
    if (marketplace && cachePluginName && version) roots.push(path.join(cacheRoot, marketplace, cachePluginName, version));
    if (plugin.source && typeof plugin.source.path === 'string' && path.isAbsolute(plugin.source.path)) roots.push(plugin.source.path);
    const pluginRoot = roots.find(existsDirectory);
    if (!pluginRoot) continue;
    discoverPluginContents(pluginRoot, {
      provider: 'codex', kind: 'codex-plugin', sourceTag: skillAlias(rawPluginName),
      priority: 8000, pluginName: rawPluginName,
    }, candidates, disabled, warnings);
  }
}

function uniqueCandidates(candidates) {
  const seen = new Set();
  const result = [];
  for (const candidate of candidates.sort((a, b) => a.priority - b.priority || compareOrdinal(a.source, b.source))) {
    const key = `${candidate.realSource}\u0000${candidate.namespace || ''}\u0000${candidate.baseName.toLowerCase()}`;
    if (seen.has(key)) continue;
    seen.add(key);
    result.push(candidate);
  }
  return result;
}

function allocateAlias(used, requested) {
  const base = skillAlias(requested);
  let alias = base;
  let suffix = 2;
  // Truncation can leave a trailing hyphen; trim it so `prefix-N` is already
  // a normalized alias and validates unchanged when the snapshot is reused.
  while (used.has(alias.toLowerCase())) {
    alias = `${base.slice(0, Math.max(1, 62 - String(suffix).length)).replace(/-+$/, '')}-${suffix++}`;
  }
  used.add(alias.toLowerCase());
  return alias;
}

function assignAliases(candidates, nativeNames) {
  const groups = new Map();
  for (const candidate of candidates.filter((item) => !item.namespace)) {
    const key = candidate.baseName.toLowerCase();
    if (!groups.has(key)) groups.set(key, []);
    groups.get(key).push(candidate);
  }
  const used = new Set(nativeNames);
  const mappings = [];
  for (const group of groups.values()) {
    const preferred = group[0].baseName;
    const nativeCollision = nativeNames.has(preferred.toLowerCase());
    if (!nativeCollision) mappings.push({ alias: allocateAlias(used, preferred), candidate: group[0], collisionAlias: false });
    if (nativeCollision || group.length > 1) {
      for (const candidate of group) {
        mappings.push({ alias: allocateAlias(used, `${candidate.sourceTag}-${candidate.baseName}`), candidate, collisionAlias: true });
      }
    }
  }
  return mappings.sort((a, b) => compareOrdinal(a.alias, b.alias));
}

function assignPluginAliases(candidates, nativePluginNames = new Set()) {
  const namespaces = new Map();
  for (const candidate of candidates.filter((item) => item.namespace)) {
    const namespace = skillAlias(candidate.namespace, 'plugin');
    if (!namespaces.has(namespace)) namespaces.set(namespace, []);
    namespaces.get(namespace).push(candidate);
  }
  const usedNamespaces = new Set(nativePluginNames);
  const mappings = [];
  for (const [namespace, entries] of namespaces) {
    const publishedNamespace = usedNamespaces.has(namespace)
      ? allocateAlias(usedNamespaces, `imported-${namespace}`)
      : allocateAlias(usedNamespaces, namespace);
    const used = new Set();
    const groups = new Map();
    for (const candidate of entries) {
      const key = candidate.baseName.toLowerCase();
      if (!groups.has(key)) groups.set(key, []);
      groups.get(key).push(candidate);
    }
    for (const group of groups.values()) {
      mappings.push({ namespace: publishedNamespace, alias: allocateAlias(used, group[0].baseName), candidate: group[0], collisionAlias: false });
      if (group.length > 1) {
        for (const candidate of group.slice(1)) {
          mappings.push({ namespace: publishedNamespace, alias: allocateAlias(used, `${candidate.sourceTag}-${candidate.baseName}`), candidate, collisionAlias: true });
        }
      }
    }
  }
  return mappings.sort((a, b) => compareOrdinal(`${a.namespace}:${a.alias}`, `${b.namespace}:${b.alias}`));
}

function assignPluginShortcuts(mappings, standaloneMappings, nativeNames) {
  const used = new Set(nativeNames);
  for (const mapping of standaloneMappings) used.add(mapping.alias.toLowerCase());
  const namespaces = new Map();
  for (const mapping of mappings) {
    if (!namespaces.has(mapping.namespace)) namespaces.set(mapping.namespace, []);
    namespaces.get(mapping.namespace).push(mapping);
  }
  const shortcuts = [];
  for (const [namespace, entries] of namespaces) {
    if (entries.length !== 1) continue;
    const mapping = entries[0];
    const sourceNamespace = skillAlias(mapping.candidate.namespace, 'plugin');
    if (mapping.alias.toLowerCase() !== sourceNamespace.toLowerCase()) continue;
    const shortcut = namespace.toLowerCase();
    if (used.has(shortcut)) continue;
    used.add(shortcut);
    shortcuts.push({
      alias: namespace,
      candidate: mapping.candidate,
      collisionAlias: false,
      shortcutFor: `${namespace}:${mapping.alias}`,
    });
  }
  return shortcuts.sort((a, b) => compareOrdinal(a.alias, b.alias));
}

function sensitivePath(relative) {
  const normalized = relative.replace(/\\/g, '/').toLowerCase();
  const base = path.posix.basename(normalized);
  const matches = (suffix) => normalized === suffix || normalized.endsWith(`/${suffix}`);
  if (base === '.env' || (/^\.env\./.test(base) && !/\.(?:example|sample|template)$/.test(base))) return true;
  if (['.npmrc', '.pypirc', '.netrc', '.git-credentials', '.credentials.json', 'credentials',
    'credentials.json', 'auth.json', 'id_rsa', 'id_ed25519'].includes(base)) return true;
  return matches('.aws/credentials')
    || matches('.config/gcloud/application_default_credentials.json')
    || matches('.config/gh/hosts.yml')
    || matches('.config/glab-cli/config.yml')
    || matches('.docker/config.json')
    || matches('.kube/config');
}

function sensitiveContent(buffer) {
  return /-----BEGIN (?:(?:RSA |EC |OPENSSH |DSA |ENCRYPTED )?PRIVATE KEY|PGP PRIVATE KEY BLOCK)-----/.test(buffer.toString('utf8'));
}

function scanTree(sourceRoot, excludePluginRuntime = false, allowedBoundary = sourceRoot) {
  const root = canonical(sourceRoot);
  const boundary = canonical(allowedBoundary || sourceRoot);
  const boundaryLabel = root === boundary ? 'root' : 'trust boundary';
  if (!existsDirectory(root)) throw new Error(`skill source is not a directory: ${sourceRoot}`);
  if (!isWithin(root, boundary)) throw new Error(`skill source is outside its trust boundary: ${sourceRoot}`);
  const files = [];
  let totalBytes = 0;
  const activeDirectories = new Set();

  const walk = (physicalDirectory, logicalPrefix, depth) => {
    if (depth > MAX_DEPTH) throw new Error(`skill tree exceeds ${MAX_DEPTH} levels`);
    const realDirectory = canonical(physicalDirectory);
    if (!isWithin(realDirectory, boundary)) throw new Error(`skill support path escapes its ${boundaryLabel}: ${logicalPrefix || '.'}`);
    if (activeDirectories.has(realDirectory)) throw new Error(`skill tree contains a directory cycle: ${logicalPrefix || '.'}`);
    activeDirectories.add(realDirectory);
    let entries = fs.readdirSync(physicalDirectory, { withFileTypes: true });
    entries = entries.sort((a, b) => compareOrdinal(a.name, b.name));
    for (const entry of entries) {
      const logical = logicalPrefix ? path.join(logicalPrefix, entry.name) : entry.name;
      if (excludePluginRuntime && !logicalPrefix && [
        '.claude-plugin', '.codex-plugin', '.cursor-plugin', '.mcp.json', '.app.json', '.lsp.json',
        'agents', 'commands', 'hooks', 'settings.json', 'skills',
      ].includes(entry.name.toLowerCase())) continue;
      const physical = path.join(physicalDirectory, entry.name);
      const stat = fs.lstatSync(physical);
      let resolved = path.join(realDirectory, entry.name);
      let targetStat = stat;
      if (stat.isSymbolicLink()) {
        resolved = canonical(physical);
        if (!isWithin(resolved, boundary)) throw new Error(`skill support symlink escapes its ${boundaryLabel}: ${logical}`);
        targetStat = fs.statSync(resolved);
      }
      if (targetStat.isDirectory()) {
        walk(resolved, logical, depth + 1);
        continue;
      }
      if (!targetStat.isFile()) throw new Error(`skill tree contains unsupported file type: ${logical}`);
      // A harmless link name (or a file below a linked directory) may resolve
      // to a credential file elsewhere inside the trust boundary, so the
      // resolved real path is filtered as well as the published name.
      if (sensitivePath(logical) || sensitivePath(resolved)) {
        throw new Error(`skill tree contains a sensitive file: ${logical}`);
      }
      if (targetStat.size > MAX_FILE_BYTES) throw new Error(`skill file exceeds ${MAX_FILE_BYTES} bytes: ${logical}`);
      if (files.length + 1 > MAX_FILES) throw new Error(`skill tree exceeds ${MAX_FILES} files`);
      totalBytes += targetStat.size;
      if (totalBytes > MAX_TREE_BYTES) throw new Error(`skill tree exceeds ${MAX_TREE_BYTES} bytes`);
      const fingerprint = cachedFileFingerprint(resolved, targetStat, resolved);
      if (fingerprint.sensitive) throw new Error(`skill tree contains material that resembles a private key: ${logical}`);
      files.push({
        relative: logical.split(path.sep).join('/'), source: resolved, size: targetStat.size,
        mode: targetStat.mode & 0o777, digest: fingerprint.digest,
      });
    }
    activeDirectories.delete(realDirectory);
  };
  walk(root, '', 0);
  const signature = crypto.createHash('sha256').update(JSON.stringify(files.map(({ relative, size, mode, digest }) => ({
    relative, size, mode, digest,
  })))).digest('hex');
  return { root, files, signature };
}

function prepareCandidates(candidates, warnings) {
  const prepared = [];
  for (const candidate of candidates) {
    try {
      if (candidate.commandFile) {
        const linkStat = fs.lstatSync(candidate.commandFile);
        const resolved = canonical(candidate.commandFile);
        if (candidate.commandBoundary && !isWithin(resolved, candidate.commandBoundary)) {
          throw new Error('legacy command symlink escapes its command boundary');
        }
        if (sensitivePath(candidate.commandFile) || sensitivePath(resolved)) {
          throw new Error('legacy command points to a sensitive file');
        }
        const stat = linkStat.isSymbolicLink() ? fs.statSync(resolved) : linkStat;
        if (!stat.isFile()) throw new Error('legacy command is not a file');
        if (stat.size > MAX_FILE_BYTES) throw new Error(`legacy command exceeds ${MAX_FILE_BYTES} bytes`);
        const fingerprint = cachedFileFingerprint(resolved, stat, resolved);
        if (fingerprint.sensitive) throw new Error('legacy command contains material that resembles a private key');
        candidate.tree = {
          root: path.dirname(resolved),
          files: [{ relative: 'SKILL.md', source: resolved, size: stat.size, mode: 0o600, digest: fingerprint.digest }],
          signature: fingerprint.digest,
        };
      } else candidate.tree = scanTree(candidate.source, candidate.excludePluginRuntime, candidate.scanBoundary || candidate.source);
      prepared.push(candidate);
    } catch (error) {
      if (error instanceof SourceChangedError) throw error;
      warnings.push(`Ignored unsafe or unreadable skill ${candidate.source}: ${error.message}`);
    }
  }
  return prepared;
}

function verifiedBytes(file) {
  const bytes = fs.readFileSync(file.source);
  const digest = crypto.createHash('sha256').update(bytes).digest('hex');
  if (bytes.length !== file.size || digest !== file.digest) throw new SourceChangedError(`skill changed while staging: ${file.relative}`);
  return bytes;
}

function writeExclusive(file, bytes, mode) {
  fs.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
  fs.writeFileSync(file, bytes, { flag: 'wx', mode: mode || 0o600 });
  if (!isWindows) fs.chmodSync(file, mode || 0o600);
}

// Discovery validates <root>/SKILL.md. On a case-sensitive filesystem a stray
// skill.md may also exist and sort first, so publish the exact spelling and
// fall back to another case only where it is the file the OS resolved.
function primarySkillFile(files) {
  return files.find((file) => file.relative === 'SKILL.md')
    || files.find((file) => file.relative.toLowerCase() === 'skill.md');
}

function adaptedMarkdown(candidate, alias, modelMappings) {
  const skillEntry = primarySkillFile(candidate.tree.files);
  if (!skillEntry) throw new Error(`skill has no SKILL.md snapshot: ${candidate.source}`);
  let markdown = verifiedBytes(skillEntry).toString('utf8');
  if (candidate.provider === 'codex' && !candidate.commandFile) {
    // The alias came from the identity discovery validated; publish only the
    // same document, never one that changed or differs since discovery.
    const identity = codexSkillIdentity(markdown, path.basename(candidate.source));
    if (!identity.valid || skillAlias(identity.name) !== candidate.baseName) {
      throw new SourceChangedError(`skill identity changed after discovery: ${candidate.source}`);
    }
  }
  if (candidate.commandFile) {
    const parsed = frontmatter(markdown);
    if (!parsed) markdown = `---\ndescription: Imported Claude command ${alias}\n---\n\n${markdown}`;
    else if (!parsed.body.trim()) markdown = setFrontmatterField(markdown, 'description', `Imported Claude command ${alias}`);
  }
  markdown = setFrontmatterField(markdown, 'name', alias);
  if (candidate.overrideState === 'name-only') {
    markdown = setFrontmatterField(markdown, 'description', '""');
    markdown = setFrontmatterField(markdown, 'when_to_use', '""');
  }
  const remapped = remapClaudeModel(markdown);
  markdown = remapped.markdown;
  if (candidate.manualOnly || candidate.overrideState === 'user-invocable-only') markdown = ensureManualOnly(markdown);
  modelMappings.push(...remapped.mappings.map((mapping) => ({ ...mapping, source: candidate.source })));
  return markdown;
}

function materializeCandidate(mapping, destination, modelMappings) {
  fs.mkdirSync(destination, { recursive: true, mode: 0o700 });
  writeExclusive(path.join(destination, 'SKILL.md'), Buffer.from(adaptedMarkdown(mapping.candidate, mapping.alias, modelMappings)), 0o600);
  if (mapping.candidate.commandFile) return;
  for (const file of mapping.candidate.tree.files) {
    if (file.relative.toLowerCase() === 'skill.md') continue;
    const target = path.resolve(destination, ...file.relative.split('/'));
    const relativeTarget = path.relative(path.resolve(destination), target);
    if (relativeTarget === '..' || relativeTarget.startsWith(`..${path.sep}`) || path.isAbsolute(relativeTarget)) {
      throw new Error(`invalid skill support path: ${file.relative}`);
    }
    writeExclusive(target, verifiedBytes(file), file.mode);
  }
}

function materializeShortcutCandidate(mapping, destination, canonicalDestination, modelMappings) {
  fs.mkdirSync(destination, { recursive: true, mode: 0o700 });
  writeExclusive(path.join(destination, 'SKILL.md'), Buffer.from(adaptedMarkdown(mapping.candidate, mapping.alias, modelMappings)), 0o600);
  if (mapping.candidate.commandFile) return;
  for (const file of mapping.candidate.tree.files) {
    if (file.relative.toLowerCase() === 'skill.md') continue;
    const segments = file.relative.split('/');
    const source = path.resolve(canonicalDestination, ...segments);
    const target = path.resolve(destination, ...segments);
    const relativeTarget = path.relative(path.resolve(destination), target);
    if (relativeTarget === '..' || relativeTarget.startsWith(`..${path.sep}`) || path.isAbsolute(relativeTarget)
        || !isWithin(source, canonicalDestination) || !existsFile(source)) {
      throw new Error(`invalid skill shortcut support path: ${file.relative}`);
    }
    fs.mkdirSync(path.dirname(target), { recursive: true, mode: 0o700 });
    try { fs.linkSync(source, target); }
    catch { writeExclusive(target, verifiedBytes(file), file.mode); }
  }
}

function verifiedInstructionBytes(file) {
  const bytes = fs.readFileSync(file.realSource);
  const digest = crypto.createHash('sha256').update(bytes).digest('hex');
  if (bytes.length !== file.size || digest !== file.digest) {
    throw new SourceChangedError(`Codex instructions changed while staging: ${file.source}`);
  }
  return Buffer.from(bytes.toString('utf8').trim(), 'utf8');
}

function utf8Prefix(buffer, limit) {
  if (buffer.length <= limit) return buffer;
  let text = buffer.subarray(0, Math.max(0, limit)).toString('utf8');
  if (text.endsWith('\uFFFD')) text = text.slice(0, -1);
  return Buffer.from(text, 'utf8');
}

function materializeInstructions(instructions, stage) {
  const chunks = [];
  const records = [];
  let written = 0;
  for (const file of instructions.files) {
    const bytes = verifiedInstructionBytes(file);
    const separator = written > 0 && file.includedBytes > 0 ? Buffer.from('\n\n') : Buffer.alloc(0);
    const content = utf8Prefix(bytes, file.includedBytes);
    if (content.length > 0) {
      chunks.push(separator, content);
      written += separator.length + content.length;
    }
    records.push({
      scope: file.scope, source: file.source, name: file.name,
      includedBytes: content.length, truncated: content.length < bytes.length,
    });
  }
  if (written > 0) writeExclusive(path.join(stage, 'CLAUDE.md'), Buffer.concat(chunks), 0o600);
  return records;
}

function currentInstructionSignature(instructions) {
  if (instructions.signature === 'off') return 'off';
  const files = instructions.files.map((file) => {
    const bytes = fs.readFileSync(file.realSource);
    if (bytes.length !== file.size) throw new SourceChangedError(`Codex instructions changed while publishing: ${file.source}`);
    return {
      scope: file.scope, source: file.realSource, size: bytes.length,
      digest: crypto.createHash('sha256').update(bytes).digest('hex'),
      renderedSize: Buffer.byteLength(bytes.toString('utf8').trim(), 'utf8'), includedBytes: file.includedBytes,
    };
  });
  return crypto.createHash('sha256').update(JSON.stringify({
    files, maxBytes: instructions.maxBytes, fallbackFilenames: instructions.fallbackFilenames,
    projectTrusted: instructions.projectTrusted,
  })).digest('hex');
}

function sourceSignature(mapping) {
  return {
    alias: mapping.alias, namespace: mapping.namespace || null,
    source: mapping.candidate.realSource, kind: mapping.candidate.kind,
    tree: mapping.candidate.tree.signature, manualOnly: mapping.candidate.manualOnly,
    overrideState: mapping.candidate.overrideState || 'on',
    shortcutFor: mapping.shortcutFor || null,
    runtimeComponents: mapping.candidate.runtimeComponents || [],
  };
}

function generationLimits() {
  const testValue = (name) => {
    if (process.env.NODE_ENV !== 'test') return null;
    const value = Number(process.env[name]);
    return Number.isSafeInteger(value) && value > 0 ? value : null;
  };
  return {
    files: testValue('CLAUDEX_TEST_GENERATION_MAX_FILES') || MAX_GENERATION_FILES,
    bytes: testValue('CLAUDEX_TEST_GENERATION_MAX_BYTES') || MAX_GENERATION_BYTES,
  };
}

function candidateCost(candidate) {
  return {
    files: candidate.tree.files.length,
    bytes: candidate.tree.files.reduce((total, file) => total + file.size, 0) + GENERATION_SKILL_SLACK_BYTES,
  };
}

// Admit skills in precedence order (lower priority value first, then source
// path) while the generation stays within its bounds. A skill that does not
// fit is left out with a warning; a launch never fails for the total size.
function applyGenerationBudget(candidates, instructionBytes, warnings, nativeNames = new Set()) {
  const limits = generationLimits();
  let files = GENERATION_RESERVED_FILES + 1;
  let bytes = GENERATION_RESERVED_BYTES + instructionBytes;
  const kept = new Set();
  const omitted = [];
  const standaloneNameCounts = new Map();
  for (const candidate of candidates) {
    if (candidate.namespace) continue;
    const key = candidate.baseName.toLowerCase();
    standaloneNameCounts.set(key, (standaloneNameCounts.get(key) || 0) + 1);
  }
  const seenStandalonePrimary = new Set();
  const ordered = [...candidates].sort((left, right) => left.priority - right.priority
    || compareOrdinal(left.source, right.source));
  for (const candidate of ordered) {
    const baseCost = candidateCost(candidate);
    let multiplier = 1;
    if (!candidate.namespace) {
      const key = candidate.baseName.toLowerCase();
      const groupSize = standaloneNameCounts.get(key) || 1;
      const nativeCollision = nativeNames.has(key);
      if (!nativeCollision && groupSize > 1 && !seenStandalonePrimary.has(key)) {
        // First skill in a colliding group receives both the short alias and a
        // disambiguated collision alias.
        multiplier = 2;
      }
    }
    const costFiles = baseCost.files * multiplier;
    const costBytes = baseCost.bytes * multiplier;
    if (files + costFiles > limits.files || bytes + costBytes > limits.bytes) {
      omitted.push(candidate);
      continue;
    }
    if (!candidate.namespace) seenStandalonePrimary.add(candidate.baseName.toLowerCase());
    files += costFiles;
    bytes += costBytes;
    kept.add(candidate);
  }
  if (omitted.length) {
    warnings.push(`Left out ${omitted.length} skill(s) because all bridged skills together exceed ${limits.files} files or ${limits.bytes} bytes; higher precedence skills were kept.`);
    for (const candidate of omitted) {
      const cost = candidateCost(candidate);
      warnings.push(`Left out skill ${candidate.namespace ? `${candidate.namespace}:` : ''}${candidate.baseName} (${cost.files} files, ${cost.bytes - GENERATION_SKILL_SLACK_BYTES} bytes) from ${candidate.source} to stay within the snapshot limit.`);
    }
  }
  return {
    kept: candidates.filter((candidate) => kept.has(candidate)),
    // Plugin shortcuts copy their skill a second time; keep those that fit.
    fitShortcuts(shortcuts) {
      const result = [];
      for (const shortcut of shortcuts) {
        const cost = candidateCost(shortcut.candidate);
        if (files + cost.files > limits.files || bytes + cost.bytes > limits.bytes) {
          warnings.push(`Left out the /${shortcut.alias} shortcut to stay within the snapshot limit; /${shortcut.shortcutFor} remains available.`);
          continue;
        }
        files += cost.files;
        bytes += cost.bytes;
        result.push(shortcut);
      }
      return result;
    },
  };
}

function discover(projectDir, scopeMode = SCOPE_PROJECT, insideSync = false) {
  if (!insideSync) resetRunCaches();
  const globalOnly = scopeMode === SCOPE_GLOBAL_ONLY;
  const warnings = [];
  const candidates = [];
  const repoRoot = globalOnly ? null : findRepoRoot(projectDir);
  const codexConfig = effectiveCodexProjectConfig(projectDir, repoRoot, globalOnly);
  const instructions = discoverInstructions(projectDir, repoRoot, warnings, codexConfig, globalOnly);
  const directories = globalOnly ? [] : ancestry(projectDir, repoRoot);
  const disabled = parseDisabledCodexSkills(warnings);
  const claudeSettings = mergedClaudeSettings(projectDir, repoRoot, globalOnly);
  const nativeClaudeSettings = mergedClaudeSettings(projectDir, repoRoot, globalOnly, configDir);
  const nativeNames = discoverNativeReservedNames(globalOnly ? null : projectDir, repoRoot);
  const nativePluginNames = discoverNativePluginNames(projectDir, globalOnly, nativeClaudeSettings);
  nativePluginNames.add('claudex-codex-skill-references');

  discoverClaudePersonalSkills(path.join(claudeHome, 'skills'), claudeSettings, candidates, disabled, warnings);
  discoverClaudeCommands(path.join(claudeHome, 'commands'), candidates, warnings, {
    skillOverrides: claudeSettings.skillOverrides,
  }, disabled);

  directories.forEach((directory, index) => {
    const offset = Math.min(index, 999);
    discoverSkillRoot(path.join(directory, '.agents', 'skills'), {
      provider: 'codex', kind: 'codex-project', sourceTag: index === 0 ? 'codex-project' : `codex-parent-${index}`,
      priority: 3000 + offset, projectBoundary: repoRoot, recursive: true,
    }, candidates, disabled, warnings);
    discoverSkillRoot(path.join(directory, '.codex', 'skills'), {
      provider: 'codex', kind: 'codex-project-legacy', sourceTag: index === 0 ? 'codex-project-legacy' : `codex-parent-legacy-${index}`,
      priority: 4000 + offset, projectBoundary: repoRoot, recursive: true,
    }, candidates, disabled, warnings);
  });

  discoverSkillRoot(path.join(home, '.agents', 'skills'), {
    provider: 'codex', kind: 'codex-user', sourceTag: 'codex', priority: 5000, recursive: true,
  }, candidates, disabled, warnings);
  // The hidden .system folder is pruned here and scanned separately below.
  discoverSkillRoot(path.join(codexHome, 'skills'), {
    provider: 'codex', kind: 'codex-legacy', sourceTag: 'codex-legacy', priority: 6000, recursive: true,
  }, candidates, disabled, warnings);
  // Codex ships its built-in skills below CODEX_HOME/skills/.system rather
  // than directly below the ordinary user skill root. They are visible in
  // Codex's skill picker and must therefore be visible in Claudex too. Keep
  // them lower precedence than user/admin sources so a user-installed skill
  // with the same identity retains the short alias.
  if (codexBundledSkillsEnabled(codexConfig.configFiles)) {
    discoverSkillRoot(path.join(codexHome, 'skills', '.system'), {
      provider: 'codex', kind: 'codex-system', sourceTag: 'codex-system', priority: 9000,
    }, candidates, disabled, warnings);
  }
  discoverSkillRoot(codexAdminSkillsRoot(), {
    provider: 'codex', kind: 'codex-admin', sourceTag: 'codex-admin', priority: 6500, recursive: true,
  }, candidates, disabled, warnings);

  for (const extra of String(process.env.CLAUDEX_SKILL_EXTRA_DIRS || '').split(path.delimiter).filter(Boolean)) {
    discoverSkillRoot(path.resolve(expandHome(extra)), {
      provider: 'shared', kind: 'extra', sourceTag: 'extra', priority: 6600, allowDirectSkillRoot: true,
    }, candidates, disabled, warnings);
  }

  discoverClaudePlugins(projectDir, repoRoot, candidates, disabled, warnings, globalOnly, claudeSettings);
  discoverCodexPlugins(candidates, disabled, warnings, projectDir, repoRoot, globalOnly, codexConfig.configFiles);
  const prepared = uniqueCandidates(prepareCandidates(candidates, warnings));
  const allowPluginDirs = !claudeSettings.disableSideloadFlags;
  const strictSkills = claudeSettings.strictPluginOnlyCustomization === true
    || (Array.isArray(claudeSettings.strictPluginOnlyCustomization)
      && claudeSettings.strictPluginOnlyCustomization.some((entry) => entry.toLowerCase() === 'skills'));
  const strictCommands = claudeSettings.strictPluginOnlyCustomization === true
    || (Array.isArray(claudeSettings.strictPluginOnlyCustomization)
      && claudeSettings.strictPluginOnlyCustomization.some((entry) => entry.toLowerCase() === 'commands'));
  if (!allowPluginDirs) warnings.push(
    'Managed Claude settings disable --plugin-dir sideloading; imported skills from plugins and $skill reference hooks were omitted. Ask an administrator to install or allow those plugins.',
  );
  if (strictSkills) warnings.push(
    'Managed Claude settings require skills to come from plugins; standalone imported skills were omitted while plugin skills remain available.',
  );
  if (strictCommands && !strictSkills) warnings.push(
    'Managed Claude settings require commands to come from plugins; standalone imported commands were omitted while unrelated skills remain available.',
  );
  const publishable = prepared.filter((candidate) => (candidate.namespace
    ? allowPluginDirs
    : candidate.kind === 'claude-command' ? !strictCommands : !strictSkills));
  const budget = applyGenerationBudget(publishable, instructions.renderedBytes, warnings, nativeNames);
  const unique = budget.kept;
  const standalone = unique.filter((candidate) => !candidate.namespace);
  const mappings = assignAliases(standalone, nativeNames);
  const pluginMappings = allowPluginDirs ? assignPluginAliases(unique, nativePluginNames) : [];
  const shortcutMappings = allowPluginDirs && !strictSkills
    ? budget.fitShortcuts(assignPluginShortcuts(pluginMappings, mappings, nativeNames))
    : [];
  return {
    mappings,
    pluginMappings,
    shortcutMappings,
    instructions,
    warnings,
    repoRoot,
    scopeMode,
    allowPluginDirs,
    strictSkills,
    strictCommands,
  };
}

function promptHookSource() {
  return `'use strict';
const fs = require('fs');
const path = require('path');
const MAX_INPUT = 1048576;
// Claude Code currently injects at most 10,000 characters of hook context
// directly. Stay below that boundary in UTF-8 bytes so referenced skill
// instructions do not unexpectedly become an out-of-band attachment.
const MAX_CONTEXT = 10000;
const MAX_SKILL = 8192;
const bytes = (value) => Buffer.byteLength(value, 'utf8');
const truncateBytes = (value, limit) => {
  if (bytes(value) <= limit) return value;
  let result = Buffer.from(value, 'utf8').subarray(0, limit).toString('utf8');
  if (result.endsWith('\\uFFFD')) result = result.slice(0, -1);
  return result;
};
const inputChunks = [];
let inputBytes = 0;
process.stdin.on('data', (chunk) => {
  if (inputBytes >= MAX_INPUT) return;
  const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(String(chunk), 'utf8');
  const remaining = MAX_INPUT - inputBytes;
  const slice = buf.length > remaining ? buf.subarray(0, remaining) : buf;
  inputChunks.push(slice);
  inputBytes += slice.length;
});
process.stdin.on('end', () => {
  try {
    let input = Buffer.concat(inputChunks, inputBytes).toString('utf8');
    if (input.endsWith('\\uFFFD')) input = input.slice(0, -1);
    const event = JSON.parse(input || '{}');
    const prompt = String(event.prompt || '');
    const map = JSON.parse(fs.readFileSync(path.join(__dirname, 'skill-map.json'), 'utf8'));
    const names = [];
    const reference = /(^|[^A-Za-z0-9_$\\\\])\\$([a-z0-9]+(?:-[a-z0-9]+)*(?::[a-z0-9]+(?:-[a-z0-9]+)*)?)(?=$|[\\s.,;!?()[\\]{}"'\`:])/gi;
    let match;
    while ((match = reference.exec(prompt)) !== null) {
      const key = match[2].toLowerCase();
      if (map[key] && !names.includes(key)) names.push(key);
    }
    if (!names.length) return;
    let context = '';
    const omitted = [];
    for (const name of names) {
      const item = map[name];
      let markdown = fs.readFileSync(item.file, 'utf8');
      const frontmatter = markdown.match(/^(?:\\uFEFF?---)[ \\t]*(?:\\r?\\n)(?:[\\s\\S]*?(?:\\r?\\n))?---[ \\t]*(?:\\r?\\n|$)/);
      if (frontmatter) markdown = markdown.slice(frontmatter[0].length);
      if (bytes(markdown) > MAX_SKILL) {
        const recovery = '\\n[Skill truncated; read the complete file at ' + item.file + ']';
        markdown = truncateBytes(markdown, MAX_SKILL - bytes(recovery)) + recovery;
      }
      const ecosystem = item.provider === 'claude' ? 'Claude Code' : item.provider === 'codex' ? 'Codex' : 'shared';
      const block = '\\nThe user explicitly referenced the installed ' + ecosystem + ' skill $' + name + '. Apply these instructions. Skill directory: ' + item.directory + '\\n<claudex-skill name="' + name + '" provider="' + item.provider + '">\\n' + markdown + '\\n</claudex-skill>\\n';
      if (bytes(context) + bytes(block) > MAX_CONTEXT) {
        omitted.push('$' + name + ' (' + item.file + ')');
        continue;
      }
      context += block;
    }
    if (omitted.length) {
      const note = '\\nAdditional explicitly referenced skills exceeded the context limit; read their complete files before applying them: ' + omitted.join(', ') + '\\n';
      context = truncateBytes(context + note, MAX_CONTEXT);
    }
    process.stdout.write(JSON.stringify({ hookSpecificOutput: { hookEventName: 'UserPromptSubmit', additionalContext: context } }));
  } catch (error) {
    process.stderr.write('Claudex skill reference hook: ' + error.message + '\\n');
  }
});
`;
}

function materializeDollarReferencePlugin(stage, references, allowPluginDirs = true) {
  if (!allowPluginDirs || !dollarReferencesEnabled || references.length === 0) return null;
  const relative = path.join('plugins', 'claudex-codex-skill-references');
  const root = path.join(stage, relative);
  writeExclusive(path.join(root, '.claude-plugin', 'plugin.json'), Buffer.from(`${JSON.stringify({ name: 'claudex-codex-skill-references', version: '1.0.0', description: 'Claudex Codex skill reference compatibility' }, null, 2)}\n`), 0o600);
  writeExclusive(path.join(root, 'hooks', 'hooks.json'), Buffer.from(`${JSON.stringify({ hooks: { UserPromptSubmit: [{ hooks: [{ type: 'command', command: 'node "${CLAUDE_PLUGIN_ROOT}/scripts/prompt-hook.cjs"', timeout: 5 }] }] } }, null, 2)}\n`), 0o600);
  writeExclusive(path.join(root, 'scripts', 'prompt-hook.cjs'), Buffer.from(promptHookSource()), 0o700);
  writeExclusive(path.join(root, 'scripts', 'skill-map.json'), Buffer.from(`${JSON.stringify(Object.fromEntries(references), null, 2)}\n`), 0o600);
  return relative;
}

function generationResult(generation, manifest, extraWarnings = [], currentWarnings = manifest.warnings || []) {
  const pluginDirs = (manifest.pluginRelativeDirs || []).map((relative) => path.join(generation, ...relative.split('/')));
  return {
    schema: BRIDGE_SCHEMA, enabled: true, overlay: generation, addDirs: [generation], pluginDirs,
    skills: manifest.skills || [], instructions: manifest.instructions || [], modelMappings: manifest.modelMappings || [],
    warnings: boundedWarnings([...currentWarnings, ...extraWarnings]),
  };
}

// A published generation is bounded by the generation limits, not by the
// per-skill limits: it holds every bridged skill together.
function publishedContentInventory(root, useDigestCache = false) {
  const limits = generationLimits();
  const realRoot = canonical(root);
  const files = [];
  let total = 0;
  const walk = (directory, prefix = '') => {
    let entries = fs.readdirSync(directory, { withFileTypes: true });
    entries = entries.sort((left, right) => compareOrdinal(left.name, right.name));
    for (const entry of entries) {
      const relative = prefix ? `${prefix}/${entry.name}` : entry.name;
      if (relative === 'manifest.json') continue;
      const candidate = path.join(directory, entry.name);
      const stat = fs.lstatSync(candidate);
      if (stat.isSymbolicLink()) throw new Error(`published cache contains a symlink: ${relative}`);
      if (stat.isDirectory()) { walk(candidate, relative); continue; }
      if (!stat.isFile() || stat.size > Math.max(MAX_FILE_BYTES, MAX_TREE_BYTES) || files.length >= limits.files) {
        throw new Error('published cache exceeds safety limits');
      }
      total += stat.size;
      if (total > limits.bytes) throw new Error('published cache exceeds safety limits');
      let digest;
      if (useDigestCache) {
        digest = cachedPublishedDigest(candidate, stat, candidate);
      } else {
        const bytes = fs.readFileSync(candidate);
        if (bytes.length !== stat.size) throw new SourceChangedError(`published file changed while reading: ${relative}`);
        digest = crypto.createHash('sha256').update(bytes).digest('hex');
      }
      files.push({ relative, size: stat.size, digest });
    }
  };
  walk(realRoot);
  return files;
}

function contentIntegrity(files) {
  return crypto.createHash('sha256').update(JSON.stringify(files)).digest('hex');
}

// A structural manifest check that reads no published content. Retention
// uses it for generations this launch does not use; anything that is used is
// fully validated first.
function manifestShape(file) {
  const manifest = readJson(file, null);
  if (!manifest || manifest.schema !== BRIDGE_SCHEMA || manifest.format !== BRIDGE_FORMAT
      || !Array.isArray(manifest.skills) || !Array.isArray(manifest.instructions)
      || !Array.isArray(manifest.pluginRelativeDirs) || !Array.isArray(manifest.contentFiles)
      || typeof manifest.contentIntegrity !== 'string') return null;
  return manifest;
}

function validManifest(file, expectedPolicyFingerprint = null) {
  const manifest = manifestShape(file);
  if (!manifest) return null;
  if (expectedPolicyFingerprint && manifest.policyFingerprint !== expectedPolicyFingerprint) return null;
  const generation = path.dirname(file);
  let inventory;
  try {
    inventory = publishedContentInventory(generation, true);
    if (contentIntegrity(inventory) !== manifest.contentIntegrity
        || JSON.stringify(inventory) !== JSON.stringify(manifest.contentFiles)) return null;
  } catch { return null; }
  const publishedFiles = new Set(inventory.map((entry) => entry.relative));
  for (const relative of manifest.pluginRelativeDirs) {
    if (typeof relative !== 'string' || !relative || relative.includes('..') || path.isAbsolute(relative)) return null;
    const normalized = relative.replace(/\\/g, '/').replace(/^\/+|\/+$/g, '');
    if (!publishedFiles.has(`${normalized}/.claude-plugin/plugin.json`)) return null;
  }
  for (const skill of manifest.skills) {
    if (!skill || typeof skill.alias !== 'string' || !skill.alias) return null;
    let expectedRelative;
    if (skill.mode === 'snapshot') {
      if (skill.alias !== skillAlias(skill.alias)) return null;
      expectedRelative = `.claude/skills/${skill.alias}/SKILL.md`;
    } else if (skill.mode === 'snapshot-plugin') {
      const separator = skill.alias.indexOf(':');
      if (separator < 1) return null;
      const namespace = skill.alias.slice(0, separator);
      const alias = skill.alias.slice(separator + 1);
      if (namespace !== skillAlias(namespace, 'plugin') || alias !== skillAlias(alias)) return null;
      expectedRelative = `plugins/${namespace}/skills/${alias}/SKILL.md`;
    } else return null;
    if (!publishedFiles.has(expectedRelative)) return null;
  }
  if (manifest.instructions.length > 0 && !publishedFiles.has('CLAUDE.md')) return null;
  for (const instruction of manifest.instructions) {
    if (!instruction || !['global', 'project'].includes(instruction.scope)
        || typeof instruction.source !== 'string' || !instruction.source
        || typeof instruction.includedBytes !== 'number' || instruction.includedBytes < 0) return null;
  }
  return manifest;
}

function latestPointerPath(generations, projectHash, policyFingerprint) {
  return path.join(generations, `.latest-${projectHash}-${policyFingerprint}.json`);
}

function rememberLatestGeneration(generations, projectHash, policyFingerprint, generation, skipIfUnchanged = false) {
  const pointer = latestPointerPath(generations, projectHash, policyFingerprint);
  const targetName = path.basename(generation);
  if (skipIfUnchanged) {
    const existing = readJson(pointer, null);
    if (existing && existing.generation === targetName) return;
  }
  let temporary = '';
  try {
    temporary = path.join(generations, `.latest-tmp-${process.pid}-${crypto.randomBytes(4).toString('hex')}`);
    fs.writeFileSync(temporary, `${JSON.stringify({ generation: targetName })}\n`, { mode: 0o600, flag: 'wx' });
    fs.renameSync(temporary, pointer);
    temporary = '';
  } catch { }
  finally { if (temporary) fs.rmSync(temporary, { force: true }); }
}

function latestGeneration(generations, projectHash, policyFingerprint) {
  if (!existsDirectory(generations)) return null;
  const pointer = readJson(latestPointerPath(generations, projectHash, policyFingerprint), null);
  if (pointer && typeof pointer.generation === 'string'
      && pointer.generation === path.basename(pointer.generation)
      && pointer.generation.startsWith(`${projectHash}-`)) {
    const pointed = path.join(generations, pointer.generation);
    const pointedManifest = validManifest(path.join(pointed, 'manifest.json'), policyFingerprint);
    if (pointedManifest) return pointed;
  }
  let entries = [];
  try { entries = fs.readdirSync(generations, { withFileTypes: true }); } catch { return null; }
  const candidates = entries.filter((entry) => entry.isDirectory() && entry.name.startsWith(`${projectHash}-`))
    .map((entry) => {
      const directory = path.join(generations, entry.name);
      const manifest = validManifest(path.join(directory, 'manifest.json'), policyFingerprint);
      let mtimeMs = 0;
      try { mtimeMs = fs.statSync(directory).mtimeMs; } catch { }
      return { directory, manifest, publishedAt: Number(manifest && manifest.publishedAt) || mtimeMs };
    })
    .filter((entry) => entry.manifest)
    .sort((a, b) => b.publishedAt - a.publishedAt || compareOrdinal(b.directory, a.directory));
  return candidates[0] ? candidates[0].directory : null;
}

function safeStatMtime(target) {
  try { return fs.statSync(target).mtimeMs; } catch { return null; }
}

function needsWarmGarbageCollect(generations, projectHash) {
  let entries;
  try { entries = fs.readdirSync(generations, { withFileTypes: true }); } catch { return false; }
  let projectCount = 0;
  let totalCount = 0;
  const existingDirs = new Set();
  for (const entry of entries) {
    if (entry.isDirectory()) {
      if (entry.name.startsWith('.stage-') || entry.name.startsWith('.corrupt-') || /^\.gc-.+\.lock$/.test(entry.name)) {
        return true;
      }
      if (!entry.name.startsWith('.')) {
        existingDirs.add(entry.name);
        totalCount += 1;
        if (entry.name.startsWith(`${projectHash}-`)) projectCount += 1;
      }
    }
  }
  if (projectCount > MAX_GENERATIONS_PER_PROJECT || totalCount > MAX_TOTAL_GENERATIONS) return true;
  for (const entry of entries) {
    if (!entry.isFile() || !entry.name.startsWith('.latest-')) continue;
    const pointer = readJson(path.join(generations, entry.name), null);
    if (!pointer || typeof pointer.generation !== 'string' || !existingDirs.has(pointer.generation)) return true;
  }
  return false;
}

function garbageCollect(generations, projectHash, active, warmHit = false) {
  if (warmHit && !needsWarmGarbageCollect(generations, projectHash)) return;
  const lock = path.join(generations, '.gc.lock');
  try {
    const lockMtime = safeStatMtime(lock);
    if (lockMtime !== null && Date.now() - lockMtime >= STALE_GC_LOCK_MS) {
      const stale = path.join(generations, `.gc-stale-${process.pid}-${crypto.randomBytes(4).toString('hex')}`);
      try { fs.renameSync(lock, stale); fs.rmSync(stale, { recursive: true, force: true }); } catch { }
    }
  } catch { }
  try { fs.mkdirSync(lock); } catch { return; }
  try {
    const now = Date.now();
    const directoryEntries = fs.readdirSync(generations, { withFileTypes: true });
    for (const entry of directoryEntries) {
      if (!entry.isDirectory()) continue;
      if (/^\.gc-.+\.lock$/.test(entry.name) || entry.name.startsWith('.corrupt-')) {
        const legacy = path.join(generations, entry.name);
        const mtime = safeStatMtime(legacy);
        if (mtime !== null && (entry.name.startsWith('.corrupt-') || now - mtime >= STALE_GC_LOCK_MS)) {
          fs.rmSync(legacy, { recursive: true, force: true });
        }
      }
    }
    const stages = [];
    for (const entry of directoryEntries) {
      if (!entry.isDirectory() || !entry.name.startsWith('.stage-')) continue;
      const stage = path.join(generations, entry.name);
      const mtimeMs = safeStatMtime(stage);
      if (mtimeMs !== null) stages.push({ stage, mtimeMs });
    }
    stages.sort((a, b) => b.mtimeMs - a.mtimeMs);
    for (const [index, { stage, mtimeMs }] of stages.entries()) {
      const age = now - mtimeMs;
      if (age >= STALE_STAGE_MS || (index >= MAX_STAGE_DIRECTORIES && age >= ACTIVE_STAGE_MS)) {
        fs.rmSync(stage, { recursive: true, force: true });
      }
    }

    // Structural manifest check for retention: no generation is ever used as a
    // fallback without full validManifest() verification by latestGeneration().
    const shapeCache = new Map([[active, true]]);
    const generationValid = (directory) => {
      if (shapeCache.has(directory)) return shapeCache.get(directory);
      const result = Boolean(manifestShape(path.join(directory, 'manifest.json')));
      shapeCache.set(directory, result);
      return result;
    };
    const valid = [];
    for (const entry of directoryEntries) {
      if (!entry.isDirectory() || entry.name.startsWith('.')) continue;
      const directory = path.join(generations, entry.name);
      const mtimeMs = safeStatMtime(directory);
      if (mtimeMs === null) continue;
      const manifest = generationValid(directory);
      if (!manifest) {
        if (directory !== active && (entry.name.startsWith(`${projectHash}-`) || now - mtimeMs >= RECENT_GENERATION_MS)) {
          fs.rmSync(directory, { recursive: true, force: true });
        }
        continue;
      }
      valid.push({ directory, mtimeMs });
    }
    valid.sort((a, b) => b.mtimeMs - a.mtimeMs || compareOrdinal(b.directory, a.directory));

    const projectEntries = valid.filter((entry) => path.basename(entry.directory).startsWith(`${projectHash}-`));
    const projectKeep = new Set([active]);
    for (const entry of projectEntries) {
      if (projectKeep.size >= MAX_GENERATIONS_PER_PROJECT) break;
      projectKeep.add(entry.directory);
    }
    for (const entry of projectEntries) {
      if (projectKeep.has(entry.directory) || now - entry.mtimeMs < RECENT_GENERATION_MS) continue;
      fs.rmSync(entry.directory, { recursive: true, force: true });
    }

    const remaining = valid.filter((entry) => existsDirectory(entry.directory));
    const globalKeep = new Set([active]);
    for (const entry of remaining) {
      if (globalKeep.size >= MAX_TOTAL_GENERATIONS) break;
      globalKeep.add(entry.directory);
    }
    for (const entry of remaining) {
      if (!globalKeep.has(entry.directory)) fs.rmSync(entry.directory, { recursive: true, force: true });
    }

    for (const entry of fs.readdirSync(generations, { withFileTypes: true })) {
      if (!entry.isFile() || !entry.name.startsWith('.latest-')) continue;
      const pointerPath = path.join(generations, entry.name);
      const pointer = readJson(pointerPath, null);
      if (!pointer || typeof pointer.generation !== 'string'
          || pointer.generation !== path.basename(pointer.generation)
          || !existsDirectory(path.join(generations, pointer.generation))
          || !generationValid(path.join(generations, pointer.generation))) {
        fs.rmSync(pointerPath, { force: true });
      }
    }
  } catch { }
  finally { try { fs.rmdirSync(lock); } catch { } }
}

// Mark a generation as used by this launch so retention treats it as newest.
function touchGeneration(generation, force = false) {
  try {
    if (!force) {
      const mtimeMs = safeStatMtime(generation);
      if (mtimeMs !== null && Date.now() - mtimeMs < TOUCH_GENERATION_INTERVAL_MS) return;
    }
    const now = new Date();
    fs.utimesSync(generation, now, now);
  } catch { }
}

function bridgeCacheKey(projectDir, scopeMode) {
  return scopeMode === SCOPE_GLOBAL_ONLY ? SCOPE_GLOBAL_ONLY : `${SCOPE_PROJECT}:${canonical(projectDir)}`;
}

function publishStageAtomically(stage, generation, generations, manifestPath, policyFingerprint) {
  const renameWithRetry = () => {
    let lastError = null;
    for (let attempt = 0; attempt < (isWindows ? 4 : 1); attempt += 1) {
      try {
        fs.renameSync(stage, generation);
        return null;
      } catch (error) {
        lastError = error;
        if (existsDirectory(generation)) return error;
        if (!isWindows || !['EPERM', 'EACCES', 'EBUSY'].includes(error.code)) return error;
        sleepSyncMs(35 * (attempt + 1));
      }
    }
    return lastError;
  };
  let error = renameWithRetry();
  if (!error) return { adopted: null };
  // Never delete a valid generation published concurrently by another launch.
  const concurrent = validManifest(manifestPath, policyFingerprint);
  if (concurrent) {
    fs.rmSync(stage, { recursive: true, force: true });
    return { adopted: concurrent };
  }
  if (existsDirectory(generation)) {
    const corruptAside = path.join(generations, `.corrupt-${process.pid}-${crypto.randomBytes(4).toString('hex')}`);
    try {
      fs.renameSync(generation, corruptAside);
      fs.rmSync(corruptAside, { recursive: true, force: true });
    } catch {
      const raceWinner = validManifest(manifestPath, policyFingerprint);
      if (raceWinner) {
        fs.rmSync(stage, { recursive: true, force: true });
        return { adopted: raceWinner };
      }
    }
    error = renameWithRetry();
    if (!error) return { adopted: null };
    const raceWinner = validManifest(manifestPath, policyFingerprint);
    if (raceWinner) {
      fs.rmSync(stage, { recursive: true, force: true });
      return { adopted: raceWinner };
    }
  }
  throw error;
}

function syncOnce(projectDir, scopeMode = SCOPE_PROJECT) {
  resetRunCaches();
  const discovered = discover(projectDir, scopeMode, true);
  const allMappings = [...discovered.mappings, ...discovered.pluginMappings, ...discovered.shortcutMappings];
  const sortObjects = (values) => values.sort((left, right) => {
    const leftKey = JSON.stringify(left);
    const rightKey = JSON.stringify(right);
    return leftKey < rightKey ? -1 : leftKey > rightKey ? 1 : 0;
  });
  const signatures = sortObjects(allMappings.map(sourceSignature));
  const policySkills = sortObjects(allMappings.map((mapping) => ({
    alias: mapping.alias, namespace: mapping.namespace || null, source: mapping.candidate.realSource,
    kind: mapping.candidate.kind, provider: mapping.candidate.provider, manualOnly: mapping.candidate.manualOnly,
    overrideState: mapping.candidate.overrideState || 'on',
    shortcutFor: mapping.shortcutFor || null,
    runtimeComponents: mapping.candidate.runtimeComponents || [],
  })));
  const policyInstructions = {
    files: discovered.instructions.files.map((file) => ({
      scope: file.scope, source: file.realSource, name: file.name,
    })),
    maxBytes: discovered.instructions.maxBytes,
    fallbackFilenames: discovered.instructions.fallbackFilenames,
    projectTrusted: discovered.instructions.projectTrusted,
  };
  const policyFingerprint = crypto.createHash('sha256').update(JSON.stringify({
    format: BRIDGE_FORMAT, pluginEnabled, dollarReferencesEnabled, instructionBridgeEnabled,
    scopeMode,
    allowPluginDirs: discovered.allowPluginDirs, strictSkills: discovered.strictSkills,
    strictCommands: discovered.strictCommands,
    skills: policySkills, instructions: policyInstructions,
  })).digest('hex');
  const fingerprint = crypto.createHash('sha256').update(JSON.stringify({
    schema: BRIDGE_SCHEMA, format: BRIDGE_FORMAT, platform: process.platform,
    scopeMode,
    signatures, instructionSignature: discovered.instructions.signature,
    dollarReferencesEnabled, instructionBridgeEnabled, policyFingerprint,
  })).digest('hex').slice(0, 20);
  const projectHash = crypto.createHash('sha256').update(bridgeCacheKey(projectDir, scopeMode)).digest('hex').slice(0, 12);
  const generations = path.join(configDir, 'skill-bridge', 'generations');
  const generation = path.join(generations, `${projectHash}-${fingerprint}`);
  const manifestPath = path.join(generation, 'manifest.json');
  let manifest = validManifest(manifestPath, policyFingerprint);
  if (manifest) {
    touchGeneration(generation, false);
    rememberLatestGeneration(generations, projectHash, policyFingerprint, generation, true);
    garbageCollect(generations, projectHash, generation, true);
    return generationResult(generation, manifest, [], discovered.warnings);
  }

  fs.mkdirSync(generations, { recursive: true, mode: 0o700 });
  const stage = path.join(generations, `.stage-${process.pid}-${crypto.randomBytes(6).toString('hex')}`);
  const skillsDir = path.join(stage, '.claude', 'skills');
  fs.mkdirSync(skillsDir, { recursive: true, mode: 0o700 });
  const records = [];
  const modelMappings = [];
  const pluginRelativeDirs = [];
  const dollarReferences = [];
  try {
    const instructionRecords = materializeInstructions(discovered.instructions, stage);
    const materializedStandaloneByCandidate = new Map();
    for (const mapping of discovered.mappings) {
      const destination = path.join(skillsDir, mapping.alias);
      const existingDest = materializedStandaloneByCandidate.get(mapping.candidate);
      if (existingDest) {
        materializeShortcutCandidate(mapping, destination, existingDest, modelMappings);
      } else {
        materializeCandidate(mapping, destination, modelMappings);
        materializedStandaloneByCandidate.set(mapping.candidate, destination);
      }
      const record = {
        alias: mapping.alias, provider: mapping.candidate.provider, kind: mapping.candidate.kind,
        source: mapping.candidate.source, mode: 'snapshot', collisionAlias: mapping.collisionAlias,
        manualOnly: mapping.candidate.manualOnly,
        overrideState: mapping.candidate.overrideState || 'on',
        runtimeComponents: mapping.candidate.runtimeComponents || [],
      };
      records.push(record);
      dollarReferences.push([mapping.alias.toLowerCase(), {
        file: path.join(generation, '.claude', 'skills', mapping.alias, 'SKILL.md'),
        directory: path.join(generation, '.claude', 'skills', mapping.alias),
        provider: mapping.candidate.provider,
      }]);
    }

    const pluginGroups = new Map();
    const pluginSkillDestinations = new Map();
    for (const mapping of discovered.pluginMappings) {
      if (!pluginGroups.has(mapping.namespace)) pluginGroups.set(mapping.namespace, []);
      pluginGroups.get(mapping.namespace).push(mapping);
    }
    for (const [namespace, mappings] of pluginGroups) {
      const relative = path.join('plugins', namespace);
      const pluginRoot = path.join(stage, relative);
      writeExclusive(path.join(pluginRoot, '.claude-plugin', 'plugin.json'), Buffer.from(`${JSON.stringify({
        name: namespace, version: '1.0.0', description: `Imported skill compatibility for ${namespace}`,
      }, null, 2)}\n`), 0o600);
      for (const mapping of mappings) {
        materializeCandidate(mapping, path.join(pluginRoot, 'skills', mapping.alias), modelMappings);
        const fullAlias = `${namespace}:${mapping.alias}`;
        pluginSkillDestinations.set(fullAlias, path.join(pluginRoot, 'skills', mapping.alias));
        records.push({
          alias: fullAlias, provider: mapping.candidate.provider, kind: mapping.candidate.kind,
          source: mapping.candidate.source, mode: 'snapshot-plugin', collisionAlias: mapping.collisionAlias,
          manualOnly: mapping.candidate.manualOnly,
          overrideState: mapping.candidate.overrideState || 'on',
          runtimeComponents: mapping.candidate.runtimeComponents || [],
        });
        dollarReferences.push([fullAlias.toLowerCase(), {
          file: path.join(generation, 'plugins', namespace, 'skills', mapping.alias, 'SKILL.md'),
          directory: path.join(generation, 'plugins', namespace, 'skills', mapping.alias),
          provider: mapping.candidate.provider,
        }]);
      }
      pluginRelativeDirs.push(relative.split(path.sep).join('/'));
    }

    for (const mapping of discovered.shortcutMappings) {
      const destination = path.join(skillsDir, mapping.alias);
      const canonicalDestination = pluginSkillDestinations.get(mapping.shortcutFor);
      if (!canonicalDestination) throw new Error(`missing canonical plugin skill for shortcut: ${mapping.shortcutFor}`);
      materializeShortcutCandidate(mapping, destination, canonicalDestination, modelMappings);
      records.push({
        alias: mapping.alias, provider: mapping.candidate.provider, kind: mapping.candidate.kind,
        source: mapping.candidate.source, mode: 'snapshot', collisionAlias: false,
        manualOnly: mapping.candidate.manualOnly,
        overrideState: mapping.candidate.overrideState || 'on',
        shortcutFor: mapping.shortcutFor,
        runtimeComponents: mapping.candidate.runtimeComponents || [],
      });
      dollarReferences.push([mapping.alias.toLowerCase(), {
        file: path.join(generation, '.claude', 'skills', mapping.alias, 'SKILL.md'),
        directory: path.join(generation, '.claude', 'skills', mapping.alias),
        provider: mapping.candidate.provider,
      }]);
    }

    const hookPlugin = materializeDollarReferencePlugin(stage, dollarReferences, discovered.allowPluginDirs);
    if (hookPlugin) pluginRelativeDirs.push(hookPlugin.split(path.sep).join('/'));

    const verifiedCandidates = new Set();
    for (const mapping of allMappings) {
      if (verifiedCandidates.has(mapping.candidate)) continue;
      verifiedCandidates.add(mapping.candidate);
      const fresh = mapping.candidate.commandFile
        ? crypto.createHash('sha256').update(fs.readFileSync(mapping.candidate.realSource)).digest('hex')
        : scanTree(mapping.candidate.source, mapping.candidate.excludePluginRuntime,
          mapping.candidate.scanBoundary || mapping.candidate.source).signature;
      if (fresh !== mapping.candidate.tree.signature) throw new SourceChangedError(`skill changed while publishing: ${mapping.candidate.source}`);
    }
    if (currentInstructionSignature(discovered.instructions) !== discovered.instructions.signature) {
      throw new SourceChangedError('Codex instructions changed while publishing');
    }

    const contentFiles = publishedContentInventory(stage, false);
    manifest = {
      schema: BRIDGE_SCHEMA, format: BRIDGE_FORMAT, scopeMode,
      project: scopeMode === SCOPE_GLOBAL_ONLY ? null : path.resolve(projectDir), repoRoot: discovered.repoRoot,
      fingerprint, policyFingerprint, publishedAt: Date.now(), skills: records, instructions: instructionRecords,
      pluginRelativeDirs, modelMappings, warnings: boundedWarnings(discovered.warnings), contentFiles,
      contentIntegrity: contentIntegrity(contentFiles),
    };
    fs.writeFileSync(path.join(stage, 'manifest.json'), `${JSON.stringify(manifest, null, 2)}\n`, { mode: 0o600, flag: 'wx' });
    if (process.env.NODE_ENV === 'test' && process.env.CLAUDEX_TEST_FAIL_SKILL_PUBLICATION === '1') {
      throw new Error('simulated skill snapshot publication failure');
    }
    const published = publishStageAtomically(stage, generation, generations, manifestPath, policyFingerprint);
    if (published.adopted) manifest = published.adopted;
  } catch (error) {
    fs.rmSync(stage, { recursive: true, force: true });
    error.policyFingerprint = policyFingerprint;
    error.discoveryWarnings = discovered.warnings;
    throw error;
  }
  touchGeneration(generation, true);
  rememberLatestGeneration(generations, projectHash, policyFingerprint, generation, false);
  garbageCollect(generations, projectHash, generation, false);
  return generationResult(generation, manifest, [], discovered.warnings);
}

function sync(projectDir, scopeMode = SCOPE_PROJECT) {
  if (!bridgeEnabled) return { schema: BRIDGE_SCHEMA, enabled: false, overlay: null, addDirs: [], pluginDirs: [], skills: [], instructions: [], warnings: [] };
  const projectHash = crypto.createHash('sha256').update(bridgeCacheKey(projectDir, scopeMode)).digest('hex').slice(0, 12);
  const generations = path.join(configDir, 'skill-bridge', 'generations');
  let lastError;
  for (let attempt = 0; attempt < 3; attempt++) {
    try {
      const result = syncOnce(projectDir, scopeMode);
      saveDigestCache();
      return result;
    }
    catch (error) {
      lastError = error;
      if (!(error instanceof SourceChangedError)) break;
    }
  }
  const fallback = lastError && lastError.policyFingerprint
    ? latestGeneration(generations, projectHash, lastError.policyFingerprint)
    : null;
  if (fallback) {
    const manifest = validManifest(path.join(fallback, 'manifest.json'), lastError.policyFingerprint);
    touchGeneration(fallback);
    saveDigestCache();
    return generationResult(
      fallback,
      manifest,
      [`Skill refresh failed; using the last known good snapshot: ${lastError.message}`],
      lastError.discoveryWarnings || manifest.warnings || [],
    );
  }
  throw lastError;
}

function printList(result) {
  if (!result.enabled) {
    process.stdout.write('Claudex skill compatibility is disabled (CLAUDEX_SKILL_BRIDGE=off).\n');
    return;
  }
  process.stdout.write(`Claudex skills: ${result.skills.length} bridged aliases, ${result.pluginDirs.length} isolated compatibility plugins, ${(result.instructions || []).length} Codex instruction files\n`);
  for (const skill of result.skills) {
    const qualifier = skill.shortcutFor
      ? ` (shortcut for /${skill.shortcutFor})`
      : skill.collisionAlias ? ' (collision alias)' : '';
    process.stdout.write(`/${skill.alias}\t${skill.kind}${qualifier}\t${skill.source}\n`);
    if (!skill.shortcutFor && Array.isArray(skill.runtimeComponents) && skill.runtimeComponents.length) {
      process.stdout.write(`  source runtime not activated\t${skill.runtimeComponents.join(', ')}\tuse the native ${skill.provider} route\n`);
    }
  }
  for (const pluginDir of result.pluginDirs) process.stdout.write(`plugin\t${pluginDir}\n`);
  for (const instruction of result.instructions || []) {
    const qualifier = instruction.truncated ? ' (truncated)' : '';
    process.stdout.write(`instructions\t${instruction.scope}${qualifier}\t${instruction.source}\n`);
  }
  for (const mapping of result.modelMappings || []) process.stdout.write(`model\t${mapping.from} -> ${mapping.to}\t${mapping.source}\n`);
  for (const warning of result.warnings || []) process.stderr.write(`claudex skills: ${warning}\n`);
}

function parseArguments(argv) {
  const command = argv[0] || 'sync';
  let project = process.cwd();
  let scopeMode = SCOPE_PROJECT;
  for (let index = 1; index < argv.length; index++) {
    if (argv[index] === '--project' && argv[index + 1]) project = argv[++index];
    else if (argv[index] === '--global-only') scopeMode = SCOPE_GLOBAL_ONLY;
    else throw new Error(`unknown argument: ${argv[index]}`);
  }
  return { command, project: path.resolve(project), scopeMode };
}

function main() {
  const { command, project, scopeMode } = parseArguments(process.argv.slice(2));
  if (!['sync', 'list', 'doctor'].includes(command)) throw new Error(`unknown command: ${command}`);
  const result = sync(project, scopeMode);
  if (command === 'sync') process.stdout.write(`${JSON.stringify(result)}\n`);
  else printList(result);
}

if (require.main === module) {
  try { main(); }
  catch (error) {
    process.stderr.write(`claudex skill bridge: ${safeWarning(error.message)}\n`);
    process.exit(1);
  }
}

module.exports = {
  activePluginVersion, assignAliases, claudeManagedRoot, claudeManagedSettingsFile, claudeManagedSkillsRoot,
  codexAdminSkillsRoot, codexPolicyDisablesImplicit, codexSkillIdentity, codexSystemDirectory, codexTrustDecision, comparePluginVersions, discover,
  ensureManualOnly, findRepoRoot, frontmatter, mainRepositoryRoot, parseDisabledCodexSkills, primarySkillFile,
  remapClaudeModel, replaceFrontmatterField, safeName, scanTree, skillAlias, sync,
};
