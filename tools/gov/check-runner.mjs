#!/usr/bin/env node
// Copyright 2026 Acfufu
// SPDX-License-Identifier: Apache-2.0
// Source: https://github.com/Acfufu/repo-governance-kit
//
// check-runner.mjs — Unified zero-dependency offline verification orchestrator.
// Enforces a single suite manifest, orphan test file detection, multi-language
// syntax pre-checks, `--fast` sub-second gating, and OS-aware `--ci` filtering.
import { spawnSync } from 'node:child_process';
import { existsSync, readdirSync } from 'node:fs';
import { dirname, join, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { getCliArg, hasCliFlag, loadGovernanceConfig, resolveRepoPath } from './config.mjs';

const IS_GHA = process.env.GITHUB_ACTIONS === 'true';

function groupStart(title) {
  if (IS_GHA) console.log(`::group::${title}`);
  else console.log(`\n=== ${title} ===`);
}

function groupEnd() {
  if (IS_GHA) console.log('::endgroup::');
}

function walkByExt(dir, exts, out = []) {
  if (!existsSync(dir)) return out;
  for (const ent of readdirSync(dir, { withFileTypes: true })) {
    if (ent.name === 'node_modules' || ent.name === 'evidence' || ent.name.startsWith('.')) continue;
    const full = join(dir, ent.name);
    if (ent.isDirectory()) walkByExt(full, exts, out);
    else if (ent.isFile() && exts.some((ext) => ent.name.endsWith(ext))) out.push(full);
  }
  return out;
}

/** Verify every test file matching `testFileSuffix` in `testDir` is registered in `suites`. */
export function checkManifestOrphans(repoRoot, testDir, testFileSuffix, suites) {
  const t0 = Date.now();
  const absTestDir = resolveRepoPath(repoRoot, testDir);
  const onDisk = existsSync(absTestDir)
    ? readdirSync(absTestDir)
        .filter((f) => f.endsWith(testFileSuffix))
        .sort()
    : [];

  const fileBacked = suites.filter((s) => s.file);
  const listedSet = new Set(fileBacked.map((s) => s.file));
  const idSet = new Set(suites.map((s) => s.id));

  const orphans = onDisk.filter((f) => !listedSet.has(f));
  const missing = fileBacked.map((s) => s.file).filter((f) => !existsSync(join(absTestDir, f)));
  const dupIds = idSet.size !== suites.length;
  const dupFiles = listedSet.size !== fileBacked.length;

  const ok = orphans.length === 0 && missing.length === 0 && !dupIds && !dupFiles;
  groupStart('Offline suite manifest integrity');
  if (ok) {
    console.log(`  PASS all ${onDisk.length} *${testFileSuffix} file(s) are registered in SUITES`);
  } else {
    if (orphans.length) console.error(`  FAIL unregistered orphan test file(s): ${orphans.join(', ')}`);
    if (missing.length) console.error(`  FAIL missing suite file(s): ${missing.join(', ')}`);
    if (dupIds) console.error('  FAIL duplicate suite id in SUITES');
    if (dupFiles) console.error('  FAIL duplicate suite file in SUITES');
  }
  groupEnd();
  return { id: 'manifest-integrity', ok, ms: Date.now() - t0 };
}

function checkJsSyntax(repoRoot, roots) {
  const t0 = Date.now();
  const files = [...new Set(roots.flatMap((r) => walkByExt(resolveRepoPath(repoRoot, r), ['.js', '.mjs'])))].sort();
  if (files.length === 0) return null;

  groupStart(`JS syntax check (${files.length} files)`);
  let bad = 0;
  for (const f of files) {
    const res = spawnSync(process.execPath, ['--check', f], { cwd: repoRoot, encoding: 'utf8' });
    if (res.status !== 0) {
      bad++;
      console.error(`  FAIL ${relative(repoRoot, f)}`);
      if (res.stderr) console.error(res.stderr.trim());
    }
  }
  if (bad === 0) console.log(`  PASS node --check ok for all ${files.length} JS/MJS file(s)`);
  groupEnd();
  return { id: 'js-syntax', ok: bad === 0, ms: Date.now() - t0 };
}

function checkShellGroup(repoRoot, id, title, shellBin, scripts, requiredOnPlatform = null) {
  const rels = scripts.filter((p) => existsSync(resolveRepoPath(repoRoot, p)));
  if (rels.length === 0) return null;
  const t0 = Date.now();
  groupStart(title);
  let bad = 0;
  const probe = spawnSync(shellBin, ['--version'], { encoding: 'utf8' });
  const shOk = probe.status === 0 || shellBin === 'sh';
  if (shOk) {
    for (const rel of rels) {
      const res = spawnSync(shellBin, ['-n', resolveRepoPath(repoRoot, rel)], { cwd: repoRoot, encoding: 'utf8' });
      if (res.status !== 0) {
        bad++;
        console.error(`  FAIL ${shellBin} -n ${rel}`);
        if (res.stderr) console.error(res.stderr.trim());
      } else {
        console.log(`  PASS ${shellBin} -n ok (${rel})`);
      }
    }
  } else if (requiredOnPlatform && process.platform === requiredOnPlatform) {
    bad++;
    console.error(`  FAIL ${shellBin} not found on ${requiredOnPlatform}`);
  } else {
    console.log(`  SKIP ${shellBin} -n (${shellBin} not installed on this runner)`);
  }
  groupEnd();
  return { id, ok: bad === 0, ms: Date.now() - t0 };
}

function checkPowerShellSyntax(repoRoot, scripts) {
  const rels = scripts.filter((p) => existsSync(resolveRepoPath(repoRoot, p)));
  if (rels.length === 0) return null;
  const t0 = Date.now();
  groupStart('PowerShell script syntax check');
  let bad = 0;
  const pwsh = ['pwsh', 'powershell'].find((cmd) => {
    const r = spawnSync(cmd, ['-NoProfile', '-Command', '$PSVersionTable.PSVersion.Major'], { encoding: 'utf8' });
    return r.status === 0;
  });

  if (pwsh) {
    for (const rel of rels) {
      const abs = resolveRepoPath(repoRoot, rel);
      const script = [
        '$ErrorActionPreference = "Stop"',
        '$tokens = $null; $errors = $null',
        `[System.Management.Automation.Language.Parser]::ParseFile('${abs.replace(/'/g, "''")}', [ref]$tokens, [ref]$errors) | Out-Null`,
        'if ($errors -and $errors.Count -gt 0) { $errors | ForEach-Object { Write-Error $_.Message }; exit 1 }',
      ].join('; ');
      const res = spawnSync(pwsh, ['-NoProfile', '-NonInteractive', '-Command', script], { cwd: repoRoot, encoding: 'utf8' });
      if (res.status !== 0) {
        bad++;
        console.error(`  FAIL ${pwsh} parse ${rel}`);
        if (res.stderr) console.error(res.stderr.trim());
      } else {
        console.log(`  PASS ${pwsh} parse ok (${rel})`);
      }
    }
  } else {
    console.log('  SKIP PowerShell parser (pwsh/powershell not installed on this runner)');
  }
  groupEnd();
  return { id: 'powershell-syntax', ok: bad === 0, ms: Date.now() - t0 };
}

function checkPythonSyntax(repoRoot, roots) {
  const files = [...new Set(roots.flatMap((r) => walkByExt(resolveRepoPath(repoRoot, r), ['.py'])))].sort();
  if (files.length === 0) return null;
  const t0 = Date.now();
  groupStart(`Python syntax check (${files.length} files)`);
  let bad = 0;
  const py = ['python3', 'python'].find((c) => spawnSync(c, ['--version'], { encoding: 'utf8' }).status === 0);
  if (!py) {
    console.log('  SKIP py_compile (python3/python not installed on this runner)');
  } else {
    const res = spawnSync(py, ['-m', 'py_compile', ...files], { cwd: repoRoot, encoding: 'utf8' });
    if (res.status !== 0) {
      bad++;
      console.error('  FAIL python -m py_compile failed');
      if (res.stderr) console.error(res.stderr.trim());
    } else {
      console.log(`  PASS ${py} -m py_compile ok for ${files.length} file(s)`);
    }
  }
  groupEnd();
  return { id: 'python-syntax', ok: bad === 0, ms: Date.now() - t0 };
}

function runSuite(repoRoot, testDir, suite, extraEnv = {}) {
  const t0 = Date.now();
  groupStart(`${suite.id} — ${suite.label || suite.file || 'suite'}`);
  let res;
  if (Array.isArray(suite.cmd) && suite.cmd.length > 0) {
    res = spawnSync(suite.cmd[0], suite.cmd.slice(1), {
      cwd: repoRoot,
      stdio: 'inherit',
      env: { ...process.env, ...extraEnv },
    });
  } else {
    const target = suite.absPath || join(resolveRepoPath(repoRoot, testDir), suite.file);
    res = spawnSync(process.execPath, [target], {
      cwd: repoRoot,
      stdio: 'inherit',
      env: { ...process.env, ...extraEnv },
    });
  }
  const ok = res.status === 0;
  const ms = Date.now() - t0;
  if (!ok) {
    console.error(`  FAIL ${suite.id} exited with code ${res.status ?? res.signal} (${ms}ms)`);
  }
  groupEnd();
  return { id: suite.id, ok, ms };
}

function buildEffectiveSuites(repoRoot, config, configPathOpt) {
  const toolsDir = config.runner?.toolsDir || 'tools/gov';
  const ratchetPath = resolveRepoPath(repoRoot, join(toolsDir, 'gov-ratchet.mjs'));
  const selfDir = dirname(fileURLToPath(import.meta.url));
  const fallbackRatchet = join(selfDir, 'gov-ratchet.mjs');
  const ratchetCmd = existsSync(ratchetPath) ? ratchetPath : fallbackRatchet;
  const cfgArgs = configPathOpt ? ['--config', configPathOpt] : [];

  const builtinGov = {
    id: 'gov-ratchet',
    platform: 'all',
    fast: true,
    label: 'Engineering governance & hygiene ratchet',
    cmd: [process.execPath, ratchetCmd, '--repo', repoRoot, ...cfgArgs],
  };

  const configured = config.runner?.suites || [];
  const hasExplicitGov = configured.some((s) => s.id === 'gov-ratchet');
  return hasExplicitGov ? configured : [builtinGov, ...configured];
}

function finish(results) {
  const passed = results.filter((r) => r.ok).length;
  const failed = results.length - passed;
  const totalMs = results.reduce((sum, r) => sum + r.ms, 0);
  const w = Math.max(12, ...results.map((r) => r.id.length));

  console.log('\n--- Summary ---');
  for (const r of results) {
    console.log(`  ${r.ok ? 'PASS' : 'FAIL'}  ${r.id.padEnd(w)}  ${(r.ms / 1000).toFixed(2)}s`);
  }
  console.log(`\n${passed}/${results.length} passed, ${failed} failed (${(totalMs / 1000).toFixed(2)}s)`);
  process.exit(failed ? 1 : 0);
}

/** Run orchestrator CLI using `.governance.json` or supplied options. */
export function runCheckRunner(argv = process.argv.slice(2)) {
  if (hasCliFlag(argv, '-h') || hasCliFlag(argv, '--help')) {
    console.log([
      'Usage: node check-runner.mjs [options]',
      '  --repo <dir>     Target repository root (default: cwd)',
      '  --config <path>  Path to .governance.json',
      '  --fast           Run syntax + orphan check + fast suites only',
      '  --ci             Auto-select CI profile for current OS',
      '  --ci-linux       Run Linux CI suites (platform: "all")',
      '  --ci-windows     Run Windows CI suites (platform: "all")',
      '  --ci-macos       Run macOS CI suites (platform: "macos" or "all")',
      '  --suite a,b      Run specific suite(s) by id or filename',
      '  --list           List registered suites',
      '  --bail           Stop on first failure',
    ].join('\n'));
    process.exit(0);
  }

  const repoRoot = resolve(getCliArg(argv, '--repo') || process.cwd());
  const configPathOpt = getCliArg(argv, '--config');
  const { config } = loadGovernanceConfig(repoRoot, configPathOpt, { allowMissing: false });

  const testDir = config.runner?.testDir || 'tests';
  const testFileSuffix = config.runner?.testFileSuffix || '-test.mjs';
  const suites = buildEffectiveSuites(repoRoot, config, configPathOpt);

  if (hasCliFlag(argv, '--list')) {
    const idW = Math.max(...suites.map((s) => s.id.length));
    for (const s of suites) {
      const plat = (s.platform || 'all').padEnd(11);
      const tag = s.fast ? '[fast]' : '      ';
      console.log(`  ${s.id.padEnd(idW)}  ${plat}  ${tag}  ${s.file || '(cmd)'} — ${s.label || ''}`);
    }
    return;
  }

  const suiteArg = getCliArg(argv, '--suite');
  const bail = hasCliFlag(argv, '--bail');
  const results = [];
  const record = (r) => {
    if (!r) return;
    results.push(r);
    if (!r.ok && bail) finish(results);
  };

  if (suiteArg) {
    const keys = suiteArg.split(',').map((s) => s.trim()).filter(Boolean);
    const selected = [];
    for (const key of keys) {
      const hit = suites.find((s) => s.id === key || s.file === key);
      if (!hit) {
        console.error(`Unknown suite "${key}". Run with --list to see valid ids.`);
        process.exit(2);
      }
      selected.push(hit);
    }
    for (const s of selected) record(runSuite(repoRoot, testDir, s));
    finish(results);
    return;
  }

  record(checkManifestOrphans(repoRoot, testDir, testFileSuffix, suites));

  const syn = config.runner?.syntax || {};
  record(checkJsSyntax(repoRoot, syn.jsRoots || []));
  record(checkShellGroup(repoRoot, 'shell-syntax', 'POSIX sh syntax check', 'sh', syn.shellScripts || []));
  record(checkShellGroup(repoRoot, 'bash-syntax', 'Bash syntax check', 'bash', syn.bashScripts || []));
  record(checkPowerShellSyntax(repoRoot, syn.powershellScripts || []));
  record(checkPythonSyntax(repoRoot, syn.pythonRoots || []));

  let ciLinux = hasCliFlag(argv, '--ci-linux');
  let ciMacos = hasCliFlag(argv, '--ci-macos');
  let ciWindows = hasCliFlag(argv, '--ci-windows');
  if (hasCliFlag(argv, '--ci') && !ciLinux && !ciMacos && !ciWindows) {
    if (process.platform === 'darwin') ciMacos = true;
    else if (process.platform === 'win32') ciWindows = true;
    else ciLinux = true;
  }

  const fastOnly = hasCliFlag(argv, '--fast');
  const isCi = ciLinux || ciMacos || ciWindows;
  const selected = suites.filter((s) => {
    const plat = s.platform || 'all';
    if (fastOnly) return Boolean(s.fast);
    if (ciLinux || ciWindows) return plat === 'all';
    if (ciMacos) return plat === 'macos' || plat === 'all';
    return plat === 'all' || (process.platform === 'darwin' && (plat === 'macos' || plat === 'local-macos'));
  });

  const envExtra = isCi ? { CI: 'true' } : {};
  for (const s of selected) record(runSuite(repoRoot, testDir, s, envExtra));
  finish(results);
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  runCheckRunner();
}
