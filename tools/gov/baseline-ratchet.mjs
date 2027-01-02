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
import { resolve } from 'node:path';
import { getCliArg, hasCliFlag, isMainModule } from './config.mjs';

const REGEX_PREV = new Set([
  '(', ',', '=', ':', '[', '!', '&', '|', '?', '{', '}', ';', '+', '-', '*', '%', '~', '^', '<', '>',
]);

/** Strip single-line comments while preserving string literals and URL schemes. */
export function stripLineComments(line) {
  return stripCommentsPreservingLiterals(line, { stripSlashComments: true, stripHashComments: false });
}

/**
 * Strip `/* ... * /`, `// ...`, and/or `# ...` comments while preserving string literals,
 * template literals, regex literals, and exact newline/line-number alignment.
 */
export function stripCommentsPreservingLiterals(
  src,
  { stripSlashComments = true, stripHashComments = false } = {},
) {
  let out = '';
  let inStr = null;
  let inLineComment = false;
  let inBlockComment = false;
  let inRegex = false;
  let inRegexClass = false;
  let lastSig = ';';
  const tplBraceStack = [];

  for (let i = 0; i < src.length; i++) {
    const ch = src[i];
    const next = src[i + 1];

    if (inLineComment) {
      if (ch === '\n') {
        inLineComment = false;
        out += '\n';
      } else if (ch === '\r') {
        out += '\r';
      }
      continue;
    }

    if (inBlockComment) {
      if (ch === '*' && next === '/') {
        inBlockComment = false;
        i++;
      } else if (ch === '\n') {
        out += '\n';
      } else if (ch === '\r') {
        out += '\r';
      }
      continue;
    }

    if (inStr) {
      out += ch;
      if (ch === '\\' && i + 1 < src.length) {
        out += next;
        i++;
        continue;
      }
      if (inStr === '`' && ch === '$' && next === '{') {
        out += next;
        i++;
        tplBraceStack.push(0);
        inStr = null;
        lastSig = '{';
        continue;
      }
      if (ch === inStr) {
        inStr = null;
        lastSig = '"';
      } else if ((inStr === "'" || inStr === '"') && ch === '\n') {
        // Recover from unclosed single-line quote so later lines are still scanned
        inStr = null;
      }
      continue;
    }

    if (inRegex) {
      out += ch;
      if (ch === '\\' && i + 1 < src.length) {
        out += next;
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
      if (ch === '\n') {
        inRegex = false;
        inRegexClass = false;
        continue;
      }
      if (ch === '/' && !inRegexClass) {
        inRegex = false;
        lastSig = ')';
      }
      continue;
    }

    if (stripSlashComments && ch === '/' && next === '/') {
      inLineComment = true;
      i++;
      continue;
    }
    if (stripSlashComments && ch === '/' && next === '*') {
      inBlockComment = true;
      i++;
      continue;
    }
    if (stripHashComments && ch === '#') {
      const prev = i > 0 ? src[i - 1] : '\n';
      // Preserve shell `$#`, `${#var}`, and non-comment tokens like `foo#bar`
      if (prev === '\n' || prev === '\r' || prev === ' ' || prev === '\t' || prev === ';') {
        inLineComment = true;
        continue;
      }
    }
    if (
      stripSlashComments &&
      !stripHashComments &&
      ch === '/' &&
      (REGEX_PREV.has(lastSig) ||
        /\b(?:return|typeof|void|throw|case|in|of|new|delete)$/.test(src.slice(Math.max(0, i - 12), i).trimEnd()))
    ) {
      inRegex = true;
      inRegexClass = false;
      out += ch;
      continue;
    }

    if (ch === "'" || ch === '"' || ch === '`') {
      inStr = ch;
      out += ch;
      continue;
    }

    if (tplBraceStack.length > 0) {
      if (ch === '{') {
        tplBraceStack[tplBraceStack.length - 1]++;
      } else if (ch === '}') {
        if (tplBraceStack[tplBraceStack.length - 1] === 0) {
          tplBraceStack.pop();
          inStr = '`';
          out += ch;
          continue;
        }
        tplBraceStack[tplBraceStack.length - 1]--;
      }
    }

    out += ch;
    if (!/\s/.test(ch)) lastSig = ch;
  }

  return out;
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

  const rawLines = src.split(/\r?\n/);
  const strippedSrc =
    stripSlashComments || stripHashComments
      ? stripCommentsPreservingLiterals(src, { stripSlashComments, stripHashComments })
      : src;
  const cleanLines = strippedSrc.split(/\r?\n/);
  const hits = [];
  const rx = pattern instanceof RegExp
    ? new RegExp(pattern.source, pattern.flags.includes('g') ? pattern.flags : `${pattern.flags}g`)
    : new RegExp(pattern, 'g');

  for (let i = 0; i < rawLines.length; i++) {
    if (exemptRanges.some(([start, end]) => i >= start && i <= end)) continue;

    const raw = rawLines[i];
    let line = cleanLines[i] ?? '';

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

if (isMainModule(import.meta.url)) {
  main();
}
