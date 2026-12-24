import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { executable, localTestTools } from './local-test-tools.mjs';

const root = fileURLToPath(new URL('../', import.meta.url));
const tmp = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'awu-operations-')));
const tools = path.join(tmp, 'tools');
let failed = 0;

function scenario(entry, name, args, options, verify) {
  const sandbox = fs.mkdtempSync(path.join(tmp, 'case-'));
  const home = path.join(sandbox, 'home');
  const bin = path.join(sandbox, 'tools');
  const customBin = path.join(sandbox, 'custom-multica/bin');
  const lock = path.join(home, '.local/state/weekly-update.lock');
  const eventsFile = path.join(sandbox, 'events');
  fs.writeFileSync(eventsFile, '');
  // A regression that tries to take over a mock must not affect other cases.
  fs.cpSync(tools, bin, { recursive: true, verbatimSymlinks: true });
  if (args.includes('--dry-run')) {
    executable(path.join(bin, 'reasonix'), '#!/bin/sh\necho reasonix >>"$TEST_EVENTS"\nexit 1\n');
  }
  if (options.locked) {
    fs.mkdirSync(lock, { recursive: true });
    fs.writeFileSync(path.join(lock, 'marker'), 'another updater\n');
  }
  const env = {
    HOME: home,
    PATH: [path.join(home, '.local/bin'), bin].join(path.delimiter),
    MULTICA_BIN_DIR: customBin,
    TMPDIR: sandbox,
    LC_ALL: 'C',
    PROXY_HTTP: 'http://127.0.0.1:0',
    TEST_EVENTS: eventsFile,
    TEST_RESTARTED: path.join(sandbox, 'restarted'),
    TEST_NPM_FAIL: options.npmFail ? 'yes' : 'no',
    TEST_AFTER_RESTART: options.afterRestart ?? 'running',
  };
  const file = path.join(root, `agent-weekly-update.${entry}`);
  const result = spawnSync(entry === 'sh' ? '/bin/bash' : process.execPath, [file, ...args],
    { cwd: sandbox, env, encoding: 'utf8', timeout: 20_000 });
  const events = fs.readFileSync(eventsFile, 'utf8').trim().split('\n').filter(Boolean);
  try {
    assert.ifError(result.error);
    assert.equal(result.signal, null);
    verify({ home, customBin, lock, events, status: result.status, output: result.stdout });
    console.log(`  ok   ${entry}: ${name}`);
  } catch (error) {
    failed++;
    console.error(`  FAIL ${entry}: ${name}\n  ${error.message}\n  events: ${events.join(', ')}`);
    console.error(`${result.stdout || ''}${result.stderr || ''}`);
  }
}

try {
  localTestTools(tools);
  for (const name of ['claude', 'codex', 'curl', 'dsh', 'git', 'hermes', 'lark-cli', 'node',
    'npx', 'openclaw', 'pnpm']) {
    executable(path.join(tools, name), `#!/bin/sh\nprintf '%s\\n' '${name}' >>"$TEST_EVENTS"\nexit 1\n`);
  }
  executable(path.join(tools, 'npm'), `#!/bin/sh
set -eu
printf 'npm %s\\n' "$*" >>"$TEST_EVENTS"
case "$1" in
  --version|-v) echo 11.0.0 ;;
  prefix) printf '%s\\n' "$HOME/.local" ;;
  install)
    if [ "$TEST_NPM_FAIL" = yes ]; then echo 'npm ERR! EACCES (test fixture)' >&2; exit 13; fi
    case " $* " in *' reasonix '*|*' reasonix@'*) ;; *) exit 2 ;; esac
    mkdir -p "$HOME/.local/bin"
    printf '%s\\n' '#!/bin/sh' 'echo "reasonix 2.0.0"' >"$HOME/.local/bin/reasonix"
    chmod +x "$HOME/.local/bin/reasonix"
    ;;
  *) exit 2 ;;
esac
`);
  executable(path.join(tools, 'multica'), `#!/bin/sh
set -eu
printf 'multica %s\\n' "$*" >>"$TEST_EVENTS"
case "$*" in
  --version) echo 'multica 2.0.0' ;;
  'daemon restart') : >"$TEST_RESTARTED" ;;
  'daemon status')
    if [ -f "$TEST_RESTARTED" ]; then
      case "$TEST_AFTER_RESTART" in
        stopped) echo 'Daemon: stopped'; exit 0 ;;
        error) echo 'Daemon: running'; exit 1 ;;
      esac
    fi
    printf '%s\\n' 'Daemon: running' 'Agents: reasonix'
    ;;
  *) exit 2 ;;
esac
`);

  for (const entry of ['sh', 'mjs']) {
    scenario(entry, '--dry-run --all is side-effect-free', ['--dry-run', '--all'], {},
      ({ home, customBin, status, events }) => {
        assert.equal(status, 0);
        assert.deepEqual(events, []);
        assert(!fs.existsSync(home), 'dry-run created HOME');
        assert(!fs.existsSync(path.dirname(customBin)), 'dry-run created the custom multica directory');
      });

    for (const [label, args] of [
      ['commas-only selection', ['--agents', ',,,']],
      ['whitespace-only selection', ['--agents', ' \t ']],
      ['empty selection', ['--agents=']],
      ['missing selection', ['--agents']],
      ['incompatible --exists and --all', ['--exists', '--all']],
      ['unknown argument', ['--bogus']],
    ]) {
      scenario(entry, `${label} is rejected`, args, {},
        ({ status, events }) => {
          assert.equal(status, 1);
          assert.deepEqual(events, []);
        });
    }

    scenario(entry, 'comma-separated agents parse correctly', ['--dry-run', '--agents', 'codex,claude'], {},
      ({ status, output, events }) => {
        assert.equal(status, 0);
        assert.match(output, /本轮更新 agents: codex claude/);
        assert.deepEqual(events, []);
      });

    scenario(entry, 'existing shared lock blocks an update', ['--agents', 'reasonix'], { locked: true },
      ({ lock, status, events }) => {
        assert.equal(status, 1);
        assert.deepEqual(events, []);
        assert.equal(fs.readFileSync(path.join(lock, 'marker'), 'utf8'), 'another updater\n');
      });

    for (const [afterRestart, statusExpected] of [['running', 0], ['stopped', 1], ['error', 1]]) {
      scenario(entry, `restart exit zero followed by ${afterRestart} status`, ['--agents', 'reasonix'],
        { afterRestart }, ({ home, lock, status, events }) => {
          const install = events.findIndex((event) => /^npm install\b/.test(event));
          const daemon = events.filter((event) => event.startsWith('multica daemon '));
          assert(install >= 0 && events.indexOf('multica daemon status') > install);
          assert.deepEqual(daemon.slice(0, 3), ['multica daemon status', 'multica daemon restart', 'multica daemon status']);
          assert(daemon.slice(3).every((event) => event === 'multica daemon status'));
          assert(fs.existsSync(path.join(home, '.local/bin/reasonix')));
          assert.equal(status, statusExpected);
          assert(!fs.existsSync(lock), 'updater leaked the shared lock');
        });
    }

    scenario(entry, 'failed installation never calls the daemon', ['--agents', 'reasonix'], { npmFail: true },
      ({ lock, status, events }) => {
        assert(events.some((event) => /^npm install\b/.test(event)));
        assert(!events.some((event) => event.startsWith('multica daemon ')));
        assert.equal(status, 1);
        assert(!fs.existsSync(lock), 'updater leaked the shared lock');
      });
  }
} finally {
  fs.rmSync(tmp, { recursive: true, force: true });
}

process.exitCode = failed ? 1 : 0;
