// Exercise both public entry points with isolated HOME/PATH and a fake npm.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { executable, localTestTools } from './local-test-tools.mjs';

const root = fileURLToPath(new URL('../', import.meta.url));
const tmp = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'awu-migration-')));
const tools = path.join(tmp, 'tools');
const pkgPath = 'lib/node_modules/@openai/codex';

const fakeVersion = (version) => `#!/bin/sh\n[ "$1" = --version ] || exit 2\necho '${version}'\n`;
const oldVersion = 'codex-cli 1.0.0';
const newVersion = 'codex-cli 2.0.0';

function oldNpm({ external }) {
  const old = path.join(external, pkgPath, 'bin/codex.js');
  executable(old, fakeVersion(oldVersion));
  fs.writeFileSync(path.join(external, pkgPath, 'package.json'),
    '{"name":"@openai/codex","version":"1.0.0","bin":{"codex":"bin/codex.js"}}\n');
  const link = path.join(external, 'bin/codex');
  fs.symlinkSync(`../${pkgPath}/bin/codex.js`, link);
  return link;
}

function standalone({ home, external, localBin }, samePath) {
  const legacy = path.join(home, '.codex/packages/standalone');
  const release = path.join(legacy, 'releases/1.0.0');
  const main = path.join(release, 'bin/codex');
  executable(main, fakeVersion(oldVersion));
  executable(path.join(release, 'bin/codex-code-mode-host'), fakeVersion('code-mode-host 1.0.0'));
  fs.symlinkSync('releases/1.0.0', path.join(legacy, 'current'));
  const mainLink = path.join(samePath ? localBin : path.join(external, 'bin'), 'codex');
  fs.symlinkSync(main, mainLink);
  const auxLink = path.join(localBin, 'codex-code-mode-host');
  const auxTarget = path.join(legacy, 'current/bin/codex-code-mode-host');
  fs.symlinkSync(auxTarget, auxLink);
  return { main, mainLink, auxLink, auxTarget };
}

function version(command, env) {
  const result = spawnSync(command, ['--version'], { env, encoding: 'utf8', timeout: 2_000 });
  assert.ifError(result.error);
  assert.equal(result.status, 0, `${command} --version: ${result.stderr}`);
  return result.stdout.trim();
}

let failed = 0;
function scenario(entry, name, mode, setup, verify) {
  const sandbox = fs.mkdtempSync(path.join(tmp, 'case-'));
  const home = path.join(sandbox, 'home');
  const localBin = path.join(home, '.local/bin');
  const external = path.join(sandbox, 'old-prefix');
  const externalBin = path.join(external, 'bin');
  const eventsFile = path.join(sandbox, 'npm-events');
  fs.mkdirSync(localBin, { recursive: true });
  fs.mkdirSync(externalBin, { recursive: true });
  fs.writeFileSync(eventsFile, '');
  const env = {
    HOME: home,
    PATH: [externalBin, localBin, tools].join(path.delimiter),
    TMPDIR: sandbox,
    LC_ALL: 'C',
    PROXY_HTTP: 'http://127.0.0.1:0', // The built-in probe is loopback only.
    TEST_OLD_PREFIX: external,
    TEST_EVENTS: eventsFile,
    TEST_INSTALL: mode,
  };
  const local = path.join(localBin, 'codex');
  const fixture = setup({ home, external, localBin });
  const file = path.join(root, `agent-weekly-update.${entry}`);
  const result = spawnSync(entry === 'sh' ? '/bin/bash' : process.execPath,
    [file, '--agents', 'codex'], { cwd: sandbox, env, encoding: 'utf8', timeout: 15_000 });
  const events = fs.readFileSync(eventsFile, 'utf8').trim().split('\n').filter(Boolean);
  try {
    assert.ifError(result.error);
    assert.equal(result.signal, null);
    assert(events.includes('install'), 'updater did not attempt an npm install');
    verify({ fixture, local, env, events, status: result.status });
    console.log(`  ok   ${entry}: ${name}`);
  } catch (error) {
    failed++;
    console.error(`  FAIL ${entry}: ${name}\n  ${error.message}`);
    console.error(`  npm events: ${events.join(', ')}`);
    console.error(`${result.stdout || ''}${result.stderr || ''}`);
  }
}

try {
  localTestTools(tools);
  fs.symlinkSync(process.execPath, path.join(tools, 'node'));
  executable(path.join(tools, 'npm'), fs.readFileSync(new URL('./mock-migration-npm.sh', import.meta.url)));

  for (const entry of ['sh', 'mjs']) {
    scenario(entry, 'Codex migration retains standalone releases and auxiliary links', 'ok',
      (dirs) => standalone(dirs, false), ({ fixture, local, env, status }) => {
        assert.equal(status, 0);
        assert.equal(version(local, env), newVersion);
        assert.equal(version(fixture.mainLink, env), newVersion);
        assert.equal(version(fixture.main, env), oldVersion);
        assert.equal(fs.readlinkSync(fixture.auxLink), fixture.auxTarget);
        assert.equal(version(fixture.auxLink, env), 'code-mode-host 1.0.0');
      });

    for (const [mode, name] of [
      ['fail', 'failed install preserves the old external npm command'],
      ['missing', 'npm exit zero without a replacement preserves the old command'],
      ['broken', 'a replacement failing --version preserves the old command'],
    ]) {
      scenario(entry, name, mode, oldNpm, ({ fixture, env, events, status }) => {
        assert(!events.includes('uninstall'), 'old prefix uninstalled without a verified replacement');
        assert.equal(version(fixture, env), oldVersion);
        assert.equal(status, 1, 'unverified installation reported success');
      });
    }

    scenario(entry, 'external npm package is removed only after the replacement runs', 'ok',
      oldNpm, ({ fixture, local, env, events, status }) => {
        const uninstall = events.indexOf('uninstall');
        assert(uninstall > 0 && events.slice(0, uninstall).includes('candidate-version'),
          'old prefix uninstalled before the replacement passed --version');
        assert.equal(status, 0);
        assert(!fs.existsSync(fixture), 'old external npm command was not removed');
        assert.equal(version(local, env), newVersion);
      });

    scenario(entry, 'standalone command at the install path does not cause EEXIST', 'ok',
      (dirs) => standalone(dirs, true), ({ fixture, local, env, status }) => {
        assert.equal(status, 0);
        assert.equal(version(local, env), newVersion);
        assert.equal(version(fixture.auxLink, env), 'code-mode-host 1.0.0');
      });

    // 回归：~/.local 已是 latest，但用户 PATH 先命中别处的旧副本（如 /opt/homebrew）。
    // 旧实现用 command -v（脚本已前置 LOCAL_BIN）判定为 local 并因「已是最新」跳过安装，
    // 随后 warn_shadow_copies 报失败，旧副本永远清不掉。现在必须按 migrate 处理：
    // 装到 ~/.local、验证后卸载旧前缀。
    scenario(entry, 'already-latest local copy still migrates away an earlier-PATH shadow', 'ok',
      (dirs) => {
        const localPkg = path.join(dirs.home, '.local', pkgPath);
        const localMain = path.join(localPkg, 'bin/codex.js');
        executable(localMain, fakeVersion(newVersion));
        fs.writeFileSync(path.join(localPkg, 'package.json'),
          '{"name":"@openai/codex","version":"2.0.0","bin":{"codex":"bin/codex.js"}}\n');
        fs.symlinkSync(`../${pkgPath}/bin/codex.js`, path.join(dirs.localBin, 'codex'));
        return oldNpm(dirs);
      }, ({ fixture, local, env, events, status }) => {
        assert.equal(status, 0);
        assert(events.includes('uninstall'), 'old shadowing prefix was not uninstalled');
        assert(!fs.existsSync(fixture), 'old shadowing command still exists');
        assert.equal(version(local, env), newVersion);
      });

    scenario(entry, 'partial install restores the exact standalone command link', 'partial',
      (dirs) => standalone(dirs, true), ({ fixture, local, env, status, events }) => {
        assert(events.includes('partial-write'), 'npm never wrote a partial replacement');
        assert(!events.includes('uninstall'), 'standalone installation is not an npm package');
        assert.equal(status, 1);
        assert.equal(fs.readlinkSync(local), fixture.main);
        assert.equal(version(local, env), oldVersion);
        assert.equal(version(fixture.auxLink, env), 'code-mode-host 1.0.0');
      });
  }
} finally {
  fs.rmSync(tmp, { recursive: true, force: true });
}

process.exitCode = failed ? 1 : 0;
