#!/usr/bin/env node
// Copyright 2026 Acfufu
// SPDX-License-Identifier: Apache-2.0
// Source: https://github.com/Acfufu/repo-governance-kit
//
// gov-ratchet.mjs — Configuration-driven static governance & hygiene ratchet.
// Zero external dependencies; Node.js >= 20 standard library only.
//
// Guards (each driven by `.governance.json`):
//   1. Built-in self-tests for dual-axis Seen parser & security matchers
//   2. LESSONS.md line cap, headroom hint, dual-axis Seen consistency & promotion hints
//   3. Memory document wiring (CLAUDE.md <-> AGENTS.md <-> DECISIONS.md, headroom budget)
//   4. Tracked file hygiene & zero-dependency root enforcement via `git ls-files -z`
//   5. Version & license consistency across declared manifests/docs
//   6. PR template & pr-triage "Not run" verification contract
//   7. CI <-> Release check alignment & GitHub Actions workflow security invariants
import { spawnSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import {
  getCliArg,
  hasCliFlag,
  isMainModule,
  loadGovernanceConfig,
  matchesAnyPath,
  resolveRepoPath,
  toPosixPath,
} from './config.mjs';
import {
  classifyLesson,
  isValidSeenEntry,
  parseActiveLessonsText,
} from './retro-digest.mjs';

function escapeRegex(str) {
  return str.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

/** Compute non-blocking headroom hint when `lineCount` is inside `[warnLines, maxLines]`. */
export function lessonsHeadroomHint(lineCount, warnLines = 135, maxLines = 150) {
  if (lineCount > maxLines || lineCount < warnLines) return null;
  return `HINT LESSONS.md line budget nearing cap (${lineCount}/${maxLines}, ${maxLines - lineCount} left) -> run retro-digest and promote/compact entries before hitting ${maxLines}`;
}

/** Check GitHub Actions workflow security invariants on stripped (non-comment) YAML lines. */
export function inspectWorkflowSecurity(triageYml, releaseYml) {
  const findings = [];
  if (triageYml !== null) {
    const code = triageYml
      .split(/\r?\n/)
      .filter((l) => !/^\s*#/.test(l))
      .join('\n');
    const usesCheckout = /\bactions\/checkout\b/.test(code);
    const interpolatesUntrusted = /\$\{\{\s*github\.(?:event\.pull_request\.(?:title|body|head\.)|head_ref)/.test(code);
    const hasContentsWrite = /contents:\s*write\b/.test(code);
    findings.push({
      ok: !usesCheckout,
      name: 'pr-triage workflow never uses actions/checkout (pull_request_target safety)',
    });
    findings.push({
      ok: !interpolatesUntrusted,
      name: 'pr-triage workflow never interpolates untrusted PR strings via ${{ ... }}',
    });
    findings.push({
      ok: /^permissions:/m.test(code) && !hasContentsWrite,
      name: 'pr-triage workflow declares minimal permissions without contents: write',
    });
  }
  if (releaseYml !== null) {
    const code = releaseYml
      .split(/\r?\n/)
      .filter((l) => !/^\s*#/.test(l))
      .join('\n');
    findings.push({
      ok:
        /^\s*tags:\s*(?:\r?\n|\[|['"])/m.test(code) &&
        !/\bpull_request(?:_target)?\b/.test(code) &&
        !/^\s*branches(?:-ignore)?:\s*/m.test(code),
      name: 'release workflow triggers exclusively on version tags (never on PRs)',
    });
    findings.push({
      ok: /\bdraft:\s*true\b/.test(code),
      name: 'release workflow creates Draft Releases only (requires maintainer publish)',
    });
  }
  return findings;
}

/** Built-in synthetic self-tests ensuring parser/validator precision cannot silently regress. */
export function runRatchetSelfTests() {
  const checks = [];
  const synthetic = [
    '# LESSONS',
    '> Example rule in header: Seen 3× (2026-01-01, 2026-01-02, 2026-01-03).',
    '## Active Lessons',
    '1. **Sample chronic**',
    '   - Seen 3× / 3d (2026-12-01, 2026-12-02, 2026-12-03).',
    '2. **Sample acute**',
    '   - Seen 4× / 2d (2026-12-04, 2026-12-05).',
    '3. **Sample watch**',
    '   - Seen 2× / 2d (2026-12-04, 2026-12-05).',
    '4. **Sample idle**',
    '   - Seen 1× / 1d (2026-12-06).',
    '5. **Sample legacy single-axis**',
    '   - Seen 3× (2026-12-06).',
  ].join('\n');

  const parsed = parseActiveLessonsText(synthetic);
  const buckets = parsed.entries.map((e) => `${e.title.split(' ')[1]}:${classifyLesson(e)}`);
  checks.push({
    ok:
      parsed.hasSection &&
      parsed.titleCount === 5 &&
      parsed.entries.length === 4 &&
      JSON.stringify(buckets) === JSON.stringify(['chronic:chronic', 'acute:acute', 'watch:watch', 'idle:idle']),
    name: 'self-test: Active Lessons parser extracts dual-axis Seen metadata & classifies buckets',
    extra: { titleCount: parsed.titleCount, parsedCount: parsed.entries.length, buckets },
  });
  checks.push({
    ok: parsed.entries.length === parsed.titleCount - 1 && parsed.missingSeen === 1,
    name: 'self-test: legacy single-axis Seen line drops out so per-lesson check catches it',
  });

  const skewSynthetic = [
    '# LESSONS',
    '## Active Lessons',
    '1. **Double seen lesson**',
    '   - Seen 1× / 1d (2026-12-01).',
    '   - Seen 2× / 2d (2026-12-01, 2026-12-02).',
    '2. **Missing seen lesson**',
    '   - No seen line here.',
  ].join('\n');
  const skewParsed = parseActiveLessonsText(skewSynthetic);
  checks.push({
    ok: skewParsed.missingSeen === 1 && skewParsed.duplicateSeenLessons.length === 1,
    name: 'self-test: duplicate Seen on one lesson cannot mask missing Seen on another',
    extra: { missingSeen: skewParsed.missingSeen, duplicate: skewParsed.duplicateSeenLessons },
  });

  const validatorCases = [
    [{ count: 3, days: 1, dates: ['2026-12-07'] }, true],
    [{ count: 3, days: 3, dates: ['2026-12-01', '2026-12-02', '2026-12-03'] }, true],
    [{ count: 1, days: 2, dates: ['2026-12-01', '2026-12-02'] }, false],
    [{ count: 3, days: 2, dates: ['2026-12-01'] }, false],
    [{ count: 2, days: 0, dates: [] }, false],
  ];
  checks.push({
    ok: validatorCases.every(([entry, want]) => isValidSeenEntry(entry) === want),
    name: 'self-test: Seen validator enforces 1 <= D <= N and D === unique date count',
  });
  checks.push({
    ok:
      lessonsHeadroomHint(134) === null &&
      typeof lessonsHeadroomHint(135) === 'string' &&
      typeof lessonsHeadroomHint(150) === 'string' &&
      lessonsHeadroomHint(151) === null,
    name: 'self-test: headroom HINT triggers exclusively within [warnLines, maxLines]',
  });
  return checks;
}

/** Run all governance ratchet checks against `repoRoot` using `config`. */
export function runGovRatchet(repoRoot, config) {
  const root = resolve(repoRoot);
  const sections = [];
  const hints = [];

  const addSection = (title, checks) => sections.push({ title, checks });

  /* ---- 1. Self-tests ----------------------------------------------------- */
  addSection('1. ratchet self-tests', runRatchetSelfTests());

  /* ---- 2. LESSONS.md cap & dual-axis metadata ---------------------------- */
  {
    const checks = [];
    const lcfg = config.memory?.lessons || {};
    const lessonsRel = lcfg.path || 'LESSONS.md';
    const maxLines = lcfg.maxLines ?? 150;
    const warnLines = lcfg.warnLines ?? 135;
    const chronicDays = lcfg.chronicDays ?? 3;
    const acuteHits = lcfg.acuteHits ?? 3;
    const lessonsAbs = resolveRepoPath(root, lessonsRel);
    const exists = existsSync(lessonsAbs);
    checks.push({ ok: exists, name: `${lessonsRel} exists` });

    if (exists) {
      const md = readFileSync(lessonsAbs, 'utf8');
      const parsed = parseActiveLessonsText(md, { maxLines, warnLines, chronicDays, acuteHits });
      checks.push({
        ok: parsed.lines <= maxLines,
        name: `${lessonsRel} line budget: ${parsed.lines} <= ${maxLines}`,
        extra: parsed.overCap ? `exceeded by +${parsed.lines - maxLines} lines` : undefined,
      });
      const hint = lessonsHeadroomHint(parsed.lines, warnLines, maxLines);
      if (hint) hints.push(hint);

      checks.push({ ok: parsed.hasSection, name: `${lessonsRel} contains "## Active Lessons" section` });
      const perLessonOk =
        parsed.missingSeen === 0 &&
        (parsed.duplicateSeenLessons?.length || 0) === 0 &&
        (parsed.orphanSeenCount || 0) === 0 &&
        parsed.entries.length === parsed.titleCount;
      checks.push({
        ok: perLessonOk,
        name: `all ${parsed.titleCount} active lesson(s) carry exactly one parseable "Seen N× / Dd (dates)" line`,
        extra: !perLessonOk
          ? {
              titles: parsed.titleCount,
              parsed: parsed.entries.length,
              missingSeenLessons: parsed.missingSeenLessons,
              duplicateSeenLessons: parsed.duplicateSeenLessons,
              orphanSeenCount: parsed.orphanSeenCount,
            }
          : undefined,
      });
      checks.push({
        ok: parsed.malformed.length === 0,
        name: `all ${parsed.entries.length} active lesson(s) have self-consistent Seen metadata`,
        extra: parsed.malformed.length ? parsed.malformed : undefined,
      });
      for (const e of parsed.chronic) {
        hints.push(
          `HINT LESSONS CHRONIC promote candidate (Seen ${e.count}× / ${e.days}d: ${e.dates.join(', ')}): "${e.title}" -> promote to AGENTS.md or static ratchet and remove from ${lessonsRel}`,
        );
      }
      for (const e of parsed.acute) {
        hints.push(
          `HINT LESSONS ACUTE candidate (Seen ${e.count}× / ${e.days}d): "${e.title}" -> chronic line not reached; maintainer decides`,
        );
      }
    }
    addSection('2. LESSONS.md budget & dual-axis Seen funnel', checks);
  }

  /* ---- 3. Memory document wiring ----------------------------------------- */
  {
    const checks = [];
    const mem = config.memory || {};
    const agentsRel = mem.agents || 'AGENTS.md';
    const claudeRel = mem.claude || 'CLAUDE.md';
    const decisionsRel = mem.decisions || 'docs/DECISIONS.md';
    const lessonsRel = mem.lessons?.path || 'LESSONS.md';

    const agentsAbs = resolveRepoPath(root, agentsRel);
    const claudeAbs = resolveRepoPath(root, claudeRel);
    const decisionsAbs = resolveRepoPath(root, decisionsRel);

    checks.push({ ok: existsSync(agentsAbs), name: `${agentsRel} exists` });
    if (existsSync(agentsAbs)) {
      const agentsTxt = readFileSync(agentsAbs, 'utf8');
      checks.push({
        ok: agentsTxt.includes(lessonsRel) && agentsTxt.includes('retro-digest'),
        name: `${agentsRel} routes to ${lessonsRel} and retro-digest`,
      });
      if (mem.requireDecisions) {
        checks.push({ ok: existsSync(decisionsAbs), name: `${decisionsRel} exists` });
        checks.push({
          ok: agentsTxt.includes(decisionsRel) || agentsTxt.includes('DECISIONS.md'),
          name: `${agentsRel} references ${decisionsRel}`,
        });
      }
    }

    if (mem.requireClaudeWiring !== false) {
      checks.push({ ok: existsSync(claudeAbs), name: `${claudeRel} exists` });
      if (existsSync(claudeAbs)) {
        const claudeTxt = readFileSync(claudeAbs, 'utf8');
        const agentsBase = toPosixPath(agentsRel);
        const lessonsBase = toPosixPath(lessonsRel);
        const importsBoth =
          new RegExp(`^\\s*@${agentsBase.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}\\s*$`, 'm').test(claudeTxt) &&
          new RegExp(`^\\s*@${lessonsBase.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}\\s*$`, 'm').test(claudeTxt);
        checks.push({ ok: importsBoth, name: `${claudeRel} imports @${agentsBase} and @${lessonsBase}` });

        const forbiddenImports = (mem.claudeMustNotImport || []).filter((doc) =>
          new RegExp(`^\\s*@.*${doc.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}\\s*$`, 'm').test(claudeTxt),
        );
        checks.push({
          ok: forbiddenImports.length === 0,
          name: `${claudeRel} protects initial context budget (does not @-import ${mem.claudeMustNotImport?.join(', ') || 'heavy docs'})`,
          extra: forbiddenImports.length ? forbiddenImports : undefined,
        });
      }
    }
    addSection('3. memory document wiring & context budget', checks);
  }

  /* ---- 4. Tracked file hygiene & zero-dependency roots ------------------- */
  {
    const checks = [];
    const hyg = config.hygiene || {};
    const lsRes = spawnSync('git', ['ls-files', '-z'], { cwd: root, encoding: 'utf8' });
    const gitAvailable = lsRes.status === 0 && lsRes.stdout.length > 0;

    if (!gitAvailable) {
      const inTree = spawnSync('git', ['rev-parse', '--is-inside-work-tree'], { cwd: root, encoding: 'utf8' });
      const isTree = inTree.status === 0 && String(inTree.stdout).trim() === 'true';
      if (isTree) {
        const hasHead = spawnSync('git', ['rev-parse', '--verify', '--quiet', 'HEAD'], { cwd: root, encoding: 'utf8' });
        if (hasHead.status === 0) {
          checks.push({ ok: false, name: 'git ls-files lists tracked files', extra: 'git tree has HEAD but empty index' });
        } else {
          hints.push('SKIP tracked-file hygiene guard (fresh git repo with no commits yet)');
        }
      } else {
        hints.push('SKIP tracked-file hygiene guard (not inside a git work tree)');
      }
    } else {
      const tracked = lsRes.stdout.split('\0').filter(Boolean);
      checks.push({ ok: true, name: `git ls-files lists ${tracked.length} tracked file(s)` });

      const forbiddenRules = (hyg.forbiddenTrackedPatterns || []).map((r) => ({
        re: new RegExp(r.regex),
        allow: r.allowRegex ? new RegExp(r.allowRegex) : null,
        tag: r.tag || r.regex,
      }));
      const forbiddenHits = [];
      for (const file of tracked) {
        for (const rule of forbiddenRules) {
          if (rule.re.test(file) && !(rule.allow && rule.allow.test(file))) {
            forbiddenHits.push(`${file} [${rule.tag}]`);
            break;
          }
        }
      }
      checks.push({
        ok: forbiddenHits.length === 0,
        name: `no forbidden/secret tracked files (${tracked.length} scanned)`,
        extra: forbiddenHits.length ? forbiddenHits.slice(0, 8) : undefined,
      });

      const zeroRoots = hyg.zeroDependencyRoots || [];
      if (zeroRoots.length > 0) {
        const depHits = tracked.filter(
          (p) =>
            matchesAnyPath(p, zeroRoots) &&
            (/(?:^|\/)(?:package\.json|package-lock\.json|yarn\.lock|pnpm-lock\.yaml|bun\.lockb?)$/.test(p) ||
              /(?:^|\/)node_modules\//.test(p)),
        );
        checks.push({
          ok: depHits.length === 0,
          name: `zero npm manifests or node_modules in [${zeroRoots.join(', ')}]`,
          extra: depHits.length ? depHits : undefined,
        });
      }
    }

    const reqFiles = hyg.requiredCommunityFiles || [];
    if (reqFiles.length > 0) {
      const missing = reqFiles.filter((rel) => !existsSync(resolveRepoPath(root, rel)));
      checks.push({
        ok: missing.length === 0,
        name: `all ${reqFiles.length} required community/governance files present`,
        extra: missing.length ? missing : undefined,
      });
    }
    addSection('4. repository hygiene & community baseline', checks);
  }

  /* ---- 5. Version & license consistency ---------------------------------- */
  if (config.versionSync?.enabled || config.licenseSync?.enabled) {
    const checks = [];
    if (config.versionSync?.enabled) {
      const srcPath = resolveRepoPath(root, config.versionSync.source?.path || '');
      const srcRx = new RegExp(config.versionSync.source?.regex || '');
      const srcTxt = existsSync(srcPath) ? readFileSync(srcPath, 'utf8') : '';
      const ver = (srcTxt.match(srcRx) || [])[1] || null;
      checks.push({ ok: Boolean(ver), name: `source version resolved (${ver})` });
      if (ver) {
        const minorMatch = ver.match(/^(\d+\.\d+)\.\d+/);
        const minor = minorMatch ? minorMatch[1] : '';
        for (const t of config.versionSync.targets || []) {
          const tPath = resolveRepoPath(root, t.path);
          if (!existsSync(tPath)) {
            checks.push({ ok: false, name: `${t.path} exists for version check` });
            continue;
          }
          const tTxt = readFileSync(tPath, 'utf8');
          const expected = t.matchMinor ? `${minor}.x` : ver;
          const tRe = new RegExp(t.regex, t.flags || '');
          const m = tTxt.match(tRe);
          const hasGroup = Boolean(m && m.length > 1 && m[1] !== undefined);
          const rawGot = m ? (hasGroup ? m[1] : m[0]) : null;
          const got = rawGot ? rawGot.trim() : null;
          let versionOk = false;
          if (got) {
            if (hasGroup) {
              versionOk = got === expected || got === `v${expected}`;
            } else {
              const exactBoundaryRe = new RegExp(`(?<![\\d.A-Za-z_-])v?${escapeRegex(expected)}(?![\\d.A-Za-z_-])`);
              versionOk = exactBoundaryRe.test(got);
            }
          }
          checks.push({
            ok: versionOk,
            name: `${t.path} matches ${expected} (got ${got})`,
          });
        }
      }
    }

    if (config.licenseSync?.enabled) {
      const spdx = config.licenseSync.spdxId;
      const conflictRe = config.licenseSync.conflictRegex ? new RegExp(config.licenseSync.conflictRegex, 'i') : null;
      for (const rel of config.licenseSync.files || []) {
        const abs = resolveRepoPath(root, rel);
        if (!existsSync(abs)) {
          checks.push({ ok: false, name: `${rel} exists for license check` });
          continue;
        }
        const txt = readFileSync(abs, 'utf8');
        const hasId = !spdx || txt.includes(spdx) || (spdx === 'Apache-2.0' && txt.includes('Apache License'));
        const hasConflict = Boolean(conflictRe && conflictRe.test(txt));
        checks.push({
          ok: hasId && !hasConflict,
          name: `${rel} aligns with ${spdx} license`,
        });
      }
    }
    addSection('5. version & license consistency', checks);
  }

  /* ---- 6. PR Not-run disclosure contract --------------------------------- */
  if (config.workflows?.enforcePrNotRun) {
    const checks = [];
    const wf = config.workflows;
    const tplAbs = resolveRepoPath(root, wf.prTemplate || '.github/PULL_REQUEST_TEMPLATE.md');
    const triageAbs = resolveRepoPath(root, wf.prTriageWorkflow || '.github/workflows/pr-triage.yml');
    checks.push({ ok: existsSync(tplAbs), name: `${wf.prTemplate} exists` });
    if (existsSync(tplAbs)) {
      const tpl = readFileSync(tplAbs, 'utf8');
      checks.push({
        ok: /Not\s*run/i.test(tpl),
        name: 'PR template includes explicit "Not run" disclosure field',
      });
    }
    checks.push({ ok: existsSync(triageAbs), name: `${wf.prTriageWorkflow} exists` });
    if (existsSync(triageAbs)) {
      const triage = readFileSync(triageAbs, 'utf8');
      checks.push({
        ok: /Not\\s\*run|Not\s*run/i.test(triage),
        name: 'PR triage workflow checks explicit "Not run" disclosure',
      });
    }
    addSection('6. PR Not-run disclosure contract', checks);
  }

  /* ---- 7. CI <-> Release gate alignment & workflow security -------------- */
  if (config.workflows?.enforceCiReleaseAlignment || config.workflows?.enforceWorkflowSecurity) {
    const checks = [];
    const wf = config.workflows;
    const triageRel = wf.prTriageWorkflow || '.github/workflows/pr-triage.yml';
    const ciRel = wf.ciWorkflow || '.github/workflows/ci.yml';
    const releaseRel = wf.releaseWorkflow || '.github/workflows/release.yml';
    const triageAbs = resolveRepoPath(root, triageRel);
    const ciAbs = resolveRepoPath(root, ciRel);
    const releaseAbs = resolveRepoPath(root, releaseRel);
    const hasTriage = existsSync(triageAbs);
    const hasCi = existsSync(ciAbs);
    const hasRelease = existsSync(releaseAbs);

    if (wf.enforceWorkflowSecurity) {
      const triageYml = hasTriage ? readFileSync(triageAbs, 'utf8') : null;
      const releaseYml = hasRelease ? readFileSync(releaseAbs, 'utf8') : null;
      const secFindings = inspectWorkflowSecurity(triageYml, releaseYml);
      if (secFindings.length === 0) {
        checks.push({
          ok: false,
          name: `workflow security check found at least one target workflow (${triageRel} or ${releaseRel})`,
          extra: 'missing workflow files',
        });
      } else {
        for (const f of secFindings) {
          checks.push(f);
        }
      }
    }

    if (wf.enforceCiReleaseAlignment) {
      checks.push({ ok: hasCi, name: `${ciRel} exists for CI/Release gate alignment` });
      checks.push({ ok: hasRelease, name: `${releaseRel} exists for CI/Release gate alignment` });
      if (hasCi && hasRelease) {
        const ciYml = readFileSync(ciAbs, 'utf8');
        const relYml = readFileSync(releaseAbs, 'utf8');
        const jobsIdx = ciYml.search(/^jobs:\s*$/m);
        const jobsBody = jobsIdx >= 0 ? ciYml.slice(jobsIdx) : '';
        const ciJobNames = [...jobsBody.matchAll(/^ {4}name:\s*(.+)$/gm)].map((m) => m[1].trim().replace(/^['"]|['"]$/g, ''));
        checks.push({
          ok: ciJobNames.length >= 1,
          name: `ci.yml exposes ${ciJobNames.length} named CI job(s)`,
          extra: ciJobNames,
        });
        checks.push({
          ok: /\bchecks:\s*read\b/.test(relYml) && relYml.includes('checks.listForRef'),
          name: 'release.yml requests checks: read and queries checks.listForRef',
        });
        const missingInRelease = ciJobNames.filter((name) => !relYml.includes(name));
        checks.push({
          ok: missingInRelease.length === 0,
          name: 'release.yml CI gate checks every named job in ci.yml',
          extra: missingInRelease.length ? missingInRelease : undefined,
        });
      }
    }
    addSection('7. CI/Release gate alignment & workflow security', checks);
  }

  let passed = 0;
  let failed = 0;
  for (const s of sections) {
    for (const c of s.checks) {
      if (c.ok) passed++;
      else failed++;
    }
  }
  return { ok: failed === 0, passed, failed, sections, hints };
}

function main() {
  const argv = process.argv.slice(2);
  if (hasCliFlag(argv, '-h') || hasCliFlag(argv, '--help')) {
    console.log([
      'Usage: node gov-ratchet.mjs [options]',
      '  --repo <dir>     Target repository root (default: cwd)',
      '  --config <path>  Path to .governance.json',
      '  --json           Emit JSON summary',
    ].join('\n'));
    process.exit(0);
  }

  const repoRoot = resolve(getCliArg(argv, '--repo') || process.cwd());
  const { config } = loadGovernanceConfig(repoRoot, getCliArg(argv, '--config'), { allowMissing: false });
  const res = runGovRatchet(repoRoot, config);

  if (hasCliFlag(argv, '--json')) {
    console.log(JSON.stringify(res, null, 2));
    process.exit(res.ok ? 0 : 1);
  }

  for (const sec of res.sections) {
    console.log(`${sec.title}:`);
    for (const c of sec.checks) {
      console.log(`  ${c.ok ? 'PASS' : 'FAIL'} ${c.name}${c.extra !== undefined ? ` :: ${typeof c.extra === 'string' ? c.extra : JSON.stringify(c.extra)}` : ''}`);
    }
  }
  for (const h of res.hints) console.log(`  ${h}`);
  console.log(`\n${res.passed} passed, ${res.failed} failed`);
  process.exit(res.ok ? 0 : 1);
}

if (isMainModule(import.meta.url)) {
  main();
}
