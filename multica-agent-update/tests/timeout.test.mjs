import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { run } from '../agent-weekly-update.mjs';

const tmp = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'awu-timeouts-')));
const shellUpdater = fileURLToPath(new URL('../agent-weekly-update.sh', import.meta.url));

try {
  const childPid = path.join(tmp, 'bash-child');
  const out = spawnSync('/bin/bash', ['-c', `
    source "$1"
    TIMEOUT_BIN=''
    timed_exec 1 /bin/sh -c '/bin/sleep 20 & echo $! >"$1"; wait' sh "$2"
    exit "$?"
  `, 'timeout-test', shellUpdater, childPid], {
    env: { HOME: tmp, TMPDIR: tmp, PATH: '/usr/bin:/bin', LC_ALL: 'C' },
    encoding: 'utf8', timeout: 10_000,
  });
  assert.ifError(out.error);
  assert.equal(out.status, 124, out.stderr);
  const pid = fs.readFileSync(childPid, 'utf8').trim();
  assert.match(pid, /^[1-9]\d*$/);
  const processState = spawnSync('ps', ['-o', 'stat=', '-p', pid], { encoding: 'utf8' });
  assert.match(processState.stdout.trim(), /^(?:Z.*)?$/, 'timed-out descendant is still running');
  console.log('  ok   sh: fallback timeout stops descendants');

  // A simulated daemon detaches from the original group but inherits the stdout pipe.
  // It expires on its own as well; terminate it early when the assertion completes.
  const detachedPid = path.join(tmp, 'node-detached');
  const start = Date.now();
  try {
    const result = await run(process.execPath, ['-e', `
      const { spawn } = require('node:child_process');
      const fs = require('node:fs');
      const child = spawn(process.execPath, ['-e', 'setTimeout(() => {}, 12000)'], {
        detached: true, stdio: ['ignore', 'inherit', 'ignore'],
      });
      fs.writeFileSync(process.argv[1], String(child.pid));
      child.unref();
      setTimeout(() => {}, 12000);
    `, detachedPid], { capture: true, timeoutMs: 600 });
    assert(result.timedOut && result.code !== 0);
    assert(fs.existsSync(detachedPid), 'detached child was not started');
    assert(Date.now() - start < 9000, 'timeout waited for a detached child to release an inherited stream');
    console.log('  ok   mjs: inherited streams cannot extend the timeout indefinitely');
  } finally {
    if (Date.now() - start < 10_000 && fs.existsSync(detachedPid)) {
      const pid = Number(fs.readFileSync(detachedPid, 'utf8'));
      if (Number.isSafeInteger(pid) && pid > 1) {
        try { process.kill(pid, 'SIGTERM'); } catch (err) { if (err.code !== 'ESRCH') throw err; }
      }
    }
  }
} finally {
  fs.rmSync(tmp, { recursive: true, force: true });
}
