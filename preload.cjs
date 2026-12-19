'use strict';

// Claude Code 2.1.339 and later are compiled ahead of time and ignore
// BUN_OPTIONS preloads. The launcher asks this file to record that it ran
// during one capability check; a probe run installs nothing.
function recordPreloadProbe() {
  const probeFile = process.env.CLAUDEX_PRELOAD_PROBE_FILE;
  if (!probeFile) return false;
  delete process.env.CLAUDEX_PRELOAD_PROBE_FILE;
  try {
    require('node:fs').writeFileSync(probeFile, 'preload\n');
  } catch {
    // The launcher treats a missing record as an unsupported preload.
  }
  return true;
}
const preloadProbeOnly = recordPreloadProbe();

// Claude Code 2.1.211 has no supported setting for replacing its hardcoded
// "API Usage Billing" welcome label for a custom API-compatible backend.
// Claudex replaces only that one startup field with the real ChatGPT plan.
// It never modifies the signed Claude binary or conversation data.
const csi = '\\x1b\\[[0-?]*[ -\\/]*[@-~]';
const welcomeBillingColumns = /\x1b\[(\d+)GAPI\x1b\[(\d+)GUsage\x1b\[(\d+)GBilling/;
const welcomeBillingColumnsGlobal = new RegExp(welcomeBillingColumns.source, 'g');
const billingFieldWidth = 'API Usage Billing'.length;
const welcomeFrameMarker = '\x1b[?1049h';
const welcomeTitleMarker = 'Claude Code';
const welcomeDetectionTailLength = 128;

let legacyFilterAssets = null;
function getLegacyFilterAssets() {
  if (legacyFilterAssets) return legacyFilterAssets;
  const positionedBilling = new RegExp(
    `${csi}·${csi}API${csi}Usage${csi}Billing`,
    'g',
  );
  const splitPositionedBilling = new RegExp(`· API Usage Bil${csi}ing`, 'g');
  // Claude Code owns the session ID, but users launched this session through
  // Claudex. Keep the generated resume instruction on the same authenticated
  // model path. Preserve any ANSI positioning between the command and flag.
  const resumeCommand = new RegExp(
    `\\bclaude((?:${csi})*[ \\t]+(?:${csi})*(?:--resume|-r|-resume)\\b)`,
    'g',
  );
  const rateLimitMessages = [
    ['gpt-6.3-astra', 'GPT-6.3 Astra'],
    ['gpt-6.2-sol', 'GPT-6.2 Sol'],
    ['gpt-6.1-terra', 'GPT-6.1 Terra'],
    ['gpt-6-luna', 'GPT-6 Luna'],
  ].flatMap(([model, label]) => {
    const replacement = `Your Codex rate limit for ${label} is exhausted. Run /usage-limit to check when it resets, or sign in to another Codex account.`;
    return [
      [`API Error: Request rejected (429) · All credentials for model ${model} are cooling down`, replacement],
      [`429 All credentials for model ${model} are cooling down`, replacement],
      [`All credentials for model ${model} are cooling down`, replacement],
    ];
  });
  legacyFilterAssets = { positionedBilling, splitPositionedBilling, resumeCommand, rateLimitMessages };
  return legacyFilterAssets;
}

function chatGptPlanLabel(value = process.env.CLAUDEX_CHATGPT_PLAN_LABEL) {
  const label = typeof value === 'string' ? value.trim() : '';
  return /^ChatGPT(?: (?:Free|Go|Plus|Pro|Pro Lite|Pro Max|Business|Enterprise|Edu|Academic|Teachers|K-12|Healthcare))?$/.test(label)
    ? label
    : 'ChatGPT';
}

function replaceWelcomeBillingColumns(text, label = chatGptPlanLabel(), options = {}) {
  if (options.requireWelcomeFrame
      && (!text.includes(welcomeFrameMarker) || !text.includes(welcomeTitleMarker))) {
    return { output: text, replaced: false };
  }
  let replaced = false;
  const output = text.replace(welcomeBillingColumns, (match, apiColumnText, usageColumnText, billingColumnText) => {
    const replacement = positionedBillingReplacement(
      [match, apiColumnText, usageColumnText, billingColumnText],
      label,
    );
    if (!replacement) return match;
    replaced = true;
    return replacement;
  });
  return { output, replaced };
}

function positionedBillingReplacement(match, label) {
  const apiColumn = Number.parseInt(match[1], 10);
  const usageColumn = Number.parseInt(match[2], 10);
  const billingColumn = Number.parseInt(match[3], 10);
  if (usageColumn !== apiColumn + 4 || billingColumn !== apiColumn + 10) return null;

  // Consumer labels fit the native 17-cell field. The two 18-character
  // workspace labels use the blank cell immediately before the field so the
  // exact plan remains visible without moving the native end cursor.
  const overflow = Math.max(0, label.length - billingFieldWidth);
  if (overflow > 1 || apiColumn <= overflow) return null;
  const replacement = overflow === 0 ? label.padEnd(billingFieldWidth, ' ') : label;
  return `\x1b[${apiColumn - overflow}G${replacement}`;
}

function findPositionedBilling(text, minimumEnd = 0, label = chatGptPlanLabel()) {
  if (!text.includes('Billing')) return null;
  welcomeBillingColumnsGlobal.lastIndex = 0;
  let match;
  while ((match = welcomeBillingColumnsGlobal.exec(text)) !== null) {
    if (match.index + match[0].length <= minimumEnd) continue;
    const replacement = positionedBillingReplacement(match, label);
    if (replacement) return { match, replacement };
  }
  return null;
}

// `offset` counts latin1 units of the chunk as inspected: bytes for binary
// chunks and UTF-16 code units for strings.
function insertIntoChunk(chunk, offset, insertion) {
  if (typeof chunk === 'string') return chunk.slice(0, offset) + insertion + chunk.slice(offset);
  const source = Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength);
  return Buffer.concat([source.subarray(0, offset), Buffer.from(insertion, 'latin1'), source.subarray(offset)]);
}

function createWelcomePlanStreamFilter(label = chatGptPlanLabel()) {
  let tail = '';
  let sawAlternateScreen = false;
  let sawClaudeCode = false;

  return function filterWelcomeChunk(chunk, encoding) {
    if (typeof chunk !== 'string' && !Buffer.isBuffer(chunk) && !(chunk instanceof Uint8Array)) {
      return { output: chunk, replaced: false };
    }

    const sourceText = typeof chunk === 'string'
      ? chunk
      : Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength).toString('latin1');
    const priorTailLength = tail.length;
    const combined = tail + sourceText;
    sawAlternateScreen ||= combined.includes(welcomeFrameMarker);
    sawClaudeCode ||= combined.includes(welcomeTitleMarker);

    let output = chunk;
    let replaced = false;
    if (sawAlternateScreen && sawClaudeCode) {
      const found = findPositionedBilling(combined, priorTailLength, label);
      if (found) {
        const matchStartsInCurrentChunk = found.match.index >= priorTailLength;
        if (matchStartsInCurrentChunk) {
          const localStart = found.match.index - priorTailLength;
          const rewritten = sourceText.slice(0, localStart)
            + found.replacement
            + sourceText.slice(localStart + found.match[0].length);
          output = typeof chunk === 'string' ? rewritten : Buffer.from(rewritten, 'latin1');
          replaced = true;
        } else {
          // stdout.write boundaries are observable: do not buffer a candidate
          // prefix or defer its callback. Once a split field is complete, use
          // the field's native absolute cursor anchor to overwrite it in place,
          // immediately after the field's final byte so the overwrite stays on
          // the field's row even when the write continues with more frame data.
          // All original bytes remain in their original order and the cursor
          // ends at the same column as Claude Code's native field.
          const localEnd = found.match.index + found.match[0].length - priorTailLength;
          output = insertIntoChunk(chunk, localEnd, found.replacement);
          replaced = true;
        }
      }
    }

    tail = combined.slice(-welcomeDetectionTailLength);
    return { output, replaced };
  };
}

function terminalPhrasePattern(phrase) {
  const separator = `(?:${csi})*`;
  return [...phrase]
    .map((character) => character === ' '
      ? `(?: |${csi})+`
      : character.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'))
    .join(separator);
}

function replaceTerminalPhrase(text, phrase, replacement) {
  return text.replace(new RegExp(terminalPhrasePattern(phrase), 'g'), replacement);
}

function withChatGptPlanLabel(text, label = chatGptPlanLabel()) {
  const { positionedBilling, splitPositionedBilling } = getLegacyFilterAssets();
  const positioned = replaceWelcomeBillingColumns(text, label).output;
  const replacement = `· ${label}`;
  return replaceTerminalPhrase(
    positioned.replace(positionedBilling, replacement).replace(splitPositionedBilling, replacement),
    '· API Usage Billing',
    replacement,
  );
}

const modelFooterLabels = [
  ['/model opusplan', '/model GPT-6.3 Astraplan'],
  ['/model opus', '/model GPT-6.3 Astra'],
  ['/model gpt-6.3-astra', '/model GPT-6.3 Astra'],
  ['/model gpt-6.2-sol', '/model GPT-6.2 Sol'],
  ['/model gpt-6.1-terra', '/model GPT-6.1 Terra'],
  ['/model gpt-6-luna', '/model GPT-6 Luna'],
];

function replaceModelFooterLabels(text) {
  let filtered = text;
  for (const [source, replacement] of modelFooterLabels) {
    filtered = replaceTerminalPhrase(filtered, source, replacement);
  }

  // Claude Code occasionally emits a Select Graphic Rendition token without
  // its ESC byte after the internal footer model name. Remove that orphan only
  // when it immediately follows a model label managed by Claudex.
  for (const [, label] of modelFooterLabels) {
    filtered = filtered.replace(
      new RegExp(`(${terminalPhrasePattern(label)})\\[[0-9;]*m`, 'g'),
      '$1',
    );
  }
  return filtered;
}

function filterClaudexOutput(text) {
  const { resumeCommand, rateLimitMessages } = getLegacyFilterAssets();
  let filtered = replaceModelFooterLabels(withChatGptPlanLabel(text).replace(resumeCommand, 'claudex$1'));
  for (const [phrase, replacement] of [
    ['Opus Plan Mode', 'GPT-6.3 Astraplan'],
    ['Opus Plan', 'GPT-6.3 Astraplan'],
    ['Opus in plan mode, else Sonnet', 'GPT-6.3 Astraplan'],
    ['Use Opus in plan mode, Sonnet otherwise', 'Use GPT-6.3 Astra in plan mode, GPT-6.2 Sol otherwise'],
    ...rateLimitMessages,
  ]) {
    filtered = replaceTerminalPhrase(filtered, phrase, replacement);
  }
  return filtered;
}

function installWelcomePlanFilter() {
  const testOverride = process.env.CLAUDEX_TEST_WELCOME_FILTER === '1';
  if (process.env.CLAUDEX_INTERACTIVE_TUI !== '1'
      || (!process.stdout.isTTY && !testOverride)
      || !process.env.CLAUDEX_CHATGPT_PLAN_LABEL) return;

  const originalWrite = process.stdout.write;
  let inspectedBytes = 0;
  let active = true;
  let timeout = null;
  const streamFilter = createWelcomePlanStreamFilter();
  const restore = () => {
    if (!active) return;
    active = false;
    if (timeout) {
      clearTimeout(timeout);
      timeout = null;
    }
    if (process.stdout.write === filteredWrite) process.stdout.write = originalWrite;
  };
  function filterWelcomeChunk(chunk, encoding) {
    let byteLength = 0;
    if (typeof chunk === 'string') {
      byteLength = Buffer.byteLength(chunk, typeof encoding === 'string' ? encoding : 'utf8');
    } else if (Buffer.isBuffer(chunk) || chunk instanceof Uint8Array) {
      byteLength = chunk.byteLength;
    }
    inspectedBytes += byteLength;
    const result = streamFilter(chunk, encoding);
    if (result.replaced || inspectedBytes >= 1024 * 1024) restore();
    return result.output;
  }
  function filteredWrite(chunk, encoding, callback) {
    if (!active) return originalWrite.call(this, chunk, encoding, callback);
    const output = filterWelcomeChunk(chunk, encoding);
    return originalWrite.call(this, output, encoding, callback);
  }

  process.stdout.write = filteredWrite;
  timeout = setTimeout(restore, 15000);
  timeout.unref?.();
}

// Claude Code's plan/execution switching is implemented by its built-in
// `opusplan` selector. Expose the provider-accurate `/model astraplan` spelling
// (and the earlier `/model solplan`)
// without introducing a fake upstream model. The terminal sends bytes, not
// JavaScript characters: keep those bytes untouched and track UTF-8 only as
// metadata so an arbitrary read boundary can never corrupt a prompt.
const ESC = 0x1b;
const CR = 0x0d;
const LF = 0x0a;
const DEL = 0x7f;
const bracketedPasteEnd = [ESC, 0x5b, 0x32, 0x30, 0x31, 0x7e];

function utf8SequenceLength(byte) {
  if (byte >= 0xc2 && byte <= 0xdf) return 2;
  if (byte >= 0xe0 && byte <= 0xef) return 3;
  if (byte >= 0xf0 && byte <= 0xf4) return 4;
  return 1;
}

const MAX_TRACKED_LINE_UNITS = 256;

class InputAliasRewriter {
  constructor() {
    this.line = [];
    this.cursor = 0;
    this.reliable = true;
    this.control = null;
    this.bracketedPaste = false;
    this.pendingUtf8 = null;
    // True while the tracked line continues a multi-line prompt (after
    // backslash-Enter or a pasted newline) rather than starting a fresh one.
    this.continuation = false;
    // True when the previous read ended with a lone ESC: a key press of its own.
    this.escapeEndedRead = false;
  }

  rewrite(original) {
    const isString = typeof original === 'string';
    if (!isString && !Buffer.isBuffer(original) && !(original instanceof Uint8Array)) return original;
    const input = isString
      ? Buffer.from(original, 'utf8')
      : Buffer.from(original.buffer, original.byteOffset, original.byteLength);

    for (const unit of this.line) {
      unit.start = null;
      unit.end = null;
    }
    if (this.pendingUtf8) this.pendingUtf8.start = null;

    let output = null;
    for (let index = 0; index < input.length; index += 1) {
      output = this.processByte(input[index], input, index, output);
    }
    if (input.length > 0) {
      this.escapeEndedRead = Boolean(!this.bracketedPaste && this.control && this.control.length === 1);
    }
    if (output === null) {
      if (isString || Buffer.isBuffer(original)) return original;
      return Buffer.from(input);
    }
    const rewritten = Buffer.from(output);
    if (isString) return rewritten.toString('utf8');
    return rewritten.equals(input) && Buffer.isBuffer(original) ? original : rewritten;
  }

  processByte(byte, input, index, output) {
    if (this.control && !this.bracketedPaste && this.endsEscapeBefore(byte)) {
      // The pending ESC was a complete key press (Escape to interrupt or
      // dismiss) or an SS3 introducer without a valid final byte. This byte is
      // ordinary input and is processed below like any other.
      this.control = null;
    }
    this.escapeEndedRead = false;
    if (this.control) {
      const start = output === null ? index : output.length;
      if (output !== null) output.push(byte);
      this.control.push({ byte, start, end: start + 1 });
      if (this.bracketedPaste) this.continueBracketedPasteControl();
      else this.continueControl();
      return output;
    }

    if (byte === ESC) {
      const start = output === null ? index : output.length;
      if (output !== null) output.push(byte);
      this.control = [{ byte, start, end: start + 1 }];
      return output;
    }

    if (!this.bracketedPaste && (byte === CR || byte === LF)) {
      return this.submit(input, index, output, byte);
    }

    const start = output === null ? index : output.length;
    if (output !== null) output.push(byte);
    this.consumeLogicalByte(byte, start, start + 1);
    return output;
  }

  continueBracketedPasteControl() {
    const length = this.control.length;
    let isPrefix = length <= bracketedPasteEnd.length;
    if (isPrefix) {
      for (let i = 0; i < length; i += 1) {
        if (this.control[i].byte !== bracketedPasteEnd[i]) {
          isPrefix = false;
          break;
        }
      }
    }
    if (isPrefix && length < bracketedPasteEnd.length) return;
    if (isPrefix) {
      this.control = null;
      this.bracketedPaste = false;
      return;
    }

    // An ESC that is not the paste terminator is literal pasted content.
    const literal = this.control;
    this.control = null;
    for (const entry of literal) this.consumeLogicalByte(entry.byte, entry.start, entry.end);
  }

  endsEscapeBefore(byte) {
    const length = this.control.length;
    // A read that ended right after ESC was the Escape key itself unless the
    // next read continues a split CSI or SS3 sequence.
    if (length === 1) return this.escapeEndedRead && byte !== 0x5b && byte !== 0x4f;
    // SS3 (ESC O final) carries application-mode cursor keys.
    return length === 2 && this.control[1].byte === 0x4f && (byte < 0x40 || byte > 0x7e);
  }

  continueControl() {
    const length = this.control.length;
    if (length === 1) return;
    const second = this.control[1].byte;
    if (second === 0x4f) {
      if (length < 3) return;
      const final = this.control[2].byte;
      this.control = null;
      this.applyCsi('', final);
      return;
    }
    if (second !== 0x5b) {
      // Alt key bindings (word moves, Alt-Backspace, Alt-D) edit the prompt in
      // ways this tracker does not model, so stop trusting it until submit.
      this.control = null;
      this.reliable = false;
      return;
    }
    const final = this.control[length - 1].byte;
    if (length < 3 || final < 0x40 || final > 0x7e) {
      if (length > 64) this.control = null;
      return;
    }
    let parameters = '';
    for (let i = 2; i < length - 1; i += 1) {
      parameters += String.fromCharCode(this.control[i].byte);
    }
    this.control = null;
    this.applyCsi(parameters, final);
  }

  applyCsi(parameters, final) {
    // Non-editing terminal reports (SGR mouse tracking ESC[<b;x;yM/m and cursor
    // position reports ESC[row;colR) arrive interleaved with keystrokes in
    // fullscreen TUIs and must not poison line tracking.
    if ((parameters.startsWith('<') && (final === 0x4d || final === 0x6d)) || final === 0x52) {
      return;
    }
    const count = Math.max(1, Number.parseInt(parameters, 10) || 1);
    if (parameters.includes(';') || final === 0x75) {
      // Modified keys (Ctrl or Alt arrows move by word) and CSI u key reports
      // carry edits the tracker cannot reproduce.
      this.reliable = false;
      return;
    }
    if (final === 0x44) { // Cursor left.
      if (this.reliable) this.cursor = Math.max(0, this.cursor - count);
    } else if (final === 0x43) { // Cursor right.
      if (this.reliable) this.cursor = Math.min(this.line.length, this.cursor + count);
    } else if (final === 0x48 || (final === 0x7e && /^(1|7)$/.test(parameters))) {
      if (this.reliable) this.cursor = 0;
    } else if (final === 0x46 || (final === 0x7e && /^(4|8)$/.test(parameters))) {
      if (this.reliable) this.cursor = this.line.length;
    } else if (final === 0x7e && parameters === '3') { // Delete.
      if (this.reliable && this.cursor < this.line.length) this.line.splice(this.cursor, 1);
    } else if (final === 0x7e && parameters === '200') {
      this.bracketedPaste = true;
    } else if (final === 0x41 || final === 0x42) {
      // History contents belong to Claude Code and cannot be reconstructed.
      this.reliable = false;
    }
  }

  consumeLogicalByte(byte, start, end) {
    if (this.pendingUtf8) {
      if (byte >= 0x80 && byte <= 0xbf) {
        this.pendingUtf8.bytes.push(byte);
        this.pendingUtf8.end = this.pendingUtf8.start == null ? null : end;
        if (this.pendingUtf8.bytes.length === this.pendingUtf8.expected) this.commitUtf8();
        return;
      }
      this.commitInvalidUtf8();
    }

    if (byte === CR || byte === LF) {
      // A pasted newline starts another line of the same multi-line prompt.
      this.line = [];
      this.cursor = 0;
      this.reliable = true;
      this.continuation = true;
    } else if (byte === 0x03) { // Ctrl-C clears the whole prompt.
      this.line = [];
      this.cursor = 0;
      this.reliable = true;
      this.continuation = false;
    } else if (byte === 0x15) { // Ctrl-U.
      this.line = [];
      this.cursor = 0;
      this.reliable = true;
    } else if (byte === 0x01) { // Ctrl-A.
      if (this.reliable) this.cursor = 0;
    } else if (byte === 0x05) { // Ctrl-E.
      if (this.reliable) this.cursor = this.line.length;
    } else if (byte === DEL || byte === 0x08) {
      if (this.reliable && this.cursor > 0) {
        this.line.splice(this.cursor - 1, 1);
        this.cursor -= 1;
      }
    } else if (byte === 0x04) { // Ctrl-D.
      if (this.reliable && this.cursor < this.line.length) this.line.splice(this.cursor, 1);
    } else if (byte === 0x09) {
      this.insertUnit('\t', start, end);
    } else if (byte >= 0x20 && byte <= 0x7e) {
      this.insertUnit(String.fromCharCode(byte), start, end);
    } else if (byte < 0x20) {
      // Ctrl-W, Ctrl-K, Ctrl-Y, Ctrl-T, Ctrl-B, Ctrl-F and other bindings edit
      // or move within the prompt in ways the tracker does not model.
      this.reliable = false;
    } else if (byte >= 0x80) {
      const expected = utf8SequenceLength(byte);
      if (expected === 1) this.insertUnit('\ufffd', start, end);
      else this.pendingUtf8 = { bytes: [byte], expected, start, end };
    }
  }

  insertUnit(text, start, end) {
    if (!this.reliable) return;
    if (this.line.length >= MAX_TRACKED_LINE_UNITS) {
      this.reliable = false;
      this.line = [];
      this.cursor = 0;
      return;
    }
    const unit = { text, start, end };
    if (this.cursor === this.line.length) this.line.push(unit);
    else this.line.splice(this.cursor, 0, unit);
    this.cursor += 1;
  }

  commitUtf8() {
    const pending = this.pendingUtf8;
    this.pendingUtf8 = null;
    this.insertUnit(Buffer.from(pending.bytes).toString('utf8'), pending.start, pending.end);
  }

  commitInvalidUtf8() {
    const pending = this.pendingUtf8;
    this.pendingUtf8 = null;
    for (let index = 0; index < pending.bytes.length; index += 1) {
      this.insertUnit('\ufffd', index === 0 ? pending.start : null, index === pending.bytes.length - 1 ? pending.end : null);
    }
  }

  submit(input, index, output, newline) {
    if (this.pendingUtf8) this.commitInvalidUtf8();
    const line = this.reliable ? this.line.map((unit) => unit.text).join('') : '';
    // Claude Code turns Enter after a trailing backslash into a newline within
    // the same prompt instead of submitting it.
    const continues = this.reliable && this.line.length > 0 && (
      this.line[this.line.length - 1].text === '\\'
      || (this.cursor > 0 && this.line[this.cursor - 1].text === '\\'));
    // Only a slash command that starts a fresh prompt is a command.
    const freshPrompt = !this.continuation && !continues;
    const solplan = freshPrompt && line.match(/^\/model[ \t]+(?:astraplan|solplan)[ \t]*$/i);
    if (solplan) {
      if (output === null) output = Array.from(input.subarray(0, index));
      const prefix = line.match(/^\/model[ \t]+/i)[0];
      const argumentStart = [...prefix].length;
      const replacedUnits = this.line.slice(argumentStart);
      const first = replacedUnits[0];
      const contiguous = first && replacedUnits.every((unit, unitIndex) => (
        unit.start != null && unit.end != null
        && (unitIndex === 0 || replacedUnits[unitIndex - 1].end === unit.start)
      ));
      if (contiguous) {
        output.splice(first.start, replacedUnits[replacedUnits.length - 1].end - first.start,
          ...Buffer.from('opusplan', 'ascii'));
      } else {
        if (this.cursor < this.line.length) output.push(ESC, 0x5b, 0x46);
        output.push(...Array(replacedUnits.length).fill(DEL), ...Buffer.from('opusplan', 'ascii'));
      }
      process.env.CLAUDEX_MODEL_MODE = 'solplan';
    } else if (freshPrompt && /^\/model(?:[ \t]+.*)?$/i.test(line)) {
      delete process.env.CLAUDEX_MODEL_MODE;
    }
    if (output !== null) output.push(newline);
    this.continuation = continues;
    this.line = [];
    this.cursor = 0;
    this.reliable = true;
    return output;
  }
}

function createInputRewriter() {
  return new InputAliasRewriter();
}

let defaultInputRewriter = null;
function rewriteSolplanInput(text) {
  if (!defaultInputRewriter) defaultInputRewriter = createInputRewriter();
  return defaultInputRewriter.rewrite(text);
}

if (!preloadProbeOnly && (process.stdin.isTTY || process.env.CLAUDEX_TEST_TTY_INPUT === '1')) {
  // Bun's native stdin implementation dispatches raw-mode input directly to
  // registered listeners instead of consistently calling the JavaScript
  // EventEmitter.emit method. Wrap the listener boundary, and the read method
  // used by readable-mode consumers, so both Claude Code input paths see the
  // same exact-command alias.
  const listenerWrappers = new WeakMap();
  const wrappedListeners = new WeakSet();
  let registeringOnceWrapper = false;
  const wrapDataListener = (listener) => {
    if (typeof listener !== 'function' || wrappedListeners.has(listener)) return listener;
    if (listenerWrappers.has(listener)) return listenerWrappers.get(listener);
    const rewriter = createInputRewriter();
    const wrapped = function claudexInputListener(chunk, ...rest) {
      return listener.call(this, rewriter.rewrite(chunk), ...rest);
    };
    listenerWrappers.set(listener, wrapped);
    wrappedListeners.add(wrapped);
    return wrapped;
  };

  for (const method of ['on', 'addListener', 'once', 'prependListener', 'prependOnceListener']) {
    if (typeof process.stdin[method] !== 'function') continue;
    const original = process.stdin[method];
    process.stdin[method] = function claudexInputRegistration(event, listener, ...rest) {
      if (registeringOnceWrapper) return original.call(this, event, listener, ...rest);
      const registered = event === 'data' ? wrapDataListener(listener) : listener;
      if (event !== 'data' || (method !== 'once' && method !== 'prependOnceListener')) {
        return original.call(this, event, registered, ...rest);
      }
      // Node implements once() through this.on(). Do not wrap its internal
      // once-wrapper a second time after wrapping the user's listener here.
      registeringOnceWrapper = true;
      try {
        return original.call(this, event, registered, ...rest);
      } finally {
        registeringOnceWrapper = false;
      }
    };
  }
  for (const method of ['off', 'removeListener']) {
    if (typeof process.stdin[method] !== 'function') continue;
    const original = process.stdin[method];
    process.stdin[method] = function claudexInputRemoval(event, listener, ...rest) {
      const registered = event === 'data' && listenerWrappers.has(listener) ? listenerWrappers.get(listener) : listener;
      return original.call(this, event, registered, ...rest);
    };
  }

  if (typeof process.stdin.read === 'function') {
    const originalRead = process.stdin.read;
    const readableRewriter = createInputRewriter();
    process.stdin.read = function claudexInputRead(...args) {
      const chunk = originalRead.apply(this, args);
      // Data-mode consumers are transformed once at their listener boundary.
      // Native stream machinery may call read() internally before emitting
      // that same chunk, so rewriting here as well would apply edits twice.
      if (chunk == null || this.listenerCount('data') > 0) return chunk;
      return readableRewriter.rewrite(chunk);
    };
  }
}

// Keep all process output native except for the one welcome-field write above.
// The replacement preserves Claude Code's absolute cursor anchor, fills the
// original field width, restores the native writer immediately, and never runs
// for print/JSON output.
if (!preloadProbeOnly) installWelcomePlanFilter();

module.exports = {
  chatGptPlanLabel,
  createInputRewriter,
  createWelcomePlanStreamFilter,
  filterClaudexOutput,
  replaceWelcomeBillingColumns,
  rewriteSolplanInput,
};
