import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { executable, localTestTools } from './local-test-tools.mjs';

const root = fileURLToPath(new URL('../', import.meta.url));
const tmp = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'awu-runtime-')));
const tools = path.join(tmp, 'tools');
let failures = 0;

function scenario(entry, title, { stale = false, missing = false, store = 'same', check = 'ok',
  runtimeInstall = false, profileInstall = false, plugin = true, code = 0 } = {}) {
  const dir = fs.mkdtempSync(path.join(tmp, 'case-'));
  const home = path.join(dir, 'home');
  const runtime = path.join(home, 'runtime');
  const profile = path.join(home, '.dsh/profiles/multica');
  const events = path.join(dir, 'events');
  for (const folder of ['dist', 'src', 'node_modules']) fs.mkdirSync(path.join(runtime, folder), { recursive: true });
  fs.mkdirSync(path.join(profile, 'node_modules'), { recursive: true });
  fs.writeFileSync(path.join(profile, 'package.json'), JSON.stringify({
    dependencies: { '@multica-ai/dsh-runtime': 'link:../../../runtime' },
  }));
  fs.writeFileSync(path.join(profile, 'node_modules/.modules.yaml'), `storeDir: ${dir}/old-store\n`);
  fs.writeFileSync(path.join(runtime, 'package.json'), JSON.stringify({ name: '@multica-ai/dsh-runtime' }));
  fs.writeFileSync(path.join(runtime, 'src/index.ts'), 'export {};\n');
  const oldSource = Date.now() / 1000 - 60;
  fs.utimesSync(path.join(runtime, 'src/index.ts'), oldSource, oldSource);
  const entrypoints = ['index.js', 'index.d.ts'];
  for (const file of (missing ? ['other.js'] : entrypoints)) {
    const target = path.join(runtime, 'dist', file);
    fs.writeFileSync(target, 'export {};\n');
    const time = Date.now() / 1000 + (stale ? -30 : 3);
    fs.utimesSync(target, time, time);
  }
  fs.writeFileSync(events, '');
  const env = {
    HOME: home, PATH: tools, TMPDIR: dir, LC_ALL: 'C', PROXY_HTTP: 'http://127.0.0.1:0',
    TEST_EVENTS: events, TEST_RUNTIME: runtime, TEST_PROFILE: profile, TEST_STORE: store,
    TEST_STORED_PATH: `${dir}/old-store`, TEST_CHECK: check,
  };
  const exec = entry === 'sh' ? '/bin/bash' : process.execPath;
  const script = path.join(root, `agent-weekly-update.${entry}`);
  const result = spawnSync(exec, [script, '--only', 'runtime'], { cwd: dir, env, encoding: 'utf8', timeout: 20_000 });
  const actions = fs.readFileSync(events, 'utf8').split('\n');
  try {
    assert.ifError(result.error);
    assert.equal(result.status, code);
    assert.equal(actions.includes('runtime install'), runtimeInstall);
    assert.equal(actions.includes('runtime check'), runtimeInstall);
    assert.equal(actions.includes('profile install'), profileInstall);
    assert.equal(actions.includes('plugin add'), plugin);
    if (plugin || profileInstall) assert(actions.includes('profile store'));
    console.log(`  ok   ${entry}: ${title}`);
  } catch (err) {
    failures++;
    console.error(`  FAIL ${entry}: ${title}\n  ${err.message}\n  ${actions.join(', ')}\n${result.stdout}${result.stderr}`);
  }
}

try {
  localTestTools(tools);
  fs.symlinkSync(process.execPath, path.join(tools, 'node'));
  fs.symlinkSync('/usr/bin/find', path.join(tools, 'find'));
  executable(path.join(tools, 'pnpm'), String.raw`#!/bin/sh
set -eu
case "$PWD" in "$TEST_RUNTIME") where=runtime ;; "$TEST_PROFILE") where=profile ;; *) exit 17 ;; esac
test "$COREPACK_ENABLE_DOWNLOAD_PROMPT" = 0
test -n "$COREPACK_NPM_REGISTRY"
case "$*" in
  --version) echo 11.0.0 ;;
  'store path')
    [ "$where" = profile ] || exit 18
    echo 'profile store' >>"$TEST_EVENTS"
    case "$TEST_STORE" in
      same) printf '%s\n' "$TEST_STORED_PATH" ;;
      failed) printf '%s\n' "$TEST_STORED_PATH.other"; echo 'pnpm store failed' >&2; exit 9 ;;
      malformed) printf '%s\n' 'not an absolute path' ;;
      *) printf '%s\n' "$TEST_STORED_PATH.other" ;;
    esac ;;
  'install --no-lockfile')
    echo "$where install" >>"$TEST_EVENTS"
    test "$TEST_STORE" != rebuild-failed || test "$where" != profile ;;
  check)
    [ "$where" = runtime ] || exit 19
    echo 'runtime check' >>"$TEST_EVENTS"
    if [ "$TEST_CHECK" = ok ]; then
      printf '%s\n' 'export {};' >dist/index.js
      printf '%s\n' 'export {};' >dist/index.d.ts
    fi ;;
  *) exit 20 ;;
esac
`);
  executable(path.join(tools, 'dsh'), String.raw`#!/bin/sh
set -eu
case "$1" in
  --version) echo 'dsh 0.3.0' ;;
  plugin)
    test "$4" = add
    test "$COREPACK_ENABLE_DOWNLOAD_PROMPT" = 0
    test -n "$COREPACK_NPM_REGISTRY"
    # The relative link must have resolved from its declaring profile, not the updater cwd.
    linked=$(printf '%s' "$5" | sed 's/^link://')
    test "$(cd "$linked" && pwd -P)" = "$TEST_RUNTIME"
    echo 'plugin add' >>"$TEST_EVENTS" ;;
  --profile) test "$3" = --list-models ;;
  *) exit 21 ;;
esac
`);
  for (const entry of ['sh', 'mjs']) {
    scenario(entry, 'ready runtime skips rebuilding');
    scenario(entry, 'manifest-only change rebuilds', { stale: true, runtimeInstall: true });
    scenario(entry, 'other dist files do not substitute for the entrypoints', { missing: true, runtimeInstall: true });
    scenario(entry, 'successful check without entrypoints does not register', { missing: true, check: 'incomplete', runtimeInstall: true, plugin: false, code: 1 });
    scenario(entry, 'failed store query cannot trigger profile install', { store: 'failed' });
    scenario(entry, 'malformed store path cannot trigger profile install', { store: 'malformed' });
    scenario(entry, 'valid mismatch rebuilds in the profile directory', { store: 'changed', profileInstall: true });
    scenario(entry, 'profile rebuild failure skips registration', { store: 'rebuild-failed', profileInstall: true, plugin: false, code: 1 });
  }
} finally {
  fs.rmSync(tmp, { recursive: true, force: true });
}

process.exitCode = failures > 0 ? 1 : 0;
