import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';

export function executable(file, content) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, content, { mode: 0o755 });
}

export function localTestTools(tools) {
  fs.mkdirSync(tools);
  // No ambient PATH: expose basic file/text utilities, not real package
  // managers, network clients, installers, or daemon commands.
  for (const bin of ['awk', 'basename', 'cat', 'chmod', 'date', 'dirname', 'env', 'grep',
    'head', 'ln', 'mkdir', 'mktemp', 'mv', 'readlink', 'rm', 'rmdir', 'sed', 'sleep', 'stat',
    'tail', 'tee', 'tr', 'uname', 'wc']) {
    const system = ['/usr/bin', '/bin'].map((dir) => path.join(dir, bin)).find(fs.existsSync);
    assert(system, `missing system utility: ${bin}`);
    fs.symlinkSync(system, path.join(tools, bin));
  }
  // The top-level test launcher limits run time independently.
  executable(path.join(tools, 'timeout'), '#!/bin/sh\ncase "$1" in --kill-after=*) shift ;; esac\nshift\nexec "$@"\n');
}
