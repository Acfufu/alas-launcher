#!/usr/bin/env node
// Copyright 2026 Acfufu
// SPDX-License-Identifier: Apache-2.0
// Source: https://github.com/Acfufu/repo-governance-kit
//
// check-runner.mjs — Unified zero-dependency offline verification orchestrator.
// Enforces a single suite manifest, orphan test file detection, multi-language
// syntax pre-checks, `--fast` sub-second gating, and OS-aware `--ci` filtering.
import { spawnSync } from 'node:child_process';
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { dirname, join, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { getCliArg, hasCliFlag, isMainModule, loadGovernanceConfig, resolveRepoPath } from './config.mjs';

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
  return { id: 'manifest-integrity', ok, status: ok ? 'pass' : 'fail', ms: Date.now() - t0 };
}

function checkSingleJsFile(repoRoot, filePath) {
  const res = spawnSync(process.execPath, ['--check', filePath], { cwd: repoRoot, encoding: 'utf8' });
  if (res.status !== 0) return res;

  // Work around Node 20.19-20.20 `node --check` false-green bug on `.js` files without
  // package.json `"type"`: check_syntax.js ignores `wrapSafe().canParseAsESM` and exits 0
  // even on malformed ESM syntax. Re-verify explicitly via `--input-type` stdin mode.
  if (filePath.endsWith('.js')) {
    const src = readFileSync(filePath, 'utf8');
    if (/\b(?:import|export)\b/.test(src)) {
      const cjs = spawnSync(process.execPath, ['--check', '--input-type=commonjs'], {
        cwd: repoRoot,
        input: src,
        encoding: 'utf8',
      });
      if (cjs.status !== 0) {
        const esm = spawnSync(process.execPath, ['--check', '--input-type=module'], {
          cwd: repoRoot,
          input: src,
          encoding: 'utf8',
        });
        if (esm.status !== 0) return esm;
      }
    }
  }
  return res;
}

function checkJsSyntax(repoRoot, roots) {
  const t0 = Date.now();
  const files = [...new Set(roots.flatMap((r) => walkByExt(resolveRepoPath(repoRoot, r), ['.js', '.mjs'])))].sort();
  if (files.length === 0) return null;

  groupStart(`JS syntax check (${files.length} files)`);
  let bad = 0;
  for (const f of files) {
    const res = checkSingleJsFile(repoRoot, f);
    if (res.status !== 0) {
      bad++;
      console.error(`  FAIL ${relative(repoRoot, f)}`);
      if (res.stderr) console.error(res.stderr.trim());
    }
  }
  if (bad === 0) console.log(`  PASS node --check ok for all ${files.length} JS/MJS file(s)`);
  groupEnd();
  return { id: 'js-syntax', ok: bad === 0, status: bad === 0 ? 'pass' : 'fail', ms: Date.now() - t0 };
}

function checkShellGroup(repoRoot, id, title, shellBin, scripts, requiredPlatforms = ['linux', 'darwin']) {
  const rels = scripts.filter((p) => existsSync(resolveRepoPath(repoRoot, p)));
  if (rels.length === 0) return null;
  const t0 = Date.now();
  groupStart(title);
  let bad = 0;
  const probe =
    shellBin === 'sh'
      ? spawnSync(shellBin, ['-c', ':'], { encoding: 'utf8' })
      : spawnSync(shellBin, ['--version'], { encoding: 'utf8' });
  const shOk = !probe.error && probe.status === 0;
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
    groupEnd();
    return { id, ok: bad === 0, status: bad === 0 ? 'pass' : 'fail', ms: Date.now() - t0 };
  }
  const requiredHere = Array.isArray(requiredPlatforms) && requiredPlatforms.includes(process.platform);
  if (requiredHere) {
    console.error(`  FAIL ${shellBin} not found on ${process.platform}; cannot verify ${rels.length} script(s)`);
    groupEnd();
    return {
      id,
      ok: false,
      status: 'fail',
      reason: `${shellBin} not installed on ${process.platform}`,
      ms: Date.now() - t0,
    };
  }
  console.log(`  SKIP ${shellBin} -n (${shellBin} not installed on ${process.platform})`);
  groupEnd();
  return {
    id,
    ok: false,
    status: 'skip',
    reason: `${shellBin} not installed on ${process.platform}`,
    ms: Date.now() - t0,
  };
}

function checkPowerShellSyntax(repoRoot, scripts) {
  const rels = scripts.filter((p) => existsSync(resolveRepoPath(repoRoot, p)));
  if (rels.length === 0) return null;
  const t0 = Date.now();
  groupStart('PowerShell script syntax check');
  let bad = 0;
  const pwsh = ['pwsh', 'powershell'].find((cmd) => {
    const r = spawnSync(cmd, ['-NoProfile', '-Command', '$PSVersionTable.PSVersion.Major'], { encoding: 'utf8' });
    return !r.error && r.status === 0;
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
    groupEnd();
    return { id: 'powershell-syntax', ok: bad === 0, status: bad === 0 ? 'pass' : 'fail', ms: Date.now() - t0 };
  }
  if (process.platform === 'win32') {
    console.error(`  FAIL PowerShell parser not found on win32; cannot verify ${rels.length} script(s)`);
    groupEnd();
    return {
      id: 'powershell-syntax',
      ok: false,
      status: 'fail',
      reason: 'pwsh/powershell not installed on win32',
      ms: Date.now() - t0,
    };
  }
  console.log(`  SKIP PowerShell parser (pwsh/powershell not installed on ${process.platform})`);
  groupEnd();
  return {
    id: 'powershell-syntax',
    ok: false,
    status: 'skip',
    reason: `pwsh/powershell not installed on ${process.platform}`,
    ms: Date.now() - t0,
  };
}

function checkPythonSyntax(repoRoot, roots) {
  const files = [...new Set(roots.flatMap((r) => walkByExt(resolveRepoPath(repoRoot, r), ['.py'])))].sort();
  if (files.length === 0) return null;
  const t0 = Date.now();
  groupStart(`Python syntax check (${files.length} files)`);
  const py = ['python3', 'python'].find((c) => {
    const r = spawnSync(c, ['--version'], { encoding: 'utf8' });
    return !r.error && r.status === 0;
  });
  if (!py) {
    console.error(`  FAIL python3/python not found in PATH; cannot verify ${files.length} Python file(s)`);
    groupEnd();
    return {
      id: 'python-syntax',
      ok: false,
      status: 'fail',
      reason: 'python3/python not installed',
      ms: Date.now() - t0,
    };
  }
  // Strictly read-only AST parse (-B avoids __pycache__/.pyc generation)
  const pyAstScript = [
    'import ast, sys',
    'bad = 0',
    'for p in sys.argv[1:]:',
    '    try:',
    '        with open(p, "rb") as f:',
    '            ast.parse(f.read(), filename=p)',
    '    except SyntaxError as e:',
    '        bad += 1',
    '        sys.stderr.write(f"{p}:{e.lineno}: {e.msg}\\n")',
    'sys.exit(1 if bad else 0)',
  ].join('\n');
  const res = spawnSync(py, ['-B', '-c', pyAstScript, ...files], { cwd: repoRoot, encoding: 'utf8' });
  const ok = !res.error && res.status === 0;
  if (!ok) {
    console.error(`  FAIL ${py} -B ast.parse failed`);
    if (res.stderr) console.error(res.stderr.trim());
  } else {
    console.log(`  PASS ${py} -B ast.parse ok for ${files.length} file(s) (read-only)`);
  }
  groupEnd();
  return { id: 'python-syntax', ok, status: ok ? 'pass' : 'fail', ms: Date.now() - t0 };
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
  return { id: suite.id, ok, status: ok ? 'pass' : 'fail', ms };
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

function finish(results, { strictTools = false } = {}) {
  const passed = results.filter((r) => (r.status || (r.ok ? 'pass' : 'fail')) === 'pass').length;
  const skippedItems = results.filter((r) => r.status === 'skip');
  const skipped = skippedItems.length;
  const failed = results.filter((r) => {
    const st = r.status || (r.ok ? 'pass' : 'fail');
    return st === 'fail' || (strictTools && st === 'skip');
  }).length;
  const totalMs = results.reduce((sum, r) => sum + r.ms, 0);
  const w = Math.max(12, ...results.map((r) => r.id.length));

  console.log('\n--- Summary ---');
  for (const r of results) {
    const st = r.status || (r.ok ? 'pass' : 'fail');
    const tag = st === 'pass' ? 'PASS' : st === 'skip' ? 'SKIP' : 'FAIL';
    const suffix = r.reason ? `  (${r.reason})` : '';
    console.log(`  ${tag}  ${r.id.padEnd(w)}  ${(r.ms / 1000).toFixed(2)}s${suffix}`);
  }
  const skipNote = skipped > 0 ? `, ${skipped} skipped (Not run: ${skippedItems.map((r) => r.id).join(', ')})` : '';
  console.log(`\n${passed}/${results.length} passed, ${failed} failed${skipNote} (${(totalMs / 1000).toFixed(2)}s)`);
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
      '  --strict-tools   Treat skipped cross-platform syntax tools as failures',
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
  const strictTools = hasCliFlag(argv, '--strict-tools') || Boolean(config.runner?.strictTools);
  const results = [];
  const record = (r) => {
    if (!r) return;
    results.push(r);
    const failedHere = r.status === 'fail' || (strictTools && r.status === 'skip');
    if (failedHere && bail) finish(results, { strictTools });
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
    finish(results, { strictTools });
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
  finish(results, { strictTools });
}

if (isMainModule(import.meta.url)) {
  runCheckRunner();
}
