#!/usr/bin/env node
// Copyright 2026 Acfufu
// SPDX-License-Identifier: Apache-2.0
// Source: https://github.com/Acfufu/repo-governance-kit
//
// retro-digest.mjs — Zero-dependency, strictly read-only retrospective signal collector.
// Scans git commit history and LESSONS.md (driven by .governance.json) to surface:
//   1. Same-scope rework clusters (`fix(scope)` shortly following `feat/fix/perf(scope)`)
//   2. Multi-fix source file hotspots (excluding generated paths & markdown docs)
//   3. Verification / "Not run" disclosure audit on source-changing commits
//   4. LESSONS.md headroom and dual-axis Seen promotion queue (chronic vs acute vs watchlist)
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
} from './config.mjs';

// Accepts both Unicode `×` (preferred) and ASCII `x` so keyboard differences never mask entries.
export const SEEN_DUAL_AXIS_RE = /^\s*-\s*Seen\s+(\d+)[×x]\s*\/\s*(\d+)d\s*\(([^)]+)\)/i;
export const LESSON_TITLE_RE = /^\s*\d+\.\s+\*\*(.+?)\*\*/;

function runGit(repoRoot, gitArgs) {
  return spawnSync('git', gitArgs, {
    cwd: repoRoot,
    encoding: 'utf8',
    maxBuffer: 16 * 1024 * 1024,
  });
}

function isValidRev(repoRoot, ref) {
  const r = runGit(repoRoot, ['rev-parse', '--verify', '--quiet', `${ref}^{commit}`]);
  return r.status === 0;
}

/** Parse Conventional Commits plus project-specific release commit patterns. */
export function parseCommitSubject(subject, releaseCommitRegex = null) {
  if (releaseCommitRegex) {
    const relRe = releaseCommitRegex instanceof RegExp ? releaseCommitRegex : new RegExp(releaseCommitRegex);
    if (relRe.test(subject)) return { type: 'release', scope: 'release' };
  }
  const m = subject.match(/^([a-z]+)(?:\(([^)]+)\))?:\s*(.+)$/i);
  if (!m) return { type: 'other', scope: '' };
  return { type: m[1].toLowerCase(), scope: (m[2] || '').toLowerCase() };
}

/** Resolve git log window: explicit `--since`/`--days`, else since last LESSONS update, else 14d. */
export function resolveRetroWindow(repoRoot, config, { sinceArg = null, daysArg = null } = {}) {
  if (sinceArg) {
    if (isValidRev(repoRoot, sinceArg)) {
      return { label: `range ${sinceArg}..HEAD`, gitRangeArgs: [`${sinceArg}..HEAD`] };
    }
    return { label: `since ${sinceArg}`, gitRangeArgs: [`--since=${sinceArg}`] };
  }
  if (Number.isFinite(daysArg) && daysArg > 0) {
    return { label: `last ${daysArg} days`, gitRangeArgs: [`--since=${daysArg} days ago`] };
  }

  const lessonsRel = config.memory?.lessons?.path || 'LESSONS.md';
  const lastLesson = runGit(repoRoot, ['log', '-n', '1', '--format=%H', '--', lessonsRel]);
  const lastSha = lastLesson.status === 0 ? lastLesson.stdout.trim() : '';
  if (lastSha) {
    const cnt = runGit(repoRoot, ['rev-list', '--count', `${lastSha}..HEAD`]);
    const newer = cnt.status === 0 ? Number.parseInt(cnt.stdout.trim(), 10) : 0;
    if (newer > 0) {
      return {
        label: `since last ${lessonsRel} update (${lastSha.slice(0, 7)}..HEAD)`,
        gitRangeArgs: [`${lastSha}..HEAD`],
      };
    }
  }
  return {
    label: `last 14 days (fallback: no newer commits since ${lessonsRel})`,
    gitRangeArgs: ['--since=14 days ago'],
  };
}

/** Load parsed commits from git log (returns [] cleanly for unborn repositories). */
export function loadGitCommits(repoRoot, rangeArgs, { limit = 120, releaseCommitRegex = null } = {}) {
  const headCheck = runGit(repoRoot, ['rev-parse', '--verify', '--quiet', 'HEAD']);
  if (headCheck.status !== 0) return [];

  const REC = '\x1e';
  const SEP = '\x1f';
  const res = runGit(repoRoot, [
    '-c',
    'core.quotepath=false',
    'log',
    '-n',
    String(Math.max(1, limit)),
    ...rangeArgs,
    `--format=${REC}%H${SEP}%h${SEP}%ad${SEP}%at${SEP}%s${SEP}%b${SEP}`,
    '--date=short',
    '--name-only',
  ]);
  if (res.status !== 0) {
    throw new Error(`git log failed: ${(res.stderr || '').trim()}`);
  }

  const commits = [];
  for (const rec of res.stdout.split(REC)) {
    if (!rec.trim()) continue;
    const parts = rec.split(SEP);
    if (parts.length < 7) continue;
    const [fullSha, sha, date, tsStr, subject, body, filesBlock] = parts;
    const files = filesBlock
      .split(/\r?\n/)
      .map((l) => l.trim())
      .filter(Boolean);
    const { type, scope } = parseCommitSubject(subject.trim(), releaseCommitRegex);
    commits.push({
      fullSha: fullSha.trim(),
      sha: sha.trim(),
      date: date.trim(),
      ts: Number.parseInt(tsStr.trim(), 10) || 0,
      subject: subject.trim(),
      body: body.trim(),
      type,
      scope,
      files,
    });
  }
  return commits;
}

/** Validate dual-axis `Seen N× / Dd (dates)` invariants. */
export function isValidSeenEntry(e) {
  return (
    Number.isInteger(e.count) &&
    e.count >= 1 &&
    Number.isInteger(e.days) &&
    e.days >= 1 &&
    e.days <= e.count &&
    e.days === e.dates.length
  );
}

/** Classify a lesson into `chronic` (must promote), `acute` (maintainer decides), `watch`, or `idle`. */
export function classifyLesson(entry, { chronicDays = 3, acuteHits = 3 } = {}) {
  if (entry.days >= chronicDays) return 'chronic';
  if (entry.count >= acuteHits) return 'acute';
  if (entry.days === Math.max(1, chronicDays - 1)) return 'watch';
  return 'idle';
}

/** Parse Active Lessons section from markdown string. */
export function parseActiveLessonsText(raw, thresholds = {}) {
  const maxLines = thresholds.maxLines ?? 150;
  const warnLines = thresholds.warnLines ?? 135;
  const chronicDays = thresholds.chronicDays ?? 3;
  const acuteHits = thresholds.acuteHits ?? 3;

  const lines = raw.split(/\r?\n/).length - (raw.endsWith('\n') ? 1 : 0);
  const activeIdx = raw.search(/^##\s+Active Lessons\b/m);
  const hasSection = activeIdx >= 0;
  const activeSec = hasSection ? raw.slice(activeIdx).replace(/<!--[\s\S]*?-->/g, '') : '';

  const entries = [];
  const lessons = [];
  const orphanSeenEntries = [];
  let currentLesson = null;
  for (const line of activeSec.split(/\r?\n/)) {
    const tm = line.match(LESSON_TITLE_RE);
    if (tm) {
      currentLesson = { title: tm[1].trim(), seenEntries: [] };
      lessons.push(currentLesson);
      continue;
    }
    const sm = line.match(SEEN_DUAL_AXIS_RE);
    if (sm) {
      const dates = [...new Set(sm[3].match(/\d{4}-\d{2}-\d{2}/g) || [])];
      const entry = {
        title: currentLesson?.title || '(untitled lesson)',
        count: Number.parseInt(sm[1], 10),
        days: Number.parseInt(sm[2], 10),
        dates,
      };
      entries.push(entry);
      if (currentLesson) currentLesson.seenEntries.push(entry);
      else orphanSeenEntries.push(entry);
    }
  }

  const titleCount = lessons.length;
  const missingSeenLessons = lessons.filter((l) => l.seenEntries.length === 0).map((l) => l.title);
  const duplicateSeenLessons = lessons
    .filter((l) => l.seenEntries.length > 1)
    .map((l) => ({ title: l.title, count: l.seenEntries.length }));
  const malformed = entries.filter((e) => !isValidSeenEntry(e));
  return {
    exists: true,
    hasSection,
    lines,
    maxLines,
    warnLines,
    nearCap: lines >= warnLines && lines <= maxLines,
    overCap: lines > maxLines,
    entries,
    titleCount,
    missingSeen: missingSeenLessons.length,
    missingSeenLessons,
    duplicateSeenLessons,
    orphanSeenCount: orphanSeenEntries.length,
    malformed,
    chronic: entries.filter((e) => classifyLesson(e, { chronicDays, acuteHits }) === 'chronic'),
    acute: entries.filter((e) => classifyLesson(e, { chronicDays, acuteHits }) === 'acute'),
    watchlist: entries.filter((e) => classifyLesson(e, { chronicDays, acuteHits }) === 'watch'),
  };
}

/** Read and analyze LESSONS.md from `repoRoot`. */
export function analyzeLessonsFile(repoRoot, config) {
  const lessonsCfg = config.memory?.lessons || {};
  const relPath = lessonsCfg.path || 'LESSONS.md';
  const absPath = resolveRepoPath(repoRoot, relPath);
  if (!existsSync(absPath)) {
    return {
      exists: false,
      path: relPath,
      hasSection: false,
      lines: 0,
      maxLines: lessonsCfg.maxLines ?? 150,
      warnLines: lessonsCfg.warnLines ?? 135,
      nearCap: false,
      overCap: false,
      entries: [],
      titleCount: 0,
      missingSeen: 0,
      missingSeenLessons: [],
      duplicateSeenLessons: [],
      orphanSeenCount: 0,
      malformed: [],
      chronic: [],
      acute: [],
      watchlist: [],
    };
  }
  const raw = readFileSync(absPath, 'utf8');
  return { path: relPath, ...parseActiveLessonsText(raw, lessonsCfg) };
}

/** Analyze git commits for rework clusters, fix hotspots, and verification/Not-run coverage. */
export function analyzeCommitHistory(commits, config) {
  const byType = {};
  const dates = new Set();
  for (const c of commits) {
    byType[c.type] = (byType[c.type] || 0) + 1;
    if (c.date) dates.add(c.date);
  }

  const windowHours = config.retro?.reworkWindowHours ?? 72;
  const generatedPaths = config.project?.generatedPaths || [];
  const auditRoots = config.retro?.requireNotRunForRoots ?? config.project?.sourceRoots ?? [];
  const auditVerification = config.retro?.auditVerification !== false;
  const verifyRe = new RegExp(config.retro?.verifySignalRegex || 'ran:|verified|passed|test', 'i');
  const notRunRe = new RegExp(config.retro?.notRunSignalRegex || '\\bnot\\s*run\\b', 'i');

  const chrono = [...commits].reverse();
  const reworkPairs = [];
  const lastByScope = new Map();
  for (const c of chrono) {
    if (!c.scope) continue;
    const prev = lastByScope.get(c.scope);
    if (
      c.type === 'fix' &&
      prev &&
      ['feat', 'fix', 'perf'].includes(prev.type) &&
      c.ts - prev.ts <= windowHours * 3600
    ) {
      reworkPairs.push({
        scope: c.scope,
        prior: { sha: prev.sha, date: prev.date, subject: prev.subject },
        fix: { sha: c.sha, date: c.date, subject: c.subject },
        hoursApart: Math.max(0, Math.round(((c.ts - prev.ts) / 3600) * 10) / 10),
      });
    }
    if (['feat', 'fix', 'perf'].includes(c.type)) {
      lastByScope.set(c.scope, c);
    }
  }

  const fixFileMap = new Map();
  for (const c of commits) {
    if (c.type !== 'fix') continue;
    for (const f of c.files) {
      if (f.endsWith('.md') || matchesAnyPath(f, generatedPaths)) continue;
      if (!fixFileMap.has(f)) fixFileMap.set(f, []);
      fixFileMap.get(f).push(c.sha);
    }
  }
  const fixHotspots = [...fixFileMap.entries()]
    .filter(([, shas]) => shas.length >= 2)
    .sort((a, b) => b[1].length - a[1].length)
    .map(([file, shas]) => ({ file, count: shas.length, shas }));

  const missingVerification = [];
  const missingNotRun = [];
  if (auditVerification && auditRoots.length > 0) {
    for (const c of commits) {
      const codeFiles = c.files.filter(
        (f) => !f.endsWith('.md') && !matchesAnyPath(f, generatedPaths) && matchesAnyPath(f, auditRoots),
      );
      if (codeFiles.length === 0) continue;
      const text = `${c.subject}\n${c.body}`;
      const hasNotRun = notRunRe.test(text);
      const hasAnyVerify = hasNotRun || verifyRe.test(text);
      if (!hasAnyVerify) {
        missingVerification.push({ sha: c.sha, date: c.date, subject: c.subject, files: codeFiles.length });
      } else if (!hasNotRun) {
        missingNotRun.push({ sha: c.sha, date: c.date, subject: c.subject, files: codeFiles.length });
      }
    }
  }

  return {
    totalCommits: commits.length,
    activeDays: dates.size,
    byType,
    reworkWindowHours: windowHours,
    reworkPairs,
    fixHotspots,
    missingVerification,
    missingNotRun,
  };
}

/** Run full retrospective digest for `repoRoot`. */
export function runRetroDigest({ repoRoot, configPath = null, since = null, days = null, limit = 120 } = {}) {
  const root = resolve(repoRoot || process.cwd());
  const { config } = loadGovernanceConfig(root, configPath, { allowMissing: true });
  const win = resolveRetroWindow(root, config, { sinceArg: since, daysArg: days });
  const commits = loadGitCommits(root, win.gitRangeArgs, {
    limit,
    releaseCommitRegex: config.project?.releaseCommitRegex || null,
  });
  const history = analyzeCommitHistory(commits, config);
  const lessons = analyzeLessonsFile(root, config);
  return {
    project: config.project?.name || 'project',
    window: win.label,
    history,
    lessons,
  };
}

/** Format digest report as Markdown. */
export function formatRetroMarkdown(report) {
  const { project, window: winLabel, history, lessons } = report;
  const out = [];
  out.push(`# ${project} Retro Digest (${winLabel})\n`);
  const typesStr = Object.entries(history.byType)
    .sort((a, b) => b[1] - a[1])
    .map(([k, v]) => `${k}:${v}`)
    .join(', ');
  out.push(`- Commits: **${history.totalCommits}** across **${history.activeDays}** day(s)${typesStr ? ` (${typesStr})` : ''}`);
  out.push(
    `- ${lessons.path || 'LESSONS.md'}: **${lessons.lines} / ${lessons.maxLines} lines**, **${lessons.entries.length}** active lesson(s) ` +
      `(chronic promote-ready: ${lessons.chronic.length}, acute candidates: ${lessons.acute.length}, watchlist: ${lessons.watchlist.length})\n`,
  );

  out.push(`## 1. Same-Scope Rework Candidates (<=${history.reworkWindowHours}h)\n`);
  if (history.reworkPairs.length === 0) {
    out.push('- None detected in this window.\n');
  } else {
    for (const p of history.reworkPairs) {
      out.push(`- **[${p.scope}]** (+${p.hoursApart}h) \`${p.prior.sha}\` ${p.prior.subject}`);
      out.push(`  ↳ \`${p.fix.sha}\` (${p.fix.date}) ${p.fix.subject}`);
    }
    out.push('');
  }

  out.push('## 2. Multi-Fix File Hotspots\n');
  if (history.fixHotspots.length === 0) {
    out.push('- None detected in this window.\n');
  } else {
    for (const h of history.fixHotspots.slice(0, 12)) {
      out.push(`- \`${h.file}\`: ${h.count} fix commits (${h.shas.join(', ')})`);
    }
    out.push('');
  }

  out.push('## 3. Verification / "Not run" Disclosure Audit\n');
  out.push(`- Missing **any** verification note in commit body: **${history.missingVerification.length}**`);
  for (const m of history.missingVerification.slice(0, 10)) {
    out.push(`  - \`${m.sha}\` (${m.date}, ${m.files} files) ${m.subject}`);
  }
  if (history.missingVerification.length > 10) {
    out.push(`  - ... and ${history.missingVerification.length - 10} more`);
  }
  out.push(`- Has test mention but missing explicit **Not run** line: **${history.missingNotRun.length}**`);
  for (const m of history.missingNotRun.slice(0, 10)) {
    out.push(`  - \`${m.sha}\` (${m.date}, ${m.files} files) ${m.subject}`);
  }
  if (history.missingNotRun.length > 10) {
    out.push(`  - ... and ${history.missingNotRun.length - 10} more`);
  }
  out.push('');

  out.push(`## 4. ${lessons.path || 'LESSONS.md'} Promotion Queue\n`);
  if (!lessons.exists) {
    out.push(`- \`${lessons.path || 'LESSONS.md'}\` not found yet.`);
  } else {
    if (lessons.missingSeen > 0) {
      out.push(
        `- **${lessons.missingSeen} active lesson(s) have no parseable \`Seen N× / Dd (dates)\` line** ` +
          `(${lessons.entries.length} parsed / ${lessons.titleCount} titled) — the dual-axis format is required.`,
      );
    }
    if ((lessons.duplicateSeenLessons || []).length > 0) {
      out.push('- **DUPLICATE `Seen N× / Dd` lines inside one lesson** (each active lesson must have exactly one):');
      for (const d of lessons.duplicateSeenLessons) {
        out.push(`  - ${d.title} (${d.count} Seen lines)`);
      }
    }
    if (lessons.malformed.length > 0) {
      out.push('- **MALFORMED `Seen N× / Dd` metadata** (D must equal the date list and stay <= N):');
      for (const e of lessons.malformed) {
        out.push(`  - ${e.title} — Seen ${e.count}× / ${e.days}d (${e.dates.join(', ')})`);
      }
    }
    if (lessons.chronic.length === 0) {
      out.push('- Chronic promote-ready: none.');
    } else {
      out.push('- **PROMOTE NOW (chronic)** — move to `AGENTS.md` or automated ratchet tests and remove from `LESSONS.md`:');
      for (const e of lessons.chronic) {
        out.push(`  - **${e.title}** — Seen ${e.count}× / ${e.days}d (${e.dates.join(', ')})`);
      }
    }
    if (lessons.acute.length > 0) {
      out.push('- Acute candidates (high hit count, fewer distinct days — maintainer decides):');
      for (const e of lessons.acute) {
        out.push(`  - ${e.title} — Seen ${e.count}× / ${e.days}d (${e.dates.join(', ')})`);
      }
    }
    if (lessons.watchlist.length > 0) {
      out.push('- Watchlist (one more distinct day crosses the chronic line):');
      for (const e of lessons.watchlist) {
        out.push(`  - ${e.title} — Seen ${e.count}× / ${e.days}d (${e.dates.join(', ')})`);
      }
    }
  }

  out.push('\n---');
  out.push(
    'Retro checklist: (1) review rework pairs & add/increment LESSONS.md entries (`Seen N× / Dd`, N=hits, D=distinct days); ' +
      '(2) promote chronic items and judge acute candidates; (3) stay within LESSONS.md line budget.',
  );
  return out.join('\n');
}

function main() {
  const argv = process.argv.slice(2);
  if (hasCliFlag(argv, '-h') || hasCliFlag(argv, '--help')) {
    console.log([
      'Usage: node retro-digest.mjs [options]',
      '  --repo <dir>        Target repository root (default: cwd)',
      '  --config <path>     Path to .governance.json',
      '  --since <ref|date>  Inspect commits after git ref or date',
      '  --days <N>          Inspect commits from the last N days',
      '  --limit <N>         Maximum commits to inspect (default: 120)',
      '  --json              Emit structured JSON',
    ].join('\n'));
    process.exit(0);
  }

  const daysRaw = getCliArg(argv, '--days');
  const limitRaw = getCliArg(argv, '--limit');
  const report = runRetroDigest({
    repoRoot: getCliArg(argv, '--repo') || process.cwd(),
    configPath: getCliArg(argv, '--config'),
    since: getCliArg(argv, '--since'),
    days: daysRaw ? Number.parseInt(daysRaw, 10) : null,
    limit: limitRaw ? Number.parseInt(limitRaw, 10) : 120,
  });

  if (hasCliFlag(argv, '--json')) {
    console.log(JSON.stringify(report, null, 2));
  } else {
    console.log(formatRetroMarkdown(report));
  }
}

if (isMainModule(import.meta.url)) {
  main();
}
