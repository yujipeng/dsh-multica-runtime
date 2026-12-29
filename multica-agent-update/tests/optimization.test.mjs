// 本轮优化行为的隔离回归：staging 清理、124/137 区分、版本预检。
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { cleanupNpmStaging, run, semverOf } from '../agent-weekly-update.mjs';

const root = fileURLToPath(new URL('../', import.meta.url));
const shellUpdater = path.join(root, 'agent-weekly-update.sh');
const tmp = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'awu-optimize-')));
let failed = 0;

async function main() {
  const check = async (title, fn) => {
    try {
      await fn();
      console.log(`  ok   ${title}`);
    } catch (err) {
      failed++;
      console.error(`  FAIL ${title}\n  ${err.message}`);
    }
  };

  // --- 需求 3：staging 残留清理（mjs 导出函数直测） ---
  await check('cleanupNpmStaging removes residual .name-* dirs under a scope', () => {
    const prefix = fs.mkdtempSync(path.join(tmp, 'prefix-'));
    const scope = path.join(prefix, 'lib', 'node_modules', '@openai');
    const resid = path.join(scope, '.codex-a1b2c3d4');
    const kept = path.join(scope, 'codex');
    fs.mkdirSync(resid, { recursive: true });
    fs.mkdirSync(kept, { recursive: true });
    fs.writeFileSync(path.join(resid, 'x'), 'y');
    cleanupNpmStaging(prefix, '@openai/codex');
    assert(!fs.existsSync(resid), 'residual staging dir not removed');
    assert(fs.existsSync(kept), 'real package dir must be preserved');
  });

  await check('cleanupNpmStaging removes dangling .name-* symlink but keeps live link', () => {
    const prefix = fs.mkdtempSync(path.join(tmp, 'prefix-'));
    const scope = path.join(prefix, 'lib', 'node_modules', '@openai');
    fs.mkdirSync(scope, { recursive: true });
    const dangling = path.join(scope, '.codex-12345678');
    fs.symlinkSync('/nonexistent-target', dangling);
    const realTarget = path.join(prefix, 'real');
    fs.writeFileSync(realTarget, 'x');
    const live = path.join(scope, '.codex-live');
    fs.symlinkSync(realTarget, live);
    cleanupNpmStaging(prefix, '@openai/codex');
    assert(!fs.existsSync(dangling), 'dangling symlink not removed');
    assert(fs.existsSync(live), 'live symlink must be preserved');
  });

  // --- 需求 4：run() 区分 124 与 137 ---
  await check('run returns code 124 on timeout (not -1, not 137)', async () => {
    const r = await run(process.execPath, ['-e', 'setTimeout(() => {}, 2000)'], { capture: true, timeoutMs: 150 });
    assert.equal(r.code, 124, `expected 124, got ${r.code}`);
    assert.equal(r.timedOut, true);
  });

  await check('run returns code 137 when child is SIGKILLed', async () => {
    const r = await run('/bin/sh', ['-c', 'kill -KILL $$'], { capture: true, timeoutMs: 2000 });
    assert.equal(r.code, 137, `expected 137, got ${r.code}`);
    assert.equal(r.signal, 'SIGKILL');
    assert.equal(r.timedOut, false);
  });

  // --- 需求 1/5：版本预检需要 semverOf 正常解析 ---
  await check('semverOf extracts semver from --version output', () => {
    assert.equal(semverOf('codex-cli 1.2.3'), '1.2.3');
    assert.equal(semverOf('dsh 0.3.0-rc.4 (node v26)'), '0.3.0-rc.4');
    assert.equal(semverOf('garbage'), null);
  });

  // --- bash 入口：run_cmd 区分 124 与 137 的日志文案 ---
  await check('sh: run_cmd distinguishes 137 as SIGKILL/OOM (not 超时)', () => {
    const script = `
      source "$1"
      TIMEOUT_BIN=''
      LOG_FILE="\${TMPDIR}/awu-137.log"
      log_writes=0
      run_cmd 5 /bin/sh -c 'kill -KILL \$\$'
      rc=\$?
      [ "\$rc" -eq 137 ] || exit 11
      exit 0
    `;
    const r = spawnSync('/bin/bash', ['-c', script, 'opt137', shellUpdater], {
      env: { HOME: tmp, TMPDIR: tmp, PATH: '/usr/bin:/bin', LC_ALL: 'C' },
      encoding: 'utf8', timeout: 10_000,
    });
    assert.ifError(r.error);
    assert.equal(r.status, 0, `stderr: ${r.stderr}\nstdout: ${r.stdout}`);
    // log() 的输出走 stdout，需确认文案是「SIGKILL 杀掉」而非「超时」
    assert.match(r.stdout, /SIGKILL/, 'missing SIGKILL wording');
    assert.doesNotMatch(r.stdout, /超时/, 'still reported as 超时');
  });
  // --- node 版本预检：dsh 0.4 的原生绑定（2026-12-29） ---
  await check('sh: dsh_native_binding_ok detects missing platform package', () => {
    const script = `
      source "$1"
      dir="\${TMPDIR}/fake-dsh"
      mkdir -p "$dir/node_modules"
      dsh_native_binding_ok "$dir" && exit 11
      mkdir -p "$dir/node_modules/node-addon-require-builtin-linux-x64-gnu"
      touch "$dir/node_modules/node-addon-require-builtin-linux-x64-gnu/index.js"
      dsh_native_binding_ok "$dir" || exit 12
      exit 0
    `;
    const r = spawnSync('/bin/bash', ['-c', script, 'native', shellUpdater], {
      env: { HOME: tmp, TMPDIR: tmp, PATH: '/usr/bin:/bin', LC_ALL: 'C' },
      encoding: 'utf8', timeout: 10_000,
    });
    assert.ifError(r.error);
    assert.equal(r.status, 0, `stderr: ${r.stderr}\nstdout: ${r.stdout}`);
  });

  await check('sh: node_satisfies_range rejects node v18 for ^24.22.3', () => {
    const script = `
      source "$1"
      rp="$(resolver_path)" || exit 13
      node "$rp" sat 18.19.1 '^24.22.3 || >=26.13.1' | grep -q '^no$' || exit 14
      node "$rp" sat 24.22.3 '^24.22.3 || >=26.13.1' | grep -q '^yes$' || exit 15
      exit 0
    `;
    const r = spawnSync('/bin/bash', ['-c', script, 'nodewarn', shellUpdater], {
      env: { HOME: tmp, TMPDIR: tmp, PATH: '/usr/bin:/bin', LC_ALL: 'C' },
      encoding: 'utf8', timeout: 10_000,
    });
    assert.ifError(r.error);
    assert.equal(r.status, 0, `stderr: ${r.stderr}\nstdout: ${r.stdout}`);
  });
}

main().finally(() => {
  fs.rmSync(tmp, { recursive: true, force: true });
  process.exitCode = failed ? 1 : 0;
});
