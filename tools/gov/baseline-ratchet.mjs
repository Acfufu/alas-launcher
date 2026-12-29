#!/usr/bin/env node
// Copyright 2026 Acfufu
// SPDX-License-Identifier: Apache-2.0
// Source: https://github.com/Acfufu/repo-governance-kit
//
// baseline-ratchet.mjs — Reusable numeric debt ratchet engine.
// Counts pattern matches across tracked source files while respecting comment/block
// exemptions, fails if any count rises above its recorded baseline, and emits
// tighten hints when debt drops. Refuses `--update-baseline` when `priorFailed` is true.
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { getCliArg, hasCliFlag } from './config.mjs';

/** Strip single-line comments while preserving URL schemes like https://. */
export function stripLineComments(line) {
  return line.replace(/(^|[^:\\])\/\/.*$/, '$1');
}

/**
 * Find balanced `{ ... }` span starting at `openBraceIdx`, skipping strings,
 * regex literals, and comments so nested scopes never miscount braces.
 */
export function extractBraceBlock(src, openBraceIdx) {
  if (openBraceIdx < 0 || src[openBraceIdx] !== '{') return null;
  let depth = 0;
  let inStr = null;
  let inLineComment = false;
  let inBlockComment = false;
  let inRegex = false;
  let inRegexClass = false;
  let lastSig = '{';
  const REGEX_PREV = new Set(['(', ',', '=', ':', '[', '!', '&', '|', '?', '{', '}', ';', '+', '-', '*', '%', '~', '^', '<', '>']);

  for (let i = openBraceIdx; i < src.length; i++) {
    const ch = src[i];
    const next = src[i + 1];
    if (inLineComment) {
      if (ch === '\n') inLineComment = false;
      continue;
    }
    if (inBlockComment) {
      if (ch === '*' && next === '/') {
        inBlockComment = false;
        i++;
      }
      continue;
    }
    if (inStr) {
      if (ch === '\\') {
        i++;
        continue;
      }
      if (ch === inStr) {
        inStr = null;
        lastSig = '"';
      }
      continue;
    }
    if (inRegex) {
      if (ch === '\\') {
        i++;
        continue;
      }
      if (ch === '[') {
        inRegexClass = true;
        continue;
      }
      if (ch === ']') {
        inRegexClass = false;
        continue;
      }
      if (ch === '/' && !inRegexClass) {
        inRegex = false;
        lastSig = ')';
      }
      continue;
    }
    if (ch === '/' && next === '/') {
      inLineComment = true;
      i++;
      continue;
    }
    if (ch === '/' && next === '*') {
      inBlockComment = true;
      i++;
      continue;
    }
    if (
      ch === '/' &&
      (REGEX_PREV.has(lastSig) ||
        /\b(?:return|typeof|void|throw|case|in|of|new|delete)$/.test(src.slice(Math.max(0, i - 12), i).trimEnd()))
    ) {
      inRegex = true;
      inRegexClass = false;
      continue;
    }
    if (ch === "'" || ch === '"' || ch === '`') {
      inStr = ch;
      continue;
    }
    if (ch === '{') {
      depth++;
      lastSig = '{';
    } else if (ch === '}') {
      depth--;
      lastSig = '}';
      if (depth === 0) return { start: openBraceIdx, end: i, body: src.slice(openBraceIdx, i + 1) };
    } else if (!/\s/.test(ch)) {
      lastSig = ch;
    }
  }
  return null;
}

/**
 * Scan source lines for `pattern`, stripping block/line comments (`/* ... * /`, `// ...`,
 * or `# ...` when `hashComments` is true) and replacing any `exemptLineRegexes` matches.
 */
export function scanPatternInSource(src, relPath, pattern, options = {}) {
  const {
    stripSlashComments = true,
    stripHashComments = false,
    exemptLineRegexes = [],
    exemptRanges = [],
  } = options;

  const lines = src.split(/\r?\n/);
  const hits = [];
  let inBlockComment = false;
  const rx = pattern instanceof RegExp
    ? new RegExp(pattern.source, pattern.flags.includes('g') ? pattern.flags : `${pattern.flags}g`)
    : new RegExp(pattern, 'g');

  for (let i = 0; i < lines.length; i++) {
    if (exemptRanges.some(([start, end]) => i >= start && i <= end)) continue;

    const raw = lines[i];
    let line = '';
    if (stripSlashComments) {
      for (let j = 0; j < raw.length; j++) {
        if (inBlockComment) {
          if (raw[j] === '*' && raw[j + 1] === '/') {
            inBlockComment = false;
            j++;
          }
          continue;
        }
        if (raw[j] === '/' && raw[j + 1] === '*') {
          inBlockComment = true;
          j++;
          continue;
        }
        line += raw[j];
      }
      line = stripLineComments(line);
    } else {
      line = raw;
    }

    if (stripHashComments) {
      line = line.replace(/(^|\s)#.*$/, '$1');
    }

    for (const ex of exemptLineRegexes) {
      line = line.replace(ex, ' ');
    }

    rx.lastIndex = 0;
    let m;
    while ((m = rx.exec(line)) !== null) {
      hits.push({ file: relPath, line: i + 1, match: m[0], text: raw.trim() });
      if (m[0].length === 0) rx.lastIndex++;
    }
  }
  return hits;
}

/**
 * Evaluate a baseline JSON file (`{ schemaVersion: 1, files: { relPath: maxCount } }`)
 * using `scanFn(src, relPath) -> hits[]`.
 */
export function evaluateBaselineRatchet({
  repoRoot,
  baselinePath,
  scanFn,
  updateBaseline = false,
  priorFailed = false,
  verbose = false,
}) {
  const checks = [];
  const hints = [];
  const observed = {};
  const tightened = [];

  if (!existsSync(baselinePath)) {
    return {
      ok: false,
      checks: [{ ok: false, name: `baseline file exists (${baselinePath})`, extra: 'missing' }],
      hints: [],
      observed,
      tightened,
    };
  }

  let baseline;
  try {
    baseline = JSON.parse(readFileSync(baselinePath, 'utf8'));
  } catch (err) {
    return {
      ok: false,
      checks: [{ ok: false, name: `baseline JSON parses (${baselinePath})`, extra: err.message }],
      hints: [],
      observed,
      tightened,
    };
  }

  const files = baseline.files || {};
  const trackedPaths = Object.keys(files);
  checks.push({
    ok: trackedPaths.length > 0,
    name: `baseline tracks ${trackedPaths.length} file(s)`,
    extra: trackedPaths.length === 0 ? 'empty files map' : undefined,
  });

  let localFail = trackedPaths.length === 0;
  for (const relPath of trackedPaths) {
    const absPath = resolve(repoRoot, relPath);
    if (!existsSync(absPath)) {
      localFail = true;
      checks.push({ ok: false, name: `${relPath}: tracked file exists`, extra: 'missing on disk' });
      continue;
    }
    const src = readFileSync(absPath, 'utf8');
    const hits = scanFn(src, relPath);
    const maxAllowed = files[relPath];
    observed[relPath] = hits.length;

    if (verbose && hits.length > 0) {
      hints.push(`[verbose] ${relPath} (${hits.length} hit(s)):`);
      for (const h of hits.slice(0, 15)) {
        hints.push(`  L${h.line}: ${h.match} | ${h.text.slice(0, 100)}`);
      }
    }

    if (hits.length > maxAllowed) {
      localFail = true;
      const sample = hits.slice(0, 8).map((h) => `L${h.line}:${h.match}`).join(', ');
      checks.push({
        ok: false,
        name: `${relPath}: ${hits.length} exceeds baseline ${maxAllowed} (+${hits.length - maxAllowed})`,
        extra: sample,
      });
    } else if (hits.length < maxAllowed) {
      checks.push({
        ok: true,
        name: `${relPath}: ${hits.length} <= baseline ${maxAllowed} (improved by -${maxAllowed - hits.length})`,
      });
      tightened.push({ relPath, from: maxAllowed, to: hits.length });
      hints.push(`HINT can tighten baseline for ${relPath}: ${maxAllowed} -> ${hits.length} (re-run with --update-baseline)`);
    } else {
      checks.push({ ok: true, name: `${relPath}: ${hits.length} === baseline ${maxAllowed}` });
    }
  }

  if (updateBaseline) {
    if (priorFailed || localFail) {
      localFail = true;
      checks.push({
        ok: false,
        name: 'refuse --update-baseline while failures exist',
        extra: 'fix failing assertions before tightening baseline',
      });
    } else {
      const next = { ...baseline, files: { ...files, ...observed } };
      writeFileSync(baselinePath, `${JSON.stringify(next, null, 2)}\n`, 'utf8');
      hints.push(`Updated baseline at ${baselinePath}: ${JSON.stringify(observed)}`);
    }
  }

  return { ok: !localFail, checks, hints, observed, tightened };
}

function main() {
  const argv = process.argv.slice(2);
  if (hasCliFlag(argv, '-h') || hasCliFlag(argv, '--help')) {
    console.log([
      'Usage: node baseline-ratchet.mjs --baseline <file> --pattern <regex> [options]',
      '  --repo <dir>         Repository root (default: cwd)',
      '  --baseline <file>    Path to baseline JSON file',
      '  --pattern <regex>    Regex pattern to count',
      '  --flags <flags>      Regex flags (default: g)',
      '  --hash-comments      Also strip `# ...` comments',
      '  --update-baseline    Persist lowered counts when all checks pass',
      '  --verbose            Print matched lines',
    ].join('\n'));
    process.exit(0);
  }

  const repoRoot = resolve(getCliArg(argv, '--repo') || process.cwd());
  const baselineArg = getCliArg(argv, '--baseline');
  const patternArg = getCliArg(argv, '--pattern');
  if (!baselineArg || !patternArg) {
    console.error('Missing required --baseline or --pattern (use --help)');
    process.exit(2);
  }
  const flags = getCliArg(argv, '--flags') || 'g';
  const rx = new RegExp(patternArg, flags.includes('g') ? flags : `${flags}g`);
  const res = evaluateBaselineRatchet({
    repoRoot,
    baselinePath: resolve(repoRoot, baselineArg),
    scanFn: (src, rel) =>
      scanPatternInSource(src, rel, rx, { stripHashComments: hasCliFlag(argv, '--hash-comments') }),
    updateBaseline: hasCliFlag(argv, '--update-baseline'),
    verbose: hasCliFlag(argv, '--verbose'),
  });

  for (const c of res.checks) {
    console.log(`  ${c.ok ? 'PASS' : 'FAIL'} ${c.name}${c.extra ? ` :: ${c.extra}` : ''}`);
  }
  for (const h of res.hints) console.log(`  ${h}`);
  process.exit(res.ok ? 0 : 1);
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main();
}
