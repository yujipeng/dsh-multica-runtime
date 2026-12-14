#!/usr/bin/env node
/**
 * 把 tools/dsh-version-resolver.cjs 内嵌进两个升级脚本的标记区。
 *
 * 为什么要内嵌：agent-weekly-update.sh / .mjs 常被单独复制到 ~/.local/bin 由
 * crontab 拉起，旁边不会有 tools/ 目录。
 * 单一源文件 + 机械生成 + 测试校验，避免两份手抄代码各自漂移。
 *
 * 旧的 linux/agent-weekly-update.sh 已退役（移到 bak/linux-retired/），
 * 生产机统一改用最外层的 agent-weekly-update.sh。
 *
 * 用法: node tools/embed-resolver.mjs
 */
import fs from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

const here = path.dirname(fileURLToPath(import.meta.url))
const root = path.resolve(here, '..')
const source = fs.readFileSync(path.join(here, 'dsh-version-resolver.cjs'), 'utf8')

const BEGIN = (kind) => (kind === 'sh'
  ? '# >>> AWU_RESOLVER_BEGIN'
  : '// >>> AWU_RESOLVER_BEGIN')
const END = (kind) => (kind === 'sh'
  ? '# <<< AWU_RESOLVER_END'
  : '// <<< AWU_RESOLVER_END')

function bashBlock() {
  // heredoc 内容必须逐字节保留；确认源码里没有与结束符同名的行
  const terminator = 'AWU_RESOLVER_EOF'
  for (const line of source.split('\n')) {
    if (line.trim() === terminator) throw new Error(`resolver 含 heredoc 结束符: ${terminator}`)
  }
  return [
    BEGIN('sh') + '（由 node tools/embed-resolver.mjs 生成，勿手改）',
    '',
    'awu_write_resolver() {',
    '    local dest="$1"',
    '    mkdir -p "$(dirname "$dest")" 2>/dev/null || return 1',
    '    # 每次覆盖写：只写一次会在脚本升级后继续复用旧解析器，',
    '    # 使新逻辑（如回滚方向）被静默忽略。13KB 的写入可忽略不计。',
    `    cat >"$dest" <<'${terminator}'`,
    source.replace(/\n$/, ''),
    terminator,
    '}',
    END('sh'),
  ].join('\n')
}

function jsBlock() {
  // 用数组 + join 保存源码：源码里含反引号与 ${}，不能直接放进模板字符串
  const lines = source.replace(/\n$/, '').split('\n')
  const body = lines.map((l) => '  ' + JSON.stringify(l) + ',').join('\n')
  return [
    BEGIN('js') + '（由 node tools/embed-resolver.mjs 生成，勿手改）',
    'const AWU_RESOLVER_SOURCE = [',
    body,
    "].join('\\n');",
    '',
    '/** 把内嵌解析器写到 dest（每次覆盖），便于单文件部署时使用 */',
    'function awuWriteResolver(dest) {',
    '  try {',
    '    fs.mkdirSync(path.dirname(dest), { recursive: true });',
    '    // 每次覆盖写：只写一次会在脚本升级后继续复用旧解析器，',
    '    // 使新逻辑（如回滚方向）被静默忽略。',
    "    fs.writeFileSync(dest, AWU_RESOLVER_SOURCE + '\\n', 'utf8');",
    '    return true;',
    '  } catch {',
    '    return false;',
    '  }',
    '}',
    END('js'),
  ].join('\n')
}

const targets = [
  { file: 'agent-weekly-update.sh', kind: 'sh', block: bashBlock() },
  { file: 'agent-weekly-update.mjs', kind: 'js', block: jsBlock() },
]

let changed = 0
for (const t of targets) {
  const file = path.join(root, t.file)
  let text = fs.readFileSync(file, 'utf8')
  const b = BEGIN(t.kind)
  const e = END(t.kind)
  const start = text.indexOf(b)
  const end = text.indexOf(e)
  if (start < 0 || end < 0) {
    console.error(`!! ${t.file} 缺少标记区 ${b} / ${e}`)
    process.exitCode = 1
    continue
  }
  const updated = text.slice(0, start) + t.block + text.slice(end + e.length)
  if (updated !== text) {
    fs.writeFileSync(file, updated)
    changed += 1
    console.log(`==> 已更新 ${t.file}`)
  } else {
    console.log(`==> ${t.file} 无需更新`)
  }
}
console.log(`完成，更新 ${changed} 个文件`)
