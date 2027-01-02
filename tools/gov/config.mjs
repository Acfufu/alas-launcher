// Copyright 2026 Acfufu
// SPDX-License-Identifier: Apache-2.0
// Source: https://github.com/Acfufu/repo-governance-kit
//
// config.mjs — Configuration loader, defaults, and path-rule helpers for repo-governance-kit.
// Zero external dependencies; Node.js >= 20 standard library only.
import { existsSync, readFileSync, realpathSync } from 'node:fs';
import { isAbsolute, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

export const DEFAULT_CONFIG = {
  schemaVersion: 1,
  profile: 'standard',
  lang: 'en',
  project: {
    name: 'project',
    sourceRoots: ['src/'],
    generatedPaths: [],
    uiPaths: [],
    releaseCommitRegex: '^(?:chore\\(release\\):\\s*v|release\\s+v)(\\d+\\.\\d+\\.\\d+)',
  },
  memory: {
    agents: 'AGENTS.md',
    claude: 'CLAUDE.md',
    decisions: 'docs/DECISIONS.md',
    facts: 'docs/FACTS.md',
    handoff: 'HANDOFF.md',
    requireDecisions: true,
    requireClaudeWiring: true,
    claudeMustNotImport: ['DECISIONS.md', 'FACTS.md'],
    lessons: {
      path: 'LESSONS.md',
      maxLines: 150,
      warnLines: 135,
      chronicDays: 3,
      acuteHits: 3,
    },
  },
  retro: {
    reworkWindowHours: 72,
    requireNotRunForRoots: ['src/'],
    auditVerification: true,
    verifySignalRegex:
      '\\b(?:check|tests?|suites?|asserts?|pytest|cargo\\s+test|go\\s+test|swift\\s+test|red\\s*check|break\\s*check|ran:|verified|passed)\\b|离线|活体',
    notRunSignalRegex: '\\bnot\\s*run\\b|未验证|未运行',
  },
  hygiene: {
    forbiddenTrackedPatterns: [
      { regex: '(?:^|/)\\.env(?:\\..+)?$', tag: 'secret-env' },
      { regex: '(?:^|/)[^/]+\\.(?:key|pem|p12|sqlite|sqlite-wal|sqlite-shm|log)$', tag: 'sensitive-local-artifact' },
    ],
    zeroDependencyRoots: [],
    requiredCommunityFiles: [],
  },
  versionSync: {
    enabled: false,
    source: { path: '', regex: '' },
    targets: [],
  },
  licenseSync: {
    enabled: false,
    spdxId: 'Apache-2.0',
    conflictRegex: '',
    files: ['LICENSE', 'README.md'],
  },
  workflows: {
    enforcePrNotRun: false,
    enforceCiReleaseAlignment: false,
    enforceWorkflowSecurity: false,
    prTemplate: '.github/PULL_REQUEST_TEMPLATE.md',
    prTriageWorkflow: '.github/workflows/pr-triage.yml',
    ciWorkflow: '.github/workflows/ci.yml',
    releaseWorkflow: '.github/workflows/release.yml',
  },
  runner: {
    toolsDir: 'tools/gov',
    testDir: 'tests',
    testFileSuffix: '-test.mjs',
    fastCmd: 'node tools/gov/check-runner.mjs --fast',
    syntax: {
      jsRoots: [],
      shellScripts: [],
      bashScripts: [],
      powershellScripts: [],
      pythonRoots: [],
    },
    suites: [],
  },
};

function isPlainObject(val) {
  return Boolean(val) && typeof val === 'object' && !Array.isArray(val);
}

/** Recursively merge plain objects; arrays and primitives in `override` replace `base`. */
export function deepMerge(base, override) {
  if (!isPlainObject(override)) return override === undefined ? base : override;
  const out = { ...base };
  for (const [k, v] of Object.entries(override)) {
    if (v === undefined) continue;
    out[k] = isPlainObject(v) && isPlainObject(base[k]) ? deepMerge(base[k], v) : v;
  }
  return out;
}

/** Normalize path separators to POSIX forward slashes for cross-platform matching. */
export function toPosixPath(p) {
  return String(p || '').replace(/\\/g, '/').replace(/^\.\//, '');
}

/** Escape regex metacharacters except glob tokens handled separately. */
function escapeRegex(str) {
  return str.replace(/[.+^${}()|[\]\\]/g, '\\$&');
}

/**
 * Compile a path rule (`dir/`, `dir/**`, `*.ext`, `foo/*.js`, or exact file)
 * into a predicate `(relPath) => boolean`.
 */
export function compilePathRule(pattern) {
  let norm = toPosixPath(pattern);
  if (!norm) return () => false;

  const hasGlob = norm.includes('*') || norm.includes('?');
  const trailingSlash = norm.endsWith('/');
  if (trailingSlash) {
    if (!hasGlob) {
      return (rel) => toPosixPath(rel).startsWith(norm);
    }
    norm = `${norm}**`;
  } else if (norm.endsWith('/**')) {
    const dir = norm.slice(0, -3);
    if (!dir.includes('*') && !dir.includes('?')) {
      return (rel) => {
        const r = toPosixPath(rel);
        return r === dir || r.startsWith(`${dir}/`);
      };
    }
  } else if (!hasGlob) {
    return (rel) => toPosixPath(rel) === norm;
  }

  let rx = '^';
  for (let i = 0; i < norm.length; i++) {
    if (norm[i] === '*' && norm[i + 1] === '*') {
      if (norm[i + 2] === '/') {
        rx += '(?:.*/)?';
        i += 2;
      } else if (!trailingSlash && i > 0 && norm[i - 1] === '/' && i + 2 === norm.length) {
        rx = `${rx.slice(0, -1)}(?:/.*)?`;
        i += 1;
      } else {
        rx += '.*';
        i += 1;
      }
    } else if (norm[i] === '*') {
      rx += '[^/]*';
    } else if (norm[i] === '?') {
      rx += '[^/]';
    } else {
      rx += escapeRegex(norm[i]);
    }
  }
  rx += '$';
  const re = new RegExp(rx);
  return (rel) => re.test(toPosixPath(rel));
}

/** Return true when `relPath` matches any pattern in `patterns`. */
export function matchesAnyPath(relPath, patterns = []) {
  for (const pat of patterns) {
    if (compilePathRule(pat)(relPath)) return true;
  }
  return false;
}

/** Resolve a repository-relative or absolute path against `repoRoot`. */
export function resolveRepoPath(repoRoot, maybeRel) {
  if (!maybeRel) return repoRoot;
  return isAbsolute(maybeRel) ? resolve(maybeRel) : resolve(repoRoot, maybeRel);
}

/** Load and validate `.governance.json` (falling back to defaults if absent when `allowMissing`). */
export function loadGovernanceConfig(repoRoot, configPathOpt = null, { allowMissing = false } = {}) {
  const cfgPath = configPathOpt
    ? resolveRepoPath(repoRoot, configPathOpt)
    : join(repoRoot, '.governance.json');

  if (!existsSync(cfgPath)) {
    if (allowMissing) {
      return { config: deepMerge(DEFAULT_CONFIG, {}), configPath: cfgPath, exists: false };
    }
    throw new Error(`Governance config not found: ${cfgPath}`);
  }

  let parsed;
  try {
    parsed = JSON.parse(readFileSync(cfgPath, 'utf8'));
  } catch (err) {
    throw new Error(`Invalid JSON in ${cfgPath}: ${err.message}`);
  }
  if (!isPlainObject(parsed)) {
    throw new Error(`Expected JSON object in ${cfgPath}`);
  }
  if (parsed.schemaVersion !== undefined && parsed.schemaVersion !== 1) {
    throw new Error(`Unsupported schemaVersion ${parsed.schemaVersion} in ${cfgPath} (expected 1)`);
  }

  return {
    config: deepMerge(DEFAULT_CONFIG, parsed),
    configPath: cfgPath,
    exists: true,
  };
}

/** Extract `--flag value` or `--flag=value` from argv. */
export function getCliArg(argv, flag) {
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === flag && i + 1 < argv.length) return argv[i + 1];
    if (argv[i].startsWith(`${flag}=`)) return argv[i].slice(flag.length + 1);
  }
  return null;
}

/** Check whether `--flag` is present in argv. */
export function hasCliFlag(argv, flag) {
  return argv.includes(flag);
}

/** Return true when `metaUrl` is the executed CLI entrypoint (resolving symlinks). */
export function isMainModule(metaUrl, argv1 = process.argv[1]) {
  if (!argv1) return false;
  const modPath = fileURLToPath(metaUrl);
  const entryPath = resolve(argv1);
  if (entryPath === modPath) return true;
  try {
    return realpathSync(entryPath) === realpathSync(modPath);
  } catch {
    return false;
  }
}
