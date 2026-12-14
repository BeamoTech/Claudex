#!/usr/bin/env node
'use strict';

// Windows PowerShell 5.1 reads a script without a byte order mark in the
// legacy ANSI code page, so any UTF-8 text in it turns into mojibake (or a
// parse error). Every PowerShell script must be ASCII only or start with a
// UTF-8 byte order mark.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const root = path.resolve(__dirname, '..');
const skipped = new Set(['.git', 'node_modules', 'dist']);

function powerShellFiles(directory) {
  const found = [];
  for (const entry of fs.readdirSync(directory, { withFileTypes: true })) {
    if (skipped.has(entry.name)) continue;
    const full = path.join(directory, entry.name);
    if (entry.isDirectory()) found.push(...powerShellFiles(full));
    else if (entry.isFile() && /\.(ps1|psm1|psd1)$/i.test(entry.name)) found.push(full);
  }
  return found;
}

const files = powerShellFiles(root);
assert(files.some(file => path.basename(file) === 'usage-limit.ps1'), 'usage-limit.ps1 was not scanned');
const failures = [];
for (const file of files) {
  const bytes = fs.readFileSync(file);
  const hasBom = bytes.length >= 3 && bytes[0] === 0xef && bytes[1] === 0xbb && bytes[2] === 0xbf;
  if (hasBom) continue;
  const offset = bytes.findIndex(byte => byte > 0x7f);
  if (offset >= 0) {
    const line = bytes.subarray(0, offset).toString('latin1').split('\n').length;
    failures.push(`${path.relative(root, file)}:${line} has non-ASCII text without a UTF-8 byte order mark`);
  }
}
assert.deepEqual(failures, [], failures.join('\n'));
console.log(`PowerShell encoding checks passed (${files.length} files)`);
