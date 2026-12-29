#!/usr/bin/env node
/**
 * agent-weekly-update.mjs — 跨平台（macOS / Linux / Windows）定时升级本地 agent 工具链
 *
 * 覆盖：reasonix / codex / claude / dsh（npm 全局安装）
 *       dsh-multica-runtime（本地插件：安装、构建、注册、冒烟）
 *       openclaw（npm 全局安装到 ~/.local，自带 update 升级，位于 lark-cli 之前）
 *       hermes（官方安装器 / 自带 update 升级到当前用户，位于 lark-cli 之前）
 *       lark-cli（缺失即装到 ~/.local，自带 update 同步 skills，位于 multica 之前）
 *       multica（CLI 安装/升级 + 自托管配置 + daemon 状态/启停）
 *
 * 与原 bash 脚本一致的约定：
 *   - 日志写 ~/.local/state/weekly-update.log（Windows 为 %USERPROFILE%\.local\state）
 *   - 单步失败只计数，不中断后续步骤；末尾有失败则 exit 1
 *   - 代理默认不用；网络步骤直连失败且本机代理可达时，带代理重试一次
 *   - 代理只注入子进程 env，绝不写入本进程 env，避免 daemon 继承（2026-09-23 教训）
 *   - 默认只更新 dsh + runtime；--all 更新全部；--exists 只更新已安装的 agent
 *   - 所选阶段全部通过后，统一校验并启动或重启 multica daemon
 *   - openclaw / hermes 视为 agent，但安装步骤固定在 lark-cli 之前执行
 *
 * 调度方式：
 *   macOS / Linux（crontab，每天 02:30）：
 *     30 2 * * * /usr/bin/env node /path/to/agent-weekly-update.mjs --all
 *   Windows（任务计划程序）：
 *     schtasks /create /tn AgentWeeklyUpdate /tr "node C:\path\to\agent-weekly-update.mjs --all" /sc daily /st 02:30
 *
 * 用法：
 *   node agent-weekly-update.mjs [--agents dsh|all|reasonix,codex,...] [--all|--exists]
 *                               [--dry-run] [--force-rebuild] [--help]
 *
 * 环境变量（均可选）：
 *   PROXY_HTTP / PROXY_SOCKS   代理地址，默认 http://127.0.0.1:7890 / socks5://127.0.0.1:7891
 *   DSH_MULTICA_RUNTIME        插件目录，优先级最高
 *   MULTICA_PROFILE            默认 multica
 */

import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import net from 'node:net';

// >>> AWU_RESOLVER_BEGIN（由 node tools/embed-resolver.mjs 生成，勿手改）
const AWU_RESOLVER_SOURCE = [
  "'use strict'",
  "// DSH 版本解析器（无第三方依赖）。",
  "//",
  "// 存在的意义：npm 解析 semver 范围时会排除预发布版，",
  "// `>=0.2.2-rc.1 <0.4.0` 只命中 0.2.2-rc.x；而 DSH 自己判定插件兼容性时用的是",
  "// semver.satisfies(range, { includePrerelease: true })，0.3.0-rc.1 是合格的。",
  "// 两边语义不一致，所以「跟随插件 peer 范围装 dsh」永远不会升到 0.3。",
  "// 这里先把候选版本枚举出来，再按 DSH 的语义筛选，绝不能把这个范围直接交给 npm。",
  "",
  "const { createRequire } = require('node:module')",
  "const fs = require('node:fs')",
  "const crypto = require('node:crypto')",
  "",
  "// 内容指纹：单文件部署时用于缓存文件名，保证脚本更新后不会继续用旧副本。",
  "// （踩过：缓存里留着旧解析器，新脚本的回滚参数被静默忽略。）",
  "const RESOLVER_REVISION = crypto",
  "  .createHash('sha256')",
  "  .update(fs.readFileSync(__filename, 'utf8'))",
  "  .digest('hex')",
  "  .slice(0, 12)",
  "",
  "function loadSemver() {",
  "  if (process.env.AWU_FORCE_FALLBACK === '1') return null",
  "  const candidates = [",
  "    process.env.AWU_SEMVER_ROOT,",
  "    '/opt/homebrew/lib/node_modules/npm',",
  "    '/usr/local/lib/node_modules/npm',",
  "    '/usr/lib/node_modules/npm',",
  "  ].filter(Boolean)",
  "  for (const root of candidates) {",
  "    try {",
  "      return createRequire(root + '/').require('semver')",
  "    } catch {",
  "      // 换下一个位置",
  "    }",
  "  }",
  "  return null",
  "}",
  "",
  "const SEMVER = loadSemver()",
  "",
  "// ---------------------------------------------------------------------------",
  "// 内置 semver 实现：与 node-semver 的 includePrerelease 语义逐位对齐",
  "// （已用 2000+ 组真实版本/范围做过差分验证，见测试）",
  "// ---------------------------------------------------------------------------",
  "",
  "function parse(v) {",
  "  const m = /^v?(\\d+)\\.(\\d+)\\.(\\d+)(?:-([0-9A-Za-z.-]+))?(?:\\+[0-9A-Za-z.-]+)?$/.exec(String(v).trim())",
  "  if (!m) return null",
  "  return { major: +m[1], minor: +m[2], patch: +m[3], pre: m[4] ? m[4].split('.') : [] }",
  "}",
  "",
  "function comparePre(a, b) {",
  "  if (a.length === 0 && b.length === 0) return 0",
  "  if (a.length === 0) return 1",
  "  if (b.length === 0) return -1",
  "  for (let i = 0; i < Math.max(a.length, b.length); i += 1) {",
  "    const x = a[i]",
  "    const y = b[i]",
  "    if (x === undefined) return -1",
  "    if (y === undefined) return 1",
  "    const xn = /^\\d+$/.test(x)",
  "    const yn = /^\\d+$/.test(y)",
  "    if (xn && yn) {",
  "      if (+x !== +y) return +x < +y ? -1 : 1",
  "      continue",
  "    }",
  "    if (xn) return -1",
  "    if (yn) return 1",
  "    if (x !== y) return x < y ? -1 : 1",
  "  }",
  "  return 0",
  "}",
  "",
  "function compare(a, b) {",
  "  const pa = parse(a)",
  "  const pb = parse(b)",
  "  if (!pa || !pb) throw new Error(`invalid version: ${!pa ? a : b}`)",
  "  for (const k of ['major', 'minor', 'patch']) if (pa[k] !== pb[k]) return pa[k] < pb[k] ? -1 : 1",
  "  return comparePre(pa.pre, pb.pre)",
  "}",
  "",
  "function str(p) {",
  "  return `${p.major}.${p.minor}.${p.patch}${p.pre.length ? '-' + p.pre.join('.') : ''}`",
  "}",
  "",
  "const isX = (s) => s === undefined || s === '' || s === '*' || s === 'x' || s === 'X'",
  "const M = (major, minor, patch, pre) => ({ major, minor, patch, pre: pre || [] })",
  "",
  "// 解析可能省略段位的版本号：1 / 1.2 / 1.2.3 / 1.2.3-rc.1 / 1.2.x",
  "function parsePartial(text) {",
  "  const m = /^v?(\\d+|[xX*])(?:\\.(\\d+|[xX*]))?(?:\\.(\\d+|[xX*]))?(?:-([0-9A-Za-z.-]+))?(?:\\+[0-9A-Za-z.-]+)?$/.exec(String(text).trim())",
  "  if (!m) return null",
  "  const [, a, b, c, pre] = m",
  "  return {",
  "    major: isX(a) ? undefined : +a,",
  "    minor: isX(b) ? undefined : +b,",
  "    patch: isX(c) ? undefined : +c,",
  "    pre: pre ? pre.split('.') : [],",
  "    hasPre: pre !== undefined,",
  "  }",
  "}",
  "",
  "// 段位缺失时下界补 -0（node-semver：>=1.2 等价于 >=1.2.0-0）",
  "function lowerBound(p) {",
  "  const missing = p.minor === undefined || p.patch === undefined",
  "  return M(p.major || 0, p.minor || 0, p.patch || 0, p.hasPre ? p.pre : missing ? ['0'] : [])",
  "}",
  "",
  "// 段位缺失时上界是「下一段」再加 -0",
  "function nextBoundary(p, part) {",
  "  if (part === 'major') return M((p.major || 0) + 1, 0, 0, ['0'])",
  "  if (part === 'minor') return M(p.major || 0, (p.minor || 0) + 1, 0, ['0'])",
  "  return M(p.major || 0, p.minor || 0, (p.patch || 0) + 1, ['0'])",
  "}",
  "",
  "function comparators(token) {",
  "  const m = /^(>=|<=|>|<|=|\\^|~>|~)?\\s*(.*)$/.exec(token)",
  "  const op = m[1] || ''",
  "  const p = parsePartial(m[2])",
  "  if (!p) throw new Error(`unsupported range token: ${token}`)",
  "  if (p.major === undefined) return [] // * / x -> 无约束",
  "  const lo = lowerBound(p)",
  "  const patchMissing = p.patch === undefined",
  "  const minorMissing = p.minor === undefined",
  "  const wildcardUpper = () => {",
  "    if (minorMissing) return nextBoundary(p, 'major')",
  "    if (patchMissing) return nextBoundary(p, 'minor')",
  "    return null",
  "  }",
  "  switch (op) {",
  "    case '':",
  "    case '=': {",
  "      const hi = wildcardUpper()",
  "      return hi",
  "        ? [{ op: '>=', ver: str(lo) }, { op: '<', ver: str(hi) }]",
  "        : [{ op: '=', ver: str(lo) }]",
  "    }",
  "    case '>': {",
  "      // `>1.2` 展开成 `>=1.3.0-0`；`>1.2.3`（含预发布）保持严格大于",
  "      const hi = wildcardUpper()",
  "      return hi ? [{ op: '>=', ver: str(hi) }] : [{ op: '>', ver: str(lo) }]",
  "    }",
  "    case '>=':",
  "      return [{ op: '>=', ver: str(lo) }]",
  "    case '<':",
  "      return [{ op: '<', ver: str(lo) }]",
  "    case '<=': {",
  "      const hi = wildcardUpper()",
  "      return [{ op: '<', ver: str(hi || lo) }].map((c) => (hi ? c : { op: '<=', ver: str(lo) }))",
  "    }",
  "    case '^': {",
  "      let hi",
  "      if (minorMissing || p.major !== 0) hi = nextBoundary(p, 'major')",
  "      else if (patchMissing) hi = nextBoundary(p, 'minor')",
  "      else if (p.minor !== 0) hi = nextBoundary(p, 'minor')",
  "      else hi = nextBoundary(p, 'patch')",
  "      return [{ op: '>=', ver: str(lo) }, { op: '<', ver: str(hi) }]",
  "    }",
  "    case '~':",
  "    case '~>': {",
  "      const hi = minorMissing ? nextBoundary(p, 'major') : nextBoundary(p, 'minor')",
  "      return [{ op: '>=', ver: str(lo) }, { op: '<', ver: str(hi) }]",
  "    }",
  "    default:",
  "      throw new Error(`unsupported operator: ${op}`)",
  "  }",
  "}",
  "",
  "function test(version, op, ver) {",
  "  const c = compare(version, ver)",
  "  switch (op) {",
  "    case '=': return c === 0",
  "    case '>': return c > 0",
  "    case '>=': return c >= 0",
  "    case '<': return c < 0",
  "    case '<=': return c <= 0",
  "    default: throw new Error(`bad op ${op}`)",
  "  }",
  "}",
  "",
  "function satisfiesFallback(version, range) {",
  "  if (!parse(version)) return false",
  "  for (const group of String(range).split('||')) {",
  "    const text = group.trim()",
  "    if (text === '') continue",
  "    let comps = []",
  "    let ok = true",
  "    const hyphen = /^(\\S+)\\s+-\\s+(\\S+)$/.exec(text)",
  "    if (hyphen) {",
  "      const lo = parsePartial(hyphen[1])",
  "      const hi = parsePartial(hyphen[2])",
  "      if (!lo || !hi) throw new Error(`invalid hyphen range: ${text}`)",
  "      if (lo.major !== undefined) comps.push({ op: '>=', ver: str(lowerBound(lo)) })",
  "      if (hi.major !== undefined) {",
  "        comps.push(",
  "          hi.patch === undefined",
  "            ? { op: '<', ver: str(hi.minor === undefined ? nextBoundary(hi, 'major') : nextBoundary(hi, 'minor')) }",
  "            : { op: '<=', ver: str(lowerBound(hi)) },",
  "        )",
  "      }",
  "    } else {",
  "      for (const token of text.replace(/(>=|<=|>|<|=|\\^|~)\\s+/g, '$1').split(/\\s+/).filter(Boolean)) {",
  "        comps.push(...comparators(token))",
  "      }",
  "    }",
  "    for (const c of comps) {",
  "      if (!test(version, c.op, c.ver)) {",
  "        ok = false",
  "        break",
  "      }",
  "    }",
  "    if (ok) return true",
  "  }",
  "  return false",
  "}",
  "",
  "// ---------------------------------------------------------------------------",
  "",
  "const OPTS = { includePrerelease: true }",
  "",
  "function satisfies(version, range) {",
  "  if (!parse(version)) return false",
  "  if (SEMVER) return SEMVER.satisfies(version, range, OPTS)",
  "  return satisfiesFallback(version, range)",
  "}",
  "",
  "function compareVersions(a, b) {",
  "  if (SEMVER) return SEMVER.compare(a, b)",
  "  return compare(a, b)",
  "}",
  "",
  "function sortDesc(list) {",
  "  return [...list].sort((a, b) => compareVersions(b, a))",
  "}",
  "",
  "function readJson(file, fallback) {",
  "  try {",
  "    return JSON.parse(fs.readFileSync(file, 'utf8'))",
  "  } catch {",
  "    return fallback",
  "  }",
  "}",
  "",
  "function writeJson(file, value) {",
  "  fs.writeFileSync(file, JSON.stringify(value))",
  "}",
  "",
  "// 插件约束：engines.dsh 单独生效（与 DSH 的判定顺序一致），否则取全部 dsh-* peer。",
  "// 返回 '' 表示插件没有可用的声明（交给最新版兜底）。",
  "function pluginRange(manifest) {",
  "  if (!manifest || typeof manifest !== 'object') return ''",
  "  const engines = manifest.engines && typeof manifest.engines === 'object' ? manifest.engines : {}",
  "  if (typeof engines.dsh === 'string' && engines.dsh.trim()) return engines.dsh.trim()",
  "  const peers = manifest.peerDependencies && typeof manifest.peerDependencies === 'object' ? manifest.peerDependencies : {}",
  "  const ranges = []",
  "  for (const key of Object.keys(peers)) {",
  "    if (key !== '@deepseek-ai/dsh' && !key.startsWith('@deepseek-ai/dsh-')) continue",
  "    const r = peers[key]",
  "    if (['workspace:^', 'workspace:~', 'workspace:*'].includes(r)) return ''",
  "    if (typeof r === 'string' && r.trim()) ranges.push(r.trim())",
  "  }",
  "  if (ranges.length === 0) return ''",
  "  // 与 DSH 一致：每个 dsh-* peer 都必须成立",
  "  return ranges.join(' ')",
  "}",
  "",
  "// 与本机 node 版本比对。未声明 engines.node 视为不拦（npm 也不会拦）。",
  "function nodeAdmits(nodeVersion, engines) {",
  "  const range = engines && typeof engines === 'object' ? engines.node : undefined",
  "  if (typeof range !== 'string' || !range.trim()) return true",
  "  return satisfies(nodeVersion, range.trim())",
  "}",
  "",
  "// 从 registry 的 packument 抽出需要的字段：",
  "//   <versionsFile> = [\"0.2.2-rc.5\", ...]   <enginesFile> = {\"0.3.0-rc.1\":{\"node\":\"...\"}}",
  "function cmdFromPackument(packumentPath, versionsPath, enginesPath) {",
  "  const doc = readJson(packumentPath, null)",
  "  if (!doc || typeof doc !== 'object') return 2",
  "  const table = doc.versions && typeof doc.versions === 'object' ? doc.versions : {}",
  "  const versions = Object.keys(table).filter((v) => parse(v))",
  "  const engines = {}",
  "  for (const v of versions) {",
  "    const e = table[v] && table[v].engines",
  "    if (e && typeof e === 'object' && typeof e.node === 'string') engines[v] = { node: e.node }",
  "  }",
  "  writeJson(versionsPath, versions)",
  "  writeJson(enginesPath, engines)",
  "  const latest = doc['dist-tags'] && doc['dist-tags'].latest",
  "  process.stdout.write(typeof latest === 'string' ? latest : '')",
  "  return 0",
  "}",
  "",
  "// 版本稳定性分层：正式版 > rc > beta > alpha > 其它预发布。",
  "// 为什么不能只按 semver 大小排：0.2.3-alpha.4 > 0.2.2-rc.5，但 alpha 是更不稳定的",
  "// 早期预览，自动升级脚本把生产机从 rc 拖到 alpha 是错的。",
  "function tier(version) {",
  "  const p = parse(version)",
  "  if (!p) return 9",
  "  if (p.pre.length === 0) return 0",
  "  const head = p.pre[0]",
  "  if (head === 'rc') return 1",
  "  if (head === 'beta') return 2",
  "  if (head === 'alpha') return 3",
  "  return 4",
  "}",
  "",
  "// 按「先稳定层、再版本号」排序（高优先在前）",
  "function sortByPreference(list) {",
  "  return [...list].sort((a, b) => {",
  "    const ta = tier(a)",
  "    const tb = tier(b)",
  "    if (ta !== tb) return ta - tb",
  "    return compareVersions(b, a)",
  "  })",
  "}",
  "",
  "// 选出要安装的 dsh 版本。",
  "//   range  插件声明的 dsh 范围（'' 表示没有声明 -> 跟随 latest 标签）",
  "//   latest dist-tags.latest（range 为空时作为上界，避免越到更新的频道）",
  "//   skip   逗号分隔的排除列表",
  "//   below  只接受严格低于此版本（回滚用：绝不「回滚」到更新的预发布版）",
  "// 输出：PICK <v> / NONE",
  "function cmdPick(versionsPath, enginesPath, nodeVersion, range, latest, skip, below) {",
  "  const all = readJson(versionsPath, [])",
  "  const engines = readJson(enginesPath, {})",
  "  if (!Array.isArray(all) || all.length === 0) {",
  "    process.stdout.write('NONE')",
  "    return",
  "  }",
  "  const excluded = new Set(String(skip || '').split(',').map((s) => s.trim()).filter(Boolean))",
  "  const admits = (v) => {",
  "    if (typeof v !== 'string' || !parse(v) || excluded.has(v)) return false",
  "    // 回滚只往低版本走：装 0.3.0-rc.1 失败时不能「回滚」到更新的 0.3.0-rc.2，",
  "    // 那是未经本机验证的前瞻版本，比失败本身更危险。",
  "    if (below) {",
  "      try {",
  "        if (compareVersions(v, below) >= 0) return false",
  "      } catch {",
  "        return false",
  "      }",
  "    }",
  "    if (range) {",
  "      let ok = false",
  "      try {",
  "        ok = satisfies(v, range)",
  "      } catch {",
  "        ok = false",
  "      }",
  "      if (!ok) return false",
  "    } else if (latest && compareVersions(v, latest) > 0) {",
  "      return false",
  "    }",
  "    const e = engines[v]",
  "    return e === undefined ? true : nodeAdmits(nodeVersion, e)",
  "  }",
  "",
  "  const candidates = all.filter(admits)",
  "  if (candidates.length === 0) {",
  "    process.stdout.write('NONE')",
  "    return",
  "  }",
  "  // 首次安装：优先维护者的 latest 标签（官方认可的当前通道），",
  "  // 它被拒绝时再按稳定性分层往下找。",
  "  if (!below && latest && candidates.includes(latest)) {",
  "    process.stdout.write('PICK ' + latest)",
  "    return",
  "  }",
  "  const [best] = sortByPreference(candidates)",
  "  process.stdout.write('PICK ' + best)",
  "}",
  "",
  "function cmdSat(version, range) {",
  "  let ok = false",
  "  try {",
  "    ok = satisfies(version, range)",
  "  } catch {",
  "    ok = false",
  "  }",
  "  process.stdout.write(ok ? 'yes' : 'no')",
  "}",
  "",
  "// 比较两个版本号，输出 -1/0/1（与 compareVersions 一致）。",
  "function cmdCmp(a, b) {",
  "  let out = 0",
  "  try {",
  "    out = compareVersions(a, b)",
  "  } catch {",
  "    process.stderr.write(`resolver: invalid version: ${a} / ${b}\\n`)",
  "    process.exitCode = 3",
  "    return",
  "  }",
  "  process.stdout.write(String(out < 0 ? -1 : out > 0 ? 1 : 0))",
  "}",
  "",
  "module.exports = {",
  "  satisfies,",
  "  compareVersions,",
  "  sortDesc,",
  "  pluginRange,",
  "  nodeAdmits,",
  "  readJson,",
  "  parse,",
  "  satisfiesFallback,",
  "  tier,",
  "  sortByPreference,",
  "}",
  "",
  "if (require.main === module) {",
  "  const [cmd, ...rest] = process.argv.slice(2)",
  "  let code = 0",
  "  try {",
  "    if (cmd === 'range') process.stdout.write(pluginRange(readJson(rest[0], null)))",
  "    else if (cmd === 'pick') cmdPick(rest[0], rest[1], rest[2], rest[3] || '', rest[4] || '', rest[5] || '', rest[6] || '')",
  "    else if (cmd === 'packument') code = cmdFromPackument(rest[0], rest[1], rest[2])",
  "    else if (cmd === 'sat') cmdSat(rest[0], rest[1] || '')",
  "    else if (cmd === 'cmp') cmdCmp(rest[0], rest[1] || '')",
  "    else {",
  "      process.stderr.write(`unknown command: ${cmd}\\n`)",
  "      code = 2",
  "    }",
  "  } catch (err) {",
  "    process.stderr.write(`resolver: ${err && err.message ? err.message : err}\\n`)",
  "    code = 3",
  "  }",
  "  process.exitCode = code",
  "}",
].join('\n');

/** 把内嵌解析器写到 dest（每次覆盖），便于单文件部署时使用 */
function awuWriteResolver(dest) {
  try {
    fs.mkdirSync(path.dirname(dest), { recursive: true });
    // 每次覆盖写：只写一次会在脚本升级后继续复用旧解析器，
    // 使新逻辑（如回滚方向）被静默忽略。
    fs.writeFileSync(dest, AWU_RESOLVER_SOURCE + '\n', 'utf8');
    return true;
  } catch {
    return false;
  }
}
// <<< AWU_RESOLVER_END

import { spawn, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

// ---------------------------------------------------------------------------
// 常量与平台映射
// ---------------------------------------------------------------------------

const IS_WIN = process.platform === 'win32';
const HOME = os.homedir();

// 默认安装前缀：~/.local
//   POSIX  : npm --prefix ~/.local -> 可执行文件在 ~/.local/bin
//   Windows: npm --prefix %USERPROFILE%\.local -> .cmd shim 直接落在前缀根目录
const LOCAL_PREFIX = path.join(HOME, '.local');
const LOCAL_BIN = IS_WIN ? LOCAL_PREFIX : path.join(LOCAL_PREFIX, 'bin');
const LOG_DIR = path.join(LOCAL_PREFIX, 'state');
const LOG_FILE = path.join(LOG_DIR, 'weekly-update.log');

// 用户进入本脚本时的原始 PATH。脚本自己会把 LOCAL_BIN / MULTICA_BIN_DIR 前置，
// 事后再看 PATH 永远「正确」，会掩盖用户 shell 仍命中旧 multica 的事实。
const ORIGINAL_PATH = process.env.PATH || '';

const NPM_REGISTRY = 'https://registry.npmmirror.com/';
const PROXY_HTTP = process.env.PROXY_HTTP || 'http://127.0.0.1:7890';
const PROXY_SOCKS = process.env.PROXY_SOCKS || 'socks5://127.0.0.1:7891';
const PROXY_PORT = Number((PROXY_HTTP.match(/:(\d+)\s*$/) || [])[1] || 7890);

const MULTICA_PROFILE = process.env.MULTICA_PROFILE || 'multica';
const MULTICA_SERVER_URL = 'https://mica.os-uat.tcredit.com';
const MULTICA_INSTALL_SH =
  'https://raw.githubusercontent.com/multica-ai/multica/main/scripts/install.sh';
const MULTICA_INSTALL_PS1 =
  'https://raw.githubusercontent.com/multica-ai/multica/main/scripts/install.ps1';
// multica CLI 的落点。官方 install.sh 的 install_cli_binary 先试
// ${MULTICA_BIN_DIR:-/usr/local/bin}：不可写而本机有 sudo 时直接 `sudo mv`，
// 非 root 用户在 cron 或无人值守场景下会永久卡在密码提示（2026-12-15 实测）。
// 所以这里显式指定用户可写目录，绝不让安装器走进 sudo 分支。
const MULTICA_BIN_DIR = IS_WIN
  ? path.join(process.env.USERPROFILE || HOME, '.multica', 'bin')
  : process.env.MULTICA_BIN_DIR || LOCAL_BIN;
const RUNTIME_REPO = 'https://github.com/yujipeng/dsh-multica-runtime';

// dsh 版本策略（2026-12-19 改版，与本目录 bash 脚本一致）：
// 直接装 npm latest，不再按插件 engines.dsh / node 范围挑版本。
// 插件跟不上就改插件（engines.dsh、peers、devDependencies 与代码）。
const DSH_PKG = process.env.DSH_NPM_PACKAGE || '@deepseek-ai/dsh';
const DSH_VERSION = process.env.DSH_VERSION || '';
const DSH_VERSION_TAG = process.env.DSH_VERSION_TAG || 'latest';
const DSH_ALLOW_SCRIPTS = process.env.DSH_ALLOW_SCRIPTS ||
  '@deepseek-ai/dsh-subprocess-local,koffi,node-pty,protobufjs';

// 内存预检阈值（MB）。可用内存低于 MEM_MIN_MB 时警告，低于 MEM_SKIP_MB 时直接跳过
// 本轮升级，避免升级过程被 OOM killer 杀掉。可用环境变量覆盖（测试用）。
const MEM_MIN_MB = Number(process.env.AWU_MEM_MIN_MB || 512);
const MEM_SKIP_MB = Number(process.env.AWU_MEM_SKIP_MB || 128);

const PROXY_KEYS = [
  'https_proxy', 'http_proxy', 'all_proxy',
  'HTTPS_PROXY', 'HTTP_PROXY', 'ALL_PROXY',
  'no_proxy', 'NO_PROXY',
];

// 四个 npm 管理的工具；pkg 与需求 2~5 一致。
//
// 已知取舍（2026-09-23 教训）：dsh 曾用 @next 规避「CLI 旧版 + 子包新版」的混合
// 依赖树（症状：dsh 完整加载 STARTUP_FAILED / cannot create effect on inactive
// context）。现按需求 5 统一使用默认 tag；若该问题复现，runtime 段的
// `dsh --profile multica --list-models` 冒烟会失败，并打印全局 dsh 与本地
// dsh-agent 的版本诊断（两者不在同一 0.1.5.* 频道即说明子包已跑到 CLI 前面），
// 据此判断是否需要临时改回 @next。
// dsh 不在此列：它的版本必须匹配插件 engines.dsh，走 ensureDsh 单独处理
const NPM_TOOLS = [
  { name: 'reasonix', pkg: 'reasonix', timeoutMs: 600000 },
  { name: 'codex', pkg: '@openai/codex', timeoutMs: 600000 },
  // claude 的 bin 真身是 bin/claude.exe，靠 postinstall 落地；npm 11 会拦
  // install scripts，不放行会留下 1KB 占位符（--version 报 native binary
  // not installed）。所以必须显式 --allow-scripts。
  { name: 'claude', pkg: '@anthropic-ai/claude-code', timeoutMs: 600000, allowScripts: '@anthropic-ai/claude-code' },
];

const opts = {
  dryRun: false,
  agents: null,        // Set<string> | null：要更新的 agent；null 表示用默认（dsh）
  agentsGiven: false,  // 是否显式给过 --agents/--all/--only
  existsOnly: false,   // --exists：只更新本机已安装的 agent
  stages: new Set(),   // 附加阶段：runtime / openclaw / hermes / lark / multica
  forceRebuild: false,
  help: false,
  parseError: false,   // 参数解析出错时置 true，main 直接失败退出
};

// 可被 --agents 选择的 agent（顺序即安装顺序；--exists 也按此列表探测）与默认值
const ALL_AGENTS = ['reasonix', 'codex', 'claude', 'dsh', 'openclaw', 'hermes'];
const DEFAULT_AGENTS = ['dsh'];

let failures = 0;
let logWrites = false;
let proxyAvailable = false;
let npmMissingReported = false;

// ---------------------------------------------------------------------------
// 基础工具函数
// ---------------------------------------------------------------------------

function ts() {
  const d = new Date();
  const p = (n) => String(n).padStart(2, '0');
  return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())} ` +
         `${p(d.getHours())}:${p(d.getMinutes())}:${p(d.getSeconds())}`;
}

function log(msg) {
  const line = `[${ts()}] ${msg}`;
  process.stdout.write(line + '\n');
  if (!logWrites) return;
  try {
    fs.appendFileSync(LOG_FILE, line + '\n');
  } catch {
    // 日志目录不可写时不影响主流程
  }
}

function expandHome(p) {
  if (!p) return p;
  if (p === '~') return HOME;
  if (p.startsWith('~/') || p.startsWith('~\\')) return path.join(HOME, p.slice(2));
  return p;
}

function realpathSafe(p) {
  try {
    return fs.realpathSync.native(p);
  } catch {
    try {
      return fs.realpathSync(p);
    } catch {
      return p;
    }
  }
}

function isInside(child, parent) {
  if (!child || !parent) return false;
  const rel = path.relative(path.resolve(parent), path.resolve(child));
  return Boolean(rel) && !rel.startsWith('..') && !path.isAbsolute(rel);
}

function dirHasEntries(p) {
  try {
    return fs.readdirSync(p).length > 0;
  } catch {
    return false;
  }
}

function canWriteDir(dir) {
  try {
    fs.accessSync(dir, fs.constants.W_OK);
    return true;
  } catch {
    return false;
  }
}

/** 默认执行环境：剔除所有代理变量，保证「默认直连」 */
function baseEnv() {
  const env = { ...process.env };
  for (const key of PROXY_KEYS) delete env[key];
  return env;
}

/** 代理环境：仅注入到子进程，不修改 process.env */
function proxyEnv() {
  return {
    ...baseEnv(),
    https_proxy: PROXY_HTTP,
    http_proxy: PROXY_HTTP,
    all_proxy: PROXY_SOCKS,
    HTTPS_PROXY: PROXY_HTTP,
    HTTP_PROXY: PROXY_HTTP,
    ALL_PROXY: PROXY_SOCKS,
  };
}

function firstLine(text) {
  return String(text || '').trim().split(/\r?\n/)[0].trim();
}

function cmdLine(cmd, args = []) {
  const quote = (a) => (/[\s"]/.test(a) ? JSON.stringify(a) : a);
  return [cmd, ...args].map(quote).join(' ');
}

// ---------------------------------------------------------------------------
// PATH 探测（which 自实现，跨平台）
// ---------------------------------------------------------------------------

function isExecutableFile(p) {
  try {
    const st = fs.statSync(p);
    if (!st.isFile()) return false;
    if (!IS_WIN) fs.accessSync(p, fs.constants.X_OK);
    return true;
  } catch {
    return false;
  }
}

function binExtensions() {
  if (!IS_WIN) return [''];
  const fromEnv = (process.env.PATHEXT || '.COM;.EXE;.BAT;.CMD').split(';').filter(Boolean);
  // 空扩展名放最后，兼容无后缀的 sh 风格 shim
  return [...fromEnv, ''];
}

/** 在 PATH 中查找命令，返回绝对路径或 null */
function which(cmd) {
  if (!cmd) return null;
  if (path.isAbsolute(cmd)) return isExecutableFile(cmd) ? cmd : null;
  const dirs = (process.env.PATH || '').split(path.delimiter).filter(Boolean);
  const exts = binExtensions();
  for (const dir of dirs) {
    for (const ext of exts) {
      const candidate = path.join(dir, cmd + ext);
      if (isExecutableFile(candidate)) return candidate;
    }
  }
  return null;
}

/**
 * 保证 ~/.local/bin（Windows 为 ~/.local）在 PATH 最前，便于命中用户目录版。
 * 交互 shell 里该目录常排在 PATH 靠后（在 Homebrew 之后），只判断「是否包含」
 * 不会把它前置，于是脚本内命中的仍是旧位置那份——必须真的挪到最前。
 */
function ensureLocalBinOnPath() {
  const dirs = (process.env.PATH || '').split(path.delimiter).filter((d) => d && path.resolve(d) !== path.resolve(LOCAL_BIN));
  process.env.PATH = [LOCAL_BIN, ...dirs].join(path.delimiter);
}

/**
 * 安装器把二进制放进 MULTICA_BIN_DIR；用户自定义该目录时它可能不在 PATH 上，
 * 紧接着的 which('multica') 会误判为「装完找不到命令」。
 */
function ensureMulticaBinOnPath() {
  const normalized = (dir) => IS_WIN ? path.resolve(dir).toLowerCase() : path.resolve(dir);
  const dirs = (process.env.PATH || '').split(path.delimiter)
    .filter((dir) => dir && normalized(dir) !== normalized(MULTICA_BIN_DIR));
  process.env.PATH = [MULTICA_BIN_DIR, ...dirs].join(path.delimiter);
}

// ---------------------------------------------------------------------------
// 进程执行：超时、输出 tee、Windows .cmd 支持
// ---------------------------------------------------------------------------

function winQuote(arg) {
  return /[\s"]/.test(arg) ? `"${arg.replace(/"/g, '\\"')}"` : arg;
}

function spawnArgsFor(cmd, args) {
  if (IS_WIN && !path.isAbsolute(cmd) && !path.extname(cmd)) cmd = which(cmd) || cmd;
  if (IS_WIN && /\.(cmd|bat)$/i.test(cmd)) {
    const comspec = process.env.ComSpec || 'cmd.exe';
    const line = [winQuote(cmd), ...args.map(winQuote)].join(' ');
    return [comspec, ['/d', '/s', '/c', line]];
  }
  return [cmd, args];
}

function killTree(child, hard = false) {
  if (!child || !child.pid) return;
  try {
    if (IS_WIN) {
      spawnSync('taskkill', ['/pid', String(child.pid), '/T', '/F'], {
        windowsHide: true,
        stdio: 'ignore',
        timeout: 2000,
      });
    } else {
      process.kill(-child.pid, hard ? 'SIGKILL' : 'SIGTERM');
    }
  } catch {
    try {
      child.kill(hard ? 'SIGKILL' : 'SIGTERM');
    } catch {
      // 进程已退出
    }
  }
}

/**
 * 异步执行命令。
 * @returns {Promise<{code:number, stdout:string, stderr:string, timedOut?:boolean, signal?:string|null, skipped?:boolean}>}
 */
function run(cmd, args = [], options = {}) {
  const {
    timeoutMs = 600000,
    env,
    cwd,
    capture = false,
    stdin = 'inherit',
  } = options;

  const printable = cmdLine(cmd, args);
  if (opts.dryRun) {
    log(`[dry-run] ${printable}`);
    return Promise.resolve({ code: 0, stdout: '', stderr: '', skipped: true });
  }

  log(`$ ${printable}`);
  return new Promise((resolve) => {
    let stdout = '';
    let stderr = '';
    let timedOut = false;
    let signal = null;
    let settled = false;

    const [realCmd, realArgs] = spawnArgsFor(cmd, args);
    let child;
    try {
      child = spawn(realCmd, realArgs, {
        cwd,
        env: env || baseEnv(),
        stdio: [stdin, 'pipe', 'pipe'],
        windowsHide: true,
        // POSIX 用独立进程组，超时可整组杀掉（npm/pnpm 会派生孙进程）
        detached: !IS_WIN,
      });
    } catch (err) {
      resolve({ code: -1, stdout: '', stderr: err.message });
      return;
    }

    const tee = (chunk, isErr) => {
      const text = chunk.toString();
      if (isErr) stderr += text;
      else stdout += text;
      if (!capture) (isErr ? process.stderr : process.stdout).write(text);
      if (!logWrites) return;
      try {
        fs.appendFileSync(LOG_FILE, text);
      } catch {
        // 忽略日志写失败
      }
    };

    child.stdout.on('data', (c) => tee(c, false));
    child.stderr.on('data', (c) => tee(c, true));

    let timer = null;
    if (timeoutMs > 0) {
      timer = setTimeout(() => {
        timedOut = true;
        killTree(child);
        // 等宽限期再结束，以免先退出的首进程掩盖仍在运行的子进程。
        setTimeout(() => {
          killTree(child, true);
          child.stdout.destroy();
          child.stderr.destroy();
          child.unref();
          finish(-1);
        }, 2000);
      }, timeoutMs);
    }

    const finish = (code, err) => {
      if (settled) return;
      settled = true;
      if (timer) clearTimeout(timer);
      if (err && !stderr) stderr = err.message;
      if (timedOut) {
        // 124 = 超时（脚本/watchdog 主动 SIGTERM 后宽限 SIGKILL）
        log(`!! 命令超时(${timeoutMs}ms): ${printable}`);
        resolve({ code: 124, stdout, stderr, timedOut, signal: null });
        return;
      }
      if (signal === 'SIGKILL') {
        // 137 = 被 SIGKILL 杀掉，最可能是内核 OOM killer（被 timeout 主动
        // SIGKILL 时 timedOut 已为真，不会走到这里）。
        log(`!! 命令被 SIGKILL 杀掉（疑似 OOM，请检查系统日志，如 \`dmesg | grep -i kprocess\`）: ${printable}`);
        if (!/OOM|out of memory|killed/i.test(stderr)) {
          log('   如果这是本轮更新主动超时所致，忽略本条；否则大概率是内存不足，见上条 dmesg 提示');
        }
      }
      // 超时视为失败：部分 CLI 捕获 SIGTERM 后会以 0 退出，不能只看 close code
      resolve({ code, stdout, stderr, timedOut, signal });
    };

    child.on('error', (err) => { if (!timedOut) finish(-1, err); });
    child.on('close', (code, sig) => {
      signal = sig || null;
      if (!timedOut) {
        // 保留信号退出码（128+n）：SIGKILL=137 与超时 124 必须可区分。
        if (code !== null) {
          finish(code);
        } else if (signal === 'SIGKILL') {
          finish(137);
        } else {
          finish(-1);
        }
      }
    });
  });
}

/** 同步执行（仅用于读取版本/prefix 等短命令） */
function syncRun(cmd, args = [], timeoutMs = 15000) {
  const [realCmd, realArgs] = spawnArgsFor(cmd, args);
  const r = spawnSync(realCmd, realArgs, {
    encoding: 'utf8',
    timeout: timeoutMs,
    killSignal: 'SIGKILL',
    env: baseEnv(),
    windowsHide: true,
  });
  return {
    code: r.status === null ? -1 : r.status,
    stdout: r.stdout || '',
    stderr: r.stderr || '',
  };
}

// ---------------------------------------------------------------------------
// 代理探测 + 网络重试
// ---------------------------------------------------------------------------

function probePort(port, timeoutMs = 800) {
  return new Promise((resolve) => {
    let done = false;
    const finish = (ok) => {
      if (done) return;
      done = true;
      socket.destroy();
      resolve(ok);
    };
    const socket = net.connect({ host: '127.0.0.1', port });
    socket.setTimeout(timeoutMs);
    socket.once('connect', () => finish(true));
    socket.once('timeout', () => finish(false));
    socket.once('error', () => finish(false));
  });
}

async function detectProxy() {
  proxyAvailable = await probePort(PROXY_PORT);
  log(proxyAvailable
    ? `==> 代理可用: ${PROXY_HTTP}（默认直连，网络步骤失败时才使用）`
    : `==> 代理不可达: ${PROXY_HTTP}（全部直连）`);
  return proxyAvailable;
}

/** 是否是网络类错误：只有网络问题才值得换代理重试。
 *  EEXIST（旧文件占着目标路径）、EACCES、EBADENGINE 都是纯本地问题，换代理
 *  只会再等一遍、拿到同样错误，还把日志引向「网络问题」的错误方向。
 *  超时（timedOut）等同「等不到响应」，视为网络问题。 */
const NET_ERROR_RE = /ETIMEDOUT|ECONNREFUSED|ECONNRESET|ECONNABORTED|EPROTO|ENOTFOUND|EAI_AGAIN|EHOSTUNREACH|ENETUNREACH|ERR_SOCKET|ERR_SSL|getaddrinfo|socket hang up|connection refused|connection timed out|timed out|timeout was reached|operation timed out|could not resolve host|couldn.t resolve host|temporary failure in name resolution|name or service not known|no such host|failed to connect|connect to .* failed|network error|network timeout|request to .* failed|certificate|TLS handshake|SSL_ERROR|SSL_connect|LibreSSL|(^|[^0-9])(429|502|503|504)([^0-9]|$)/i;

function isNetworkFailure(result) {
  if (!result) return false;
  if (result.timedOut) return true;
  return NET_ERROR_RE.test(`${result.stdout || ''}\n${result.stderr || ''}`);
}

/**
 * 网络步骤按需代理：先直连；失败原因确实与网络有关且代理可用时才重试一次。
 * fn 接收一个 env，用于传给 run()。
 */
async function withProxyRetry(fn, label) {
  const first = await fn(baseEnv());
  if (first.code === 0) return first;
  // 超时（124）后不重跑有副作用的命令：脱离进程组的第三方子进程可能仍在写入。
  // SIGKILL（137，疑似 OOM）重试同样只会再触发一次 OOM，不换代理。
  if (first.timedOut || first.code === 124 || first.code === 137) return first;

  if (!isNetworkFailure(first)) {
    log(`!! ${label} 失败(退出码 ${first.code})，输出中没有网络错误特征` +
        `（多为本地问题：权限/文件占用/版本约束），不换代理重试`);
    return first;
  }

  if (!proxyAvailable) {
    log(`!! ${label} 直连失败，且无可用代理，跳过重试`);
    return first;
  }

  log(`!! ${label} 直连失败，改用代理 ${PROXY_HTTP} 重试一次`);
  const second = await fn(proxyEnv());
  if (second.code !== 0) log(`!! ${label} 带代理重试仍失败`);
  return second;
}

// ---------------------------------------------------------------------------
// 版本读取
// ---------------------------------------------------------------------------

function versionOf(name) {
  const bin = name && (path.isAbsolute(name) || name.includes(path.sep)) ? name : which(name);
  if (!bin) return null;
  const r = syncRun(bin, ['--version'], 20000);
  const out = firstLine(r.stdout) || firstLine(r.stderr);
  return out || null;
}

/** 从 --version 输出里抽出三段式 semver（含预发布后缀）。 */
function semverOf(text) {
  const m = String(text || '').match(/\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?/);
  return m ? m[0] : null;
}

/**
 * 用解析器比较两个版本。返回负数/0/正数（同 resolver.compareVersions 语义）。
 * 解析器不可用时退回逐段数值比较（不比较预发布，保守判定「不相等」）。
 */
function compareVersionsSafe(a, b) {
  if (!a || !b) return null;
  const rp = resolverPath();
  if (rp) {
    const r = syncRun(process.execPath, [rp, 'cmp', a, b], 20000);
    if (r.code === 0 && /^-?\d+$/.test(firstLine(r.stdout))) return Number(firstLine(r.stdout));
  }
  const pa = a.split(/[-+]/)[0].split('.').map(Number);
  const pb = b.split(/[-+]/)[0].split('.').map(Number);
  for (let i = 0; i < 3; i += 1) {
    const x = pa[i] || 0;
    const y = pb[i] || 0;
    if (x !== y) return x < y ? -1 : 1;
  }
  return 0;
}

// ---------------------------------------------------------------------------
// 内存预检
// ---------------------------------------------------------------------------

/** 读取系统可用内存（MB）。跨平台尽力而为，读不到返回 null。 */
function availableMemoryMb() {
  try {
    if (IS_WIN) return null;
    if (process.platform === 'darwin') {
      // vm_stat 不在 PATH 上（如受限的测试环境）时无法读取，返回 null 而非 0。
      if (!which('vm_stat')) return null;
      // vm_stat 页大小 4096；用「空闲 + 非活跃 + 文件缓存」近似可回收内存。
      const r = syncRun('vm_stat', [], 10000);
      const out = r.stdout || '';
      if (!out.trim() || r.code !== 0) return null;
      const g = (name) => {
        const m = new RegExp(`^${name}:\\s+(\\d+)\\.?`, 'm').exec(out);
        return m ? Number(m[1]) : 0;
      };
      const pages = g('Pages free') + g('Pages inactive') + g('Pages speculative');
      if (pages === 0) return null;
      return Math.floor((pages * 4096) / (1024 * 1024));
    }
    // Linux：直接读 /proc/meminfo 的 MemAvailable（内核给出的可靠值）。
    const text = fs.readFileSync('/proc/meminfo', 'utf8');
    const m = /^MemAvailable:\s+(\d+)\s+kB/m.exec(text);
    return m ? Math.floor(Number(m[1]) / 1024) : null;
  } catch {
    return null;
  }
}

/**
 * 升级前内存预检。返回 0（可继续）/1（警告后继续）/2（跳过）。
 * 可用内存读不到时不阻断（无法判断时不做多余假设）。
 */
function memoryPrecheck() {
  if (opts.dryRun || IS_WIN) return 0;
  const avail = availableMemoryMb();
  if (avail === null) return 0;
  if (avail < MEM_SKIP_MB) {
    log(`!! 可用内存仅 ${avail}MB（< ${MEM_SKIP_MB}MB），本轮升级跳过以避免 OOM`);
    return 2;
  }
  if (avail < MEM_MIN_MB) {
    log(`!! 可用内存仅 ${avail}MB（< ${MEM_MIN_MB}MB），升级可能被 OOM 杀掉，继续但请留意`);
    return 1;
  }
  log(`==> 可用内存 ${avail}MB，满足预检阈值（>= ${MEM_MIN_MB}MB）`);
  return 0;
}

// ---------------------------------------------------------------------------
// 参数与环境诊断
// ---------------------------------------------------------------------------

function printHelp() {
  const text = `用法: node agent-weekly-update.mjs [选项]

选项:
  --agents <列表>    要更新哪些 agent，逗号分隔: reasonix,codex,claude,dsh,openclaw,hermes
                     默认 dsh；all 表示全部。dsh 会自动带上插件重建（runtime）
  --all              等价于 --agents all（全部 agent + runtime + lark-cli + multica CLI）
  --exists           只更新本机已安装的 agent（检测 reasonix/codex/claude/dsh/openclaw/hermes）
  --dry-run          只打印将要执行的命令与目标前缀，不做任何修改
  --force-rebuild    强制重装 dsh-multica-runtime 依赖并重新 build
  --help, -h         显示本帮助

阶段顺序: reasonix -> codex -> claude -> dsh -> runtime -> openclaw -> hermes -> lark-cli -> multica -> daemon restart
附加阶段（可与 --agents 混写）: runtime / openclaw / hermes / lark / multica；--all 会全部包含
所选阶段全部通过后，才启动或重启 multica daemon 并检查运行状态
日志文件: ${LOG_FILE}

示例:
  node ${path.resolve(process.argv[1] || '')}                       # 只更新 dsh + runtime
  node ${path.resolve(process.argv[1] || '')} --all                 # 更新全部
  node ${path.resolve(process.argv[1] || '')} --agents codex,claude
  node ${path.resolve(process.argv[1] || '')} --exists              # 只更新已安装的 agent

调度示例:
  macOS/Linux: 30 2 * * * /usr/bin/env node ${path.resolve(process.argv[1] || '')} --all
  Windows    : schtasks /create /tn AgentWeeklyUpdate /tr "node ${path.resolve(process.argv[1] || '')} --all" /sc daily /st 02:30
`;
  process.stdout.write(text);
}

function parseArgs(argv) {
  const setAgents = (value) => {
    if (!value || String(value).trim() === '') {
      log('!! 需要一个非空的 agent 列表（逗号分隔）');
      opts.parseError = true;
      return;
    }
    const list = String(value || '')
      .split(',')
      .map((s) => s.trim())
      .filter(Boolean);
    if (list.length === 0) {
      log('!! 需要一个非空的 agent 列表（逗号分隔）');
      opts.parseError = true;
      return;
    }
    opts.agentsGiven = true;
    opts.agents = new Set(list);
  };

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === '--dry-run') {
      opts.dryRun = true;
    } else if (arg === '--force-rebuild') {
      opts.forceRebuild = true;
    } else if (arg === '--help' || arg === '-h') {
      opts.help = true;
    } else if (arg === '--agents') {
      const next = argv[i + 1];
      if (next === undefined || next === '' || next.startsWith('-')) {
        log('!! --agents 需要一个非空的 agent 列表（逗号分隔）');
        opts.parseError = true;
      } else {
        setAgents(next);
        i += 1;
      }
    } else if (arg.startsWith('--agents=')) {
      setAgents(arg.slice('--agents='.length));
    } else if (arg === '--all') {
      setAgents('all');
    } else if (arg === '--exists') {
      opts.existsOnly = true;
    // --only 是旧参数名，保留兼容：同样可选 agent 名，另支持 runtime/multica/npm
    } else if (arg === '--only') {
      const next = argv[i + 1];
      if (next === undefined || next === '' || next.startsWith('-')) {
        log('!! --only 需要一个非空的 agent/阶段名');
        opts.parseError = true;
      } else {
        setAgents(next);
        i += 1;
      }
    } else if (arg.startsWith('--only=')) {
      setAgents(arg.slice('--only='.length));
    } else {
      log(`!! 未知参数: ${arg}（使用 --help 查看用法）`);
      opts.parseError = true;
    }
  }
  // --exists 是独立模式，与显式选择混用会让 --all 被静默忽略，必须报错
  if (opts.existsOnly && opts.agentsGiven) {
    log('!! --exists 不能与 --agents/--only/--all 同时使用');
    opts.parseError = true;
  }
}

/**
 * 把 --agents 归一化成「要更新的 agent 集合」+「附加阶段」。
 * 返回 false 表示给了未知名字（调用方应中止）。
 */
function resolveSelection() {
  if (opts.existsOnly && opts.agentsGiven) {
    log('!! --exists 不能与 --agents/--only/--all 同时使用');
    return false;
  }
  // --exists：只更新本机已安装的 agent，选到 dsh 就附带 runtime。
  // resolveSelection 在 ensureLocalBinOnPath 之前执行，所以显式检查 LOCAL_BIN。
  if (opts.existsOnly) {
    const found = ALL_AGENTS.filter((name) =>
      Boolean(which(name)) || isExecutableFile(localBinFor(name)));
    if (found.length > 0) {
      log(`==> --exists 检测到已安装的 agent: ${found.join(' ')}`);
    } else {
      log('==> --exists 未检测到任何已安装的 agent');
    }
    opts.selectedAgents = found;
    opts.stages = new Set();
    deriveStages(found, opts.stages);
    return true;
  }

  if (!opts.agentsGiven || !opts.agents || opts.agents.size === 0) {
    opts.selectedAgents = [...DEFAULT_AGENTS];
    opts.stages = new Set(['runtime']);
    return true;
  }

  const wanted = new Set();
  const stages = new Set();
  const bad = [];
  let wantAll = false;

  for (const tok of opts.agents) {
    if (tok === 'all' || tok === 'npm') {
      wantAll = true;
    } else if (tok === 'runtime' || tok === 'multica' || tok === 'lark' || tok === 'lark-cli') {
      stages.add(tok === 'lark-cli' ? 'lark' : tok);
    } else if (ALL_AGENTS.includes(tok)) {
      wanted.add(tok);
    } else {
      bad.push(tok);
    }
  }

  if (bad.length > 0) {
    log(`!! 未知 agent: ${bad.join(' ')}（可选: ${ALL_AGENTS.join(' ')} all）`);
    return false;
  }

  if (wantAll) {
    for (const a of ALL_AGENTS) wanted.add(a);
    stages.add('runtime');
    stages.add('lark');
    stages.add('multica');
  }

  opts.selectedAgents = ALL_AGENTS.filter((a) => wanted.has(a));
  // 由选中的 agent 反推必须执行的阶段：
  //   dsh -> runtime；openclaw -> openclaw；hermes -> hermes。
  deriveStages(opts.selectedAgents, stages);
  opts.stages = stages;
  return true;
}

/** 由选中的 agent 反推附加阶段（openclaw/hermes 也是 stage，由 main 按顺序调用） */
function deriveStages(agents, stages) {
  if (agents.includes('dsh')) stages.add('runtime');
  if (agents.includes('openclaw')) stages.add('openclaw');
  if (agents.includes('hermes')) stages.add('hermes');
}

/** 附加阶段（runtime / openclaw / hermes / lark / multica）是否选中 */
function selectedStage(stage) {
  return opts.stages.has(stage);
}

function selectedTool(toolName) {
  return opts.selectedAgents.includes(toolName);
}

let cachedGlobalPrefix;

function getNpmGlobalPrefix(force = false) {
  if (!force && cachedGlobalPrefix !== undefined) return cachedGlobalPrefix;
  const npm = which('npm');
  if (!npm) {
    cachedGlobalPrefix = null;
    return null;
  }
  const r = syncRun(npm, ['prefix', '-g'], 20000);
  const line = r.code === 0
    ? String(r.stdout).trim().split(/\r?\n/).filter(Boolean).pop()
    : '';
  cachedGlobalPrefix = line ? path.resolve(line) : null;
  return cachedGlobalPrefix;
}

async function diagnose() {
  log('==> 环境诊断');
  const major = Number(String(process.versions.node).split('.')[0]);
  log(`    平台: ${process.platform}/${process.arch} | node ${process.versions.node}`);
  if (major < 18) {
    log('!! 需要 Node.js >= 18，当前版本过低，退出');
    process.exit(1);
  }

  const npm = which('npm');
  log(`    npm: ${npm ? `${npm} (${firstLine(syncRun(npm, ['-v'], 20000).stdout)})` : '未找到'}`);
  log(`    npm 全局 prefix: ${getNpmGlobalPrefix() || '未知'}`);
  log(`    git: ${which('git') || '未找到'}`);
  log(`    pnpm: ${which('pnpm') || '未找到'}`);
  log(`    安装前缀: ${LOCAL_PREFIX}`);

  for (const tool of NPM_TOOLS) {
    const bin = which(tool.name);
    if (!bin) {
      log(`    ${tool.name}: 未安装`);
    } else {
      const ver = versionOf(tool.name);
      log(`    ${tool.name}: ${realpathSafe(bin)}${ver ? ` (${ver})` : ''}`);
    }
  }

  const lark = which('lark-cli');
  const larkVer = lark ? larkCliVersion() : null;
  log(`    lark-cli: ${lark ? `${realpathSafe(lark)}${larkVer ? ` (${larkVer})` : ''}` : '未安装'}`);

  for (const extra of [
    { name: 'openclaw', version: openclawVersion() },
    { name: 'hermes', version: hermesVersion() },
  ]) {
    const bin = which(extra.name);
    log(`    ${extra.name}: ${bin ? `${realpathSafe(bin)}${extra.version ? ` (${extra.version})` : ''}` : '未安装'}`);
  }

  const multica = which('multica');
  log(`    multica: ${multica ? `${realpathSafe(multica)}${versionOf('multica') ? ` (${versionOf('multica')})` : ''}` : '未安装'}`);

  if (!npm) {
    log('!! 未找到 npm：npm 工具、pnpm 与 multica 的安装步骤将无法执行');
  }
  if (!which('git')) {
    log('!! 未找到 git：dsh-multica-runtime 不存在时无法 clone');
  }
}

// ---------------------------------------------------------------------------
// npm 工具：按需安装 / 原地升级 / 接管命令路径（需求 1.1、2~5）
// ---------------------------------------------------------------------------

function npmGlobalNodeModules(prefix) {
  return IS_WIN ? path.join(prefix, 'node_modules') : path.join(prefix, 'lib', 'node_modules');
}

/**
 * 清理 npm 安装中途残留的「staging」目录与断链，消除 ENOTEMPTY 死循环。
 *
 * 根因：npm 全局安装时会先在 `$prefix/lib/node_modules/<scope>/` 下建一个
 * `.name-<8位随机>` 临时目录，装完再 rename 成正式目录。若中途失败/被杀，
 * 会留下这些 `.name-*` 目录；下一次 `npm install` 试图复用同名目录时目录非空
 * → ENOTEMPTY，重试又产生新的残留，形成死循环。断掉的 `.name-*` 符号链接
 * 也会让 npm 的 rename 失败。这里把这些残留清掉，只处理本包名的 staging。
 */
function cleanupNpmStaging(prefix, pkg) {
  if (!prefix || !pkg || opts.dryRun) return 0;
  const scopeMatch = /^(@[^/]+)\/(.+)$/.exec(pkg);
  const scope = scopeMatch ? scopeMatch[1] : null;
  const name = scopeMatch ? scopeMatch[2] : pkg;
  // 无 scope：staging 目录直接在 node_modules 根下（`.name-*`）。
  // 有 scope：在 `node_modules/<scope>/` 下（`.name-*`）。
  const base = scope ? path.join(npmGlobalNodeModules(prefix), scope) : npmGlobalNodeModules(prefix);
  const pattern = new RegExp(`^\\.${escapeRegExp(name)}-`);
  let cleaned = 0;

  let entries;
  try {
    entries = fs.readdirSync(base, { withFileTypes: true });
  } catch {
    return 0;
  }
  for (const ent of entries) {
    if (!pattern.test(ent.name)) continue;
    const full = path.join(base, ent.name);
    // 断链（dangling symlink）与残留目录都算 staging 垃圾，直接删除。
    // 只删 .name-* 这一种，绝不碰正式目录或其它包。
    try {
      const st = fs.lstatSync(full);
      if (st.isDirectory() || st.isSymbolicLink()) {
        if (st.isSymbolicLink() && fs.existsSync(full)) {
          // 指向真实存在的符号链接不是断链，跳过（可能是用户手工链接）
          continue;
        }
        fs.rmSync(full, { recursive: true, force: true });
        cleaned += 1;
        log(`==> 清理 npm staging 残留: ${full}`);
      }
    } catch {
      // 无法判断/删除就跳过，绝不因此中断主流程
    }
  }
  return cleaned;
}

function escapeRegExp(s) {
  return String(s).replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

function sameBinPath(a, b) {
  const canonical = (p) => path.join(realpathSafe(path.resolve(path.dirname(p))), path.basename(p));
  return path.relative(canonical(a), canonical(b)) === '';
}

function isNpmManaged(bin, prefix, pkg) {
  if (!bin || !prefix) return false;
  const pkgDir = path.join(npmGlobalNodeModules(prefix), pkg || '');
  if (isInside(realpathSafe(bin), realpathSafe(pkgDir))) return true;
  if (!IS_WIN || path.relative(realpathSafe(path.dirname(bin)), realpathSafe(prefix)) !== '') return false;

  // Windows 的 npm bin 是 shim 而不是指向 node_modules 的软链。
  try {
    if (!fs.lstatSync(bin).isFile()) return false;
    const shim = fs.readFileSync(bin, 'utf8').replace(/\\/g, '/').toLowerCase();
    const modulePath = pkg ? `${pkg.toLowerCase()}/` : '';
    return ['%dp0%/', '%~dp0/', '$basedir/'].some((root) => shim.includes(`${root}node_modules/${modulePath}`));
  } catch {
    return false;
  }
}

/** 默认安装前缀下，该工具的可执行文件落点 */
function localBinFor(name) {
  return path.resolve(LOCAL_BIN, IS_WIN ? `${name}.cmd` : name);
}

/**
 * 找出某个真实路径所属的 npm 全局 prefix。
 * 不能只用 npm prefix -g：它只报告「当前」全局前缀，而包可能是用 --prefix
 * 装进另一个（比如 Homebrew 的 /opt/homebrew）前缀的。
 */
function npmPrefixOfPath(real) {
  if (!real) return null;
  const marker = `${path.sep}lib${path.sep}node_modules${path.sep}`;
  const idx = real.indexOf(marker);
  return idx > 0 ? real.slice(0, idx) : null;
}

/**
 * 决定安装方式（2026-12-15 用户要求：一律装到 ~/.local）：
 *   fresh   未安装          -> 直接装到 ~/.local
 *   local   已在 ~/.local   -> 原地升级（唯一允许 in-place 的情形）
 *   migrate 装在别处        -> 先安装并校验 ~/.local，再处理旧位置
 *
 * 为什么不跟着原 prefix 原地升级：多份并存时「哪份在跑」由 PATH 决定。实测机器
 * 上 /opt/homebrew/bin 排在 ~/.local/bin 之前，装进 ~/.local 的新版根本不会被
 * command -v 命中——日志显示升级成功，用户跑的还是旧二进制。
 */
function decideInstallPlan(name, pkg) {
  // 脚本已把 $LOCAL_BIN 前置，which() 总是命中 ~/.local 那份；而用户 shell 仍按
  // 进入脚本时的 ORIGINAL_PATH 查找。两份并存且用户 PATH 先命中别处（如
  // /opt/homebrew/bin 排在 ~/.local/bin 之前）时，必须把用户实际命中的那份当作
  // 当前安装并按 migrate 处理，否则只更新 ~/.local 会被旧副本遮蔽、永远清不掉。
  const existing = userPathHit(name) || which(name);
  const real = existing ? realpathSafe(existing) : null;
  const globalPrefix = opts.dryRun ? null : getNpmGlobalPrefix();
  if (!existing) {
    return { mode: 'fresh', prefix: LOCAL_PREFIX, existing: null, real: null, globalPrefix, oldPrefix: null };
  }

  // 已经在 ~/.local 里：原地升级，不动位置
  if (isNpmManaged(existing, LOCAL_PREFIX, pkg)) {
    return { mode: 'local', prefix: LOCAL_PREFIX, existing, real, globalPrefix, oldPrefix: null };
  }

  // 装在别的 npm prefix（Homebrew / 自定义前缀）：记下来，稍后卸载
  const oldPrefix = [npmPrefixOfPath(real), globalPrefix, IS_WIN ? path.dirname(existing) : null]
    .find((prefix) => isNpmManaged(existing, prefix, pkg)) || null;

  return { mode: 'migrate', prefix: LOCAL_PREFIX, existing, real, globalPrefix, oldPrefix };
}

/**
 * 从旧前缀卸载某个全局包。返回 true 表示「已经不在那里了」。
 * 前缀多由包管理器（Homebrew）拥有，普通用户写不了：这时不硬来，
 * 提示用户手工 sudo npm uninstall，绝不自动提权。
 */
async function uninstallNpmPkg(pkg, prefix) {
  if (!prefix) return true;
  if (opts.dryRun) {
    log(`[dry-run] npm uninstall -g ${pkg} --prefix=${prefix}`);
    return true;
  }
  const binDir = IS_WIN ? prefix : path.join(prefix, 'bin');
  if (!canWriteDir(npmGlobalNodeModules(prefix)) && !canWriteDir(binDir)) {
    log(`!! 无法写旧前缀 ${prefix}（多由 Homebrew 拥有），跳过自动卸载 ${pkg}`);
    log(`   请手工执行：sudo npm uninstall -g ${pkg} --prefix=${prefix}`);
    return false;
  }
  const npm = which('npm');
  if (!npm) return false;
  const r = await run(npm, ['uninstall', '-g', pkg, `--prefix=${prefix}`], {
    env: baseEnv(),
    timeoutMs: 300000,
    capture: true,
  });
  return r.code === 0;
}

/**
 * 列出某命令在 PATH（脚本内的 + 进入脚本时的原始 PATH）上的所有副本，
 * 解析真身并去重。
 *
 * 为什么要看 ORIGINAL_PATH：脚本会把 $LOCAL_BIN 前置，事后只看当前 PATH
 * 永远「正确」，而用户的交互 shell / cron / daemon 派生进程仍按原顺序找命令。
 */
function allCmdCopies(name) {
  const dirs = [...(process.env.PATH || '').split(path.delimiter),
    ...ORIGINAL_PATH.split(path.delimiter)].filter(Boolean);
  const exts = binExtensions();
  const seenDir = new Set();
  const seen = new Set();
  const out = [];
  for (const dir of dirs) {
    const key = IS_WIN ? dir.toLowerCase() : dir;
    if (seenDir.has(key)) continue;
    seenDir.add(key);
    for (const ext of exts) {
      const candidate = path.join(dir, name + ext);
      let exists = false;
      try {
        fs.lstatSync(candidate);
        exists = true;
      } catch {
        // 不存在，跳过
      }
      if (!exists) continue;
      const real = realpathSafe(candidate);
      const rkey = IS_WIN ? real.toLowerCase() : real;
      if (seen.has(rkey)) continue;
      seen.add(rkey);
      out.push(real);
    }
  }
  return out;
}

/**
 * 核对「除了 ~/.local 那份，PATH 上还有没有别的副本」。
 *
 * verifyToolInLocal 只看 PATH 命中的那一份，而脚本自己前置了 $LOCAL_BIN，
 * 所以它通过并不代表用户侧也通过。实测 lark-cli 两份并存且版本不同
 * （~/.local 1.0.101 / /usr/local 1.0.48，后者 owner 为 nobody 卸不掉）：
 * 脚本日志报升级成功，实际用户跑的还是旧版。这类残留只打一行 log 会被当噪音
 * 忽略，所以按硬失败记账，并给出逐条可粘贴的清理命令。
 * 不在 PATH 上的残留检测不到，但也影响不到「谁在跑」，可以不管。
 */
function warnShadowCopies(name) {
  if (opts.dryRun) return;
  const want = realpathSafe(localBinFor(name));
  const shadows = allCmdCopies(name).filter((p) => p !== want);
  // 判定只看用户 shell 实际会命中哪份：ORIGINAL_PATH 上排在前面的才算真遮蔽，
  // 排在 ~/.local 后面的副本用户根本不会跑到，只提示不判失败（避免误报）。
  const hit = userPathHit(name);
  if (!hit) {
    log(`!! ${name}: 进入脚本时的 PATH 没有此命令，请核对调用环境是否包含 ${LOCAL_BIN}`);
    return;
  }
  if (realpathSafe(hit) === want) {
    if (shadows.length === 0) return;
    log(`==> ${name}: 原始 PATH 先命中 ${hit}（~/.local 那份），其余副本不影响执行`);
    for (const p of shadows) log(`     (${p})`);
    return;
  }

  failures += 1;
  log(`!! ${name}: 原始 PATH 先命中 ${hit}，而升级后的命令在 ${localBinFor(name)}`);
  log('   请调整 PATH 优先级，或确认归属后通过原安装器处理旧副本：');
  for (const p of shadows) log(`     ${p}`);
}

/**
 * 用户 shell 实际会命中的命令路径：按进入脚本时的 ORIGINAL_PATH 顺序，
 * 取第一个可执行文件（不含脚本自己前置的 $LOCAL_BIN）。
 */
function userPathHit(name) {
  const exts = binExtensions();
  for (const dir of ORIGINAL_PATH.split(path.delimiter).filter(Boolean)) {
    for (const ext of exts) {
      const candidate = path.join(dir, name + ext);
      if (isExecutableFile(candidate)) return candidate;
    }
  }
  return null;
}

/**
 * 安装后校验：PATH 上实际命中的必须是 ~/.local 里那一份。
 * 不校验就会出现「装在 A、跑的是 B」——脚本说成功，用户是旧版。
 */
function verifyToolInLocal(name, oldPath) {
  if (opts.dryRun) return;
  const hit = which(name);
  const want = localBinFor(name);
  if (!hit) {
    failures += 1;
    log(`!! ${name} 安装后不在 PATH 上`);
    return;
  }
  if (path.resolve(hit) === path.resolve(want)) return;
  if (realpathSafe(hit) === realpathSafe(want)) return;

  // 硬失败：用户要求全部装在 ~/.local，而此刻跑的是别处的副本
  failures += 1;
  log(`!! ${name} 未落在 ${LOCAL_PREFIX}：PATH 命中 ${hit}`);
  if (oldPath && hit === oldPath) {
    log(`   旧位置的副本仍在，可能是 ${LOCAL_BIN} 没排在 ${path.dirname(hit)} 之前`);
  }
  log(`   请把 ${LOCAL_BIN} 前置到 PATH，或删除 ${hit}`);
}

/**
 * 非 npm 安装（原生安装器、Homebrew、standalone）被 npm 版接管：
 * 把原命令路径改指向新装命令，保证 PATH 里实际执行的是新版。
 */
async function takeoverCommand(name, oldPath, target) {
  const newBin = target || localBinFor(name);
  if (!oldPath || path.resolve(oldPath) === path.resolve(newBin)) return;

  const action = `接管 ${name}: ${oldPath} -> ${newBin}`;
  if (opts.dryRun) {
    log(`[dry-run] ${action}`);
    return;
  }

  if (!isExecutableFile(newBin)) {
    log(`!! 新命令不可执行，保留 ${oldPath}`);
    return;
  }
  // 先创建替身再覆盖旧路径；Windows 原生 .exe 不能换成 .cmd 内容。
  if (IS_WIN && !/\.(cmd|bat)$/i.test(oldPath)) {
    log(`!! 未接管 ${oldPath}：不能用批处理 shim 替换此命令，请调整 PATH`);
    return;
  }
  let dir;
  try {
    const st = fs.lstatSync(oldPath);
    if (!st.isFile() && !st.isSymbolicLink()) throw new Error('旧命令不是普通文件或符号链接');
    dir = fs.mkdtempSync(path.join(path.dirname(oldPath), '.weekly-update-'));
    const replacement = path.join(dir, 'replacement');
    if (IS_WIN) fs.writeFileSync(replacement, `@ECHO OFF\r\n"${newBin.replaceAll('%', '%%')}" %*\r\n`, 'utf8');
    else fs.symlinkSync(newBin, replacement);
    try {
      fs.renameSync(replacement, oldPath);
    } catch (err) {
      fs.unlinkSync(replacement);
      throw err;
    }
    log(`==> ${action}`);
  } catch (err) {
    log(`!! 接管失败 ${oldPath}: ${err.message}`);
  } finally {
    if (dir) {
      try { fs.rmdirSync(dir); } catch { /* 保留无法清理的临时目录 */ }
    }
  }
}

function ensureNpmToolUnavailableNotice() {
  if (npmMissingReported) return;
  npmMissingReported = true;
  failures += 1;
  log('!! 未找到 npm：跳过所有 npm 工具');
}

/**
 * 备份目标落点上的非 npm 命令（包括 PATH 看不到的残留/断链），避免 npm EEXIST。
 * 备份在目标同目录下；以 rename 保留原文件类型，不跟随符号链接。
 */
function stashConflictingBin(target, pkg, prefix, backups) {
  let stat;
  try {
    stat = fs.lstatSync(target);
  } catch (err) {
    if (err.code === 'ENOENT') return;
    throw err;
  }
  if (isNpmManaged(target, prefix, pkg)) return;
  if (!stat.isFile() && !stat.isSymbolicLink()) {
    throw new Error(`目标 ${target} 不是普通文件或符号链接，未移动`);
  }
  if (opts.dryRun) {
    log(`[dry-run] 将先备份与目标同路径的旧命令: ${target}`);
    return;
  }
  const dir = fs.mkdtempSync(`${target}.bak.`);
  const backup = path.join(dir, 'original');
  const entry = { target, dir, backup, moved: false };
  backups.push(entry);
  fs.renameSync(target, backup);
  entry.moved = true;
  log(`==> 已把旧命令挪开（避免 npm EEXIST）: ${target} -> ${backup}`);
}

function finishBinBackup({ target, dir, backup, moved }, success) {
  try {
    if (moved && success) {
      fs.unlinkSync(backup);
    } else if (moved) {
      // rename 覆盖 npm 留下的文件/链接。若落点变成目录，移入备份目录而不递归删除。
      const partial = path.join(dir, 'partial');
      try {
        if (fs.lstatSync(target).isDirectory()) fs.renameSync(target, partial);
      } catch (err) {
        if (err.code !== 'ENOENT') throw err;
      }
      fs.renameSync(backup, target);
      log(`==> 安装未通过校验，已还原旧命令: ${target}`);
      if (fs.existsSync(partial)) {
        log(`   未递归清理 npm 留下的目录: ${partial}`);
        return;
      }
    }
    fs.rmdirSync(dir);
  } catch (err) {
    log(`!! 无法${success ? '清理备份' : '还原旧命令'} ${target}: ${err.message}（备份位置 ${backup}）`);
  }
}

/** 校验绝对路径；PATH 上的旧命令不能替代安装目标。 */
function installedNpmVersion(target, oldReal = null) {
  const real = realpathSafe(target);
  if (!isExecutableFile(target) || (oldReal && path.relative(oldReal, real) === '')) return null;
  const result = syncRun(target, ['--version'], 20000);
  return result.code === 0 ? firstLine(result.stdout || result.stderr) || null : null;
}

/** 安装并验证成功前，旧前缀和外部命令路径均不动。 */
async function installNpmTool(name, pkg, plan, install, { retryMissing = false } = {}) {
  const target = localBinFor(name);
  const backups = [];
  let validated = false;
  try {
    // 安装前清理本包的历史 staging 残留（.name-* 目录/断链），避免 ENOTEMPTY。
    cleanupNpmStaging(plan.prefix, pkg);
    for (const bin of IS_WIN ? [target, path.join(plan.prefix, name), path.join(plan.prefix, `${name}.ps1`)] : [target]) {
      stashConflictingBin(bin, pkg, plan.prefix, backups);
    }
    let result = await install(plan.prefix);
    if (retryMissing && !opts.dryRun && result.code === 0 && !isExecutableFile(target)) {
      log(`!! ${target} 在安装后不可执行，自动重装一次`);
      result = await install(plan.prefix);
    }
    if (result.code !== 0) {
      // 失败后也清理一次 staging 残留：npm 可能在失败前已写入部分文件，
      // 下次安装会撞 ENOTEMPTY。清理后再把错误抛出去。
      cleanupNpmStaging(plan.prefix, pkg);
      throw new Error(`npm 安装退出码 ${result.code}`);
    }

    const externalOld = plan.mode === 'migrate' && !sameBinPath(plan.existing, target);
    if (opts.dryRun) {
      log(`[dry-run] 将校验绝对路径: ${cmdLine(target, ['--version'])}`);
    } else if (isNpmManaged(target, plan.oldPrefix, pkg) || !installedNpmVersion(target, externalOld ? plan.real : null)) {
      throw new Error(`目标命令 ${target} 未通过 --version 校验`);
    }
    validated = true;
  } catch (err) {
    // 任何失败路径都再清一次 staging，杜绝下一次安装撞 ENOTEMPTY。
    cleanupNpmStaging(plan.prefix, pkg);
    failures += 1;
    log(`!! ${name} 安装失败: ${err.message}`);
    return false;
  } finally {
    for (const backup of backups.reverse()) finishBinBackup(backup, validated);
  }

  if (plan.mode === 'migrate') {
    if (plan.oldPrefix) {
      if (await uninstallNpmPkg(pkg, plan.oldPrefix)) {
        if (!opts.dryRun) log(`==> 已从 ${plan.oldPrefix} 卸载 ${pkg}`);
      } else {
        log(`!! 旧位置 ${plan.oldPrefix} 未能卸载，安装后可能出现两份并存`);
      }
    } else if (!sameBinPath(plan.existing, target)) {
      await takeoverCommand(name, plan.existing, target);
    }
  }
  return true;
}

async function ensureNpmTool(tool) {
  const npm = which('npm');
  if (!npm) {
    ensureNpmToolUnavailableNotice();
    return;
  }

  const plan = decideInstallPlan(tool.name, tool.pkg);
  const before = plan.existing ? versionOf(plan.existing) : null;
  const beforeVer = semverOf(before);

  log(`==> ${tool.name} 安装方式=${plan.mode}，prefix=${plan.prefix}`);
  if (plan.existing) log(`    现有命令: ${plan.existing} -> ${plan.real}`);
  if (plan.mode === 'migrate') {
    log(`    需要迁移到 ${LOCAL_PREFIX}（旧位置：${plan.oldPrefix || '非 npm 安装'}）`);
  }

  // 已装且已是最新：跳过安装（需求 1）。仅对已经装在 ~/.local 的 local 模式：
  // migrate（用户 PATH 命中别处旧副本）必须安装到 ~/.local 后再清掉旧位置。
  if (plan.existing && beforeVer && !opts.dryRun && plan.mode === 'local') {
    const latest = npmLatestVersion(tool.pkg, 'latest');
    if (latest && semverOf(latest) && compareVersionsSafe(beforeVer, semverOf(latest)) === 0) {
      log(`==> ${tool.name} 已是最新（${beforeVer}），跳过安装`);
      verifyToolInLocal(tool.name, plan.existing);
      warnShadowCopies(tool.name);
      return;
    }
  }

  const install = (prefix) => withProxyRetry(
    (env) => run(
      npm,
      [
        'install', '-g', tool.pkg, `--registry=${NPM_REGISTRY}`, `--prefix=${prefix}`,
        ...(tool.allowScripts ? [`--allow-scripts=${tool.allowScripts}`] : []),
      ],
      { env, timeoutMs: tool.timeoutMs },
    ),
    `npm install -g ${tool.pkg}`,
  );

  if (!(await installNpmTool(tool.name, tool.pkg, plan, install, { retryMissing: true }))) return;

  const after = versionOf(tool.name);
  log(`==> ${tool.name} 版本: ${before || '(未安装)'} -> ${after || '(未知)'}` +
      `（命令 ${which(tool.name) || '未找到'}）`);

  verifyToolInLocal(tool.name, plan.existing);
  warnShadowCopies(tool.name);
}

/** 查询 npm dist-tag 指向的具体版本号（读不到返回 null）。 */
function npmLatestVersion(pkg, tag = 'latest') {
  const npm = which('npm');
  if (!npm) return null;
  const r = syncRun(npm, ['view', `${pkg}@${tag}`, 'version', `--registry=${NPM_REGISTRY}`], 60000);
  if (r.code !== 0) return null;
  return semverOf(firstLine(r.stdout));
}

// ---------------------------------------------------------------------------
// dsh：直接装 npm latest（2026-12-19 起）
// ---------------------------------------------------------------------------
//
// 旧逻辑按插件 engines.dsh 与 node 版本挑一个「插件认」的版本，导致 latest
// 永远装不上；现在改成直接装 latest，插件由 runtime 段随 dsh 一起适配/升级。
// 保留 DSH_VERSION（钉死）与 DSH_VERSION_TAG（默认 latest）两个应急开关。

/** 解析器落点：显式 AWU_RESOLVER > 同目录 tools/ > 内嵌副本解出的缓存 */
let resolverPathCache;
function resolverPath() {
  if (resolverPathCache !== undefined) return resolverPathCache;
  const explicit = process.env.AWU_RESOLVER;
  if (explicit && fs.existsSync(explicit)) {
    resolverPathCache = explicit;
    return resolverPathCache;
  }
  try {
    const here = path.dirname(fileURLToPath(import.meta.url));
    const sibling = path.join(here, 'tools', 'dsh-version-resolver.cjs');
    if (fs.existsSync(sibling)) {
      resolverPathCache = sibling;
      return resolverPathCache;
    }
  } catch {
    // 继续走内嵌副本
  }
  // 单文件部署：把内嵌副本写到缓存目录（只写一次）
  const cacheDir = path.join(process.env.XDG_CACHE_HOME || path.join(HOME, '.cache'), 'agent-weekly-update');
  const cached = path.join(cacheDir, 'dsh-version-resolver.cjs');
  if (awuWriteResolver(cached)) {
    resolverPathCache = cached;
    return resolverPathCache;
  }
  resolverPathCache = null;
  return null;
}

/** 当前全局 dsh 版本（取不到返回 null） */
function dshVersion(explicitBin) {
  const bin = explicitBin || which('dsh');
  if (!bin) return null;
  const out = firstLine(syncRun(bin, ['--version'], 20000).stdout);
  const m = out.match(/\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?/);
  return m ? m[0] : out || null;
}

/** 插件声明的 dsh 范围（读不到返回 ''） */
function pluginDshRange(dir) {
  if (!dir || !fs.existsSync(path.join(dir, 'package.json'))) return '';
  const rp = resolverPath();
  if (!rp) return '';
  const r = syncRun(process.execPath, [rp, 'range', path.join(dir, 'package.json')], 20000);
  return r.code === 0 ? firstLine(r.stdout) : '';
}

/** 当前 node 是否满足 semver 范围；不满足返回被拒绝的当前版本号，否则 null。 */
function nodeRejectsRange(range) {
  if (!range) return null;
  const cur = String(process.versions.node);
  const rp = resolverPath();
  if (!rp) return null;
  const r = syncRun(process.execPath, [rp, 'sat', cur, range], 20000);
  return firstLine(r.stdout) === 'yes' ? null : cur;
}

/** dsh 的原生绑定（node-addon-require-builtin 平台包）是否在产品目录里。 */
function dshNativeBindingOk(pkgDir) {
  const has = (name) => fs.existsSync(path.join(pkgDir, 'node_modules', name, 'index.js'));
  if (process.platform === 'linux') {
    const arch = process.arch === 'x64' ? 'x64' : process.arch === 'arm64' ? 'arm64' : null;
    if (!arch) return true; // 不认识的架构，不判定
    return has(`node-addon-require-builtin-linux-${arch}-gnu`) ||
      has(`node-addon-require-builtin-linux-${arch}-musl`);
  }
  if (process.platform === 'darwin') {
    const arch = process.arch === 'x64' ? 'x64' : process.arch === 'arm64' ? 'arm64' : null;
    return arch ? has(`node-addon-require-builtin-darwin-${arch}`) : true;
  }
  return true; // 其它平台暂不判定
}

/** 用与 DSH 相同的语义判断 version 是否落在 range 内 */
function satisfiesDsh(version, range) {
  if (!version || !range) return true;
  const rp = resolverPath();
  if (!rp) return true; // 判定不了就不阻断
  const r = syncRun(process.execPath, [rp, 'sat', version, range], 20000);
  return firstLine(r.stdout) === 'yes';
}

/** 安装指定 dsh 版本 */
function dshInstall(version, prefix) {
  const npm = which('npm');
  if (!npm) throw new Error('未找到 npm');
  return withProxyRetry(
    (env) => run(npm, [
      'install', '-g', `${DSH_PKG}@${version}`,
      `--registry=${NPM_REGISTRY}`, `--prefix=${prefix}`,
      `--allow-scripts=${DSH_ALLOW_SCRIPTS}`,
    ], { env, timeoutMs: 900000 }),
    `npm install -g ${DSH_PKG}@${version}`,
  );
}

async function ensureDsh() {
  if (!which('npm')) {
    ensureNpmToolUnavailableNotice();
    return;
  }
  const plan = decideInstallPlan('dsh', DSH_PKG);
  const before = dshVersion(plan.existing);

  // 解析目标版本：DSH_VERSION 钉死 > dist-tag（默认 latest）
  let target = null;
  if (DSH_VERSION) {
    target = DSH_VERSION;
    log(`==> dsh 版本由 DSH_VERSION 指定: ${target}`);
  } else {
    const latest = npmLatestVersion(DSH_PKG, DSH_VERSION_TAG);
    if (latest) log(`==> dsh 目标版本（${DSH_VERSION_TAG}）: ${latest}`);
    else log(`==> dsh 目标标签: ${DSH_VERSION_TAG}（registry 查询失败，仍交给 npm install 解析）`);
    target = DSH_VERSION_TAG;
  }

  // 已装且已与目标版本一致：跳过重装（需求 5，避免把刚装好的 dsh 再拆一次）。
  // 但仅当安装本身是健康的（原生绑定在）才跳过——2026-12-29 实测：cron 用
  // node v18 把 dsh 0.4 装坏后，交互 shell 版本号一致便一直跳过重装，坏安装
  // 一直留着，直到 --list-models 才反复失败。
  // 只对 npm 可查询到具体版本号（latest）时比较；DSH_VERSION 显式钉死也适用。
  // 仅 local 模式：migrate 需要先装到 ~/.local，再处理旧的遮蔽副本。
  if (before && !opts.dryRun && plan.mode === 'local') {
    const beforeVer = semverOf(before);
    let targetVer = semverOf(target);
    if (!targetVer && target !== DSH_VERSION) {
      // target 是 dist-tag（latest），用 registry 查询结果比对
      targetVer = npmLatestVersion(DSH_PKG, DSH_VERSION_TAG);
    }
    if (beforeVer && targetVer && compareVersionsSafe(beforeVer, targetVer) === 0) {
      const pkgDir = path.join(LOCAL_PREFIX, 'lib', 'node_modules', DSH_PKG);
      if (!dshNativeBindingOk(pkgDir)) {
        log(`==> dsh 已是 ${beforeVer} 但缺少原生绑定，强制重装修复`);
      } else {
        log(`==> dsh 已是最新（${beforeVer}），跳过重装`);
        verifyToolInLocal('dsh', plan.existing);
        warnShadowCopies('dsh');
        return;
      }
    }
  }

  // 安装前预检：当前 node 至少要能装上 dsh 的原生绑定平台包（声明 node >=20）。
  // npm 对 engines 只 warn 不拦，在 node v18 + npm 9 下还会把装不上的
  // optionalDependencies（dsh 0.4 的原生绑定）静默丢掉——安装退出码 0，
  // 直到 `--list-models` 才崩在 host preparation。
  // 注意不要用 dsh 自己的 engines.node（如 ^24.22.3）来拦：npm 只 warn，
  // 实测 node 24.14.1 一直能正常跑 dsh 0.4，卡它只会让人装不上。
  const badNode = nodeRejectsRange('>=20');
  if (badNode) {
    failures += 1;
    log(`!! node ${badNode} 低于 >=20，无法安装 dsh 0.4 的原生绑定，跳过本轮 dsh 安装`);
    log('   npm 在这种 node 下会把 optionalDependencies（原生绑定）静默丢掉，');
    log('   装出来的 dsh 直到 --list-models 才会崩。请用 node >= 20 运行本脚本。');
    return;
  }

  if (!(await installNpmTool('dsh', DSH_PKG, plan, (prefix) => dshInstall(target, prefix), { retryMissing: true })) || opts.dryRun) return;

  const after = dshVersion();
  log(`==> dsh 版本: ${before || '(未安装)'} -> ${after || '(未知)'}（命令 ${which('dsh') || '未找到'}）`);

  verifyToolInLocal('dsh', plan.existing);
  warnShadowCopies('dsh');

  if (!dshNativeBindingOk(path.join(LOCAL_PREFIX, 'lib', 'node_modules', DSH_PKG))) {
    failures += 1;
    log('!! dsh 安装缺少原生绑定（node-addon-require-builtin 平台包），--list-models 会崩');
    log('   多半是 npm 用的 node 版本过低（npm 把 optionalDependencies 静默丢了）；');
    log(`   请用 node >= 20 重装 dsh：npm install -g ${DSH_PKG}@latest --prefix=${plan.prefix}`);
    return;
  }

  // 仅提示：dsh 装的是 latest，插件若还停留在旧 engines.dsh 由 runtime 段报错
  const runtimeDir = resolveRuntimeDir();
  const range = pluginDshRange(runtimeDir);
  if (after && range && !satisfiesDsh(after, range)) {
    log(`!! 提示: 已装的 dsh ${after} 超出当前插件声明范围 ${range}，runtime 段需要适配或升级插件`);
  }
  warnEngineMismatch(path.join(LOCAL_PREFIX, 'lib', 'node_modules', DSH_PKG));
}

/**
 * npm 对 engines 只 warn 不拦（2026-12-24：dsh 0.3.0-rc.4 要求 node ^24.22.3，
 * 本机 v24.18.0，安装退出码 0、冒烟也过），但运行时一旦碰到新 API 就会崩——
 * 而崩溃时刻不会出现在升级日志里。所以装完后主动核对一次并明确提示。
 */
function warnEngineMismatch(pkgDir) {
  if (!pkgDir) return;
  const pkgFile = pkgDir.endsWith('package.json') ? pkgDir : path.join(pkgDir, 'package.json');
  let wanted;
  try {
    const pkg = JSON.parse(fs.readFileSync(pkgFile, 'utf8'));
    wanted = pkg && pkg.engines && typeof pkg.engines.node === 'string' ? pkg.engines.node.trim() : '';
  } catch {
    return;
  }
  if (!wanted) return;
  const cur = String(process.versions.node);
  if (satisfiesDsh(cur, wanted)) return;

  failures += 1;
  log(`!! node ${cur} 不满足 ${pkgFile} 声明的 engines.node=${wanted}`);
  log('   npm 只 warn 不拦，装上也能跑，但遇到新 API 会崩溃且不会记在升级日志里');
  const m = wanted.match(/[0-9]+\.[0-9]+\.[0-9]+/);
  if (m) {
    log(`   处理: nvm install ${m[0]} && nvm use ${m[0]}（可用 nvm alias default ${m[0]} 固定）`);
  } else {
    log(`   处理: 升级 node 到满足 ${wanted} 的版本`);
  }
}

/** pnpm 10+ 默认不跑依赖的构建脚本，遇到原生模块会以 ERR_PNPM_IGNORED_BUILDS 失败
 *  （pnpm 11 实测退出码 1）。插件依赖树里目前只有 koffi 需要构建。
 *  allowBuilds 是 pnpm 认可的写法，写进 pnpm-workspace.yaml（该文件在插件仓库被
 *  .gitignore 忽略，不污染工作树）。只放行确实需要的包，不用 allow-all。 */
function ensureRuntimeBuildAllowlist(dir) {
  const ws = path.join(dir, 'pnpm-workspace.yaml');
  if (!fs.existsSync(dir)) return;
  try {
    if (fs.existsSync(ws)) {
      const text = fs.readFileSync(ws, 'utf8');
      if (/allowBuilds/.test(text)) {
        log('==> pnpm allowBuilds 已配置，跳过');
        return;
      }
      if (opts.dryRun) {
        log(`[dry-run] 将追加 allowBuilds 到 ${ws}`);
        return;
      }
      fs.appendFileSync(ws, 'allowBuilds:\n  koffi: true\n');
    } else {
      if (opts.dryRun) {
        log(`[dry-run] 将写入 ${ws}（allowBuilds: koffi）`);
        return;
      }
      fs.writeFileSync(ws, 'packages:\n  - "."\nallowBuilds:\n  koffi: true\n');
    }
    log('==> 已写入 pnpm allowBuilds（koffi），放行原生模块构建脚本');
  } catch (err) {
    log(`!! 无法写 ${ws}，pnpm install 可能因忽略构建脚本而失败: ${err.message}`);
  }
}

// ---------------------------------------------------------------------------
// dsh-multica-runtime：目录解析、按需安装构建、注册与冒烟（需求 6）
// ---------------------------------------------------------------------------

/** 目录优先级：环境变量 > profile 的 link: 路径 > ~/dsh-multica-runtime */
function resolveRuntimeDir() {
  if (process.env.DSH_MULTICA_RUNTIME) {
    return path.resolve(expandHome(process.env.DSH_MULTICA_RUNTIME));
  }
  const pkgFile = path.join(HOME, '.dsh', 'profiles', MULTICA_PROFILE, 'package.json');
  try {
    const pkg = JSON.parse(fs.readFileSync(pkgFile, 'utf8'));
    const dep = pkg && pkg.dependencies && pkg.dependencies['@multica-ai/dsh-runtime'];
    if (typeof dep === 'string' && dep.startsWith('link:') && dep.length > 5) {
      return path.resolve(path.dirname(pkgFile), expandHome(dep.slice('link:'.length)));
    }
  } catch {
    // profile 不存在或 JSON 无效时走缺省
  }
  return path.join(HOME, 'dsh-multica-runtime');
}

function maxMtime(dir, depth = 0) {
  if (depth > 6) return 0;
  let entries;
  try {
    entries = fs.readdirSync(dir, { withFileTypes: true });
  } catch {
    return 0;
  }
  let max = 0;
  for (const entry of entries) {
    if (entry.name === 'node_modules' || entry.name === '.git') continue;
    const full = path.join(dir, entry.name);
    try {
      const st = fs.statSync(full);
      if (st.mtimeMs > max) max = st.mtimeMs;
      if (entry.isDirectory()) {
        const sub = maxMtime(full, depth + 1);
        if (sub > max) max = sub;
      }
    } catch {
      // 跳过读不到的条目
    }
  }
  return max;
}

/** 需求 6.1 的「是否已经安装」判定：依赖与 build 产物都在才算装好 */
function runtimeState(dir) {
  const readStat = (file) => fs.statSync(path.join(dir, file), { throwIfNoEntry: false });
  const hasDeps = Boolean(readStat('node_modules')?.isDirectory());
  const artifacts = ['dist/index.js', 'dist/index.d.ts'].map(readStat);
  const hasDist = artifacts.every((st) => st?.isFile() && st.size > 0);
  const inputs = ['package.json', 'pnpm-lock.yaml', 'pnpm-workspace.yaml', '.npmrc', 'tsconfig.json', 'tsconfig.build.json', 'cordis.patch.yml'];
  const stale = hasDist && Math.max(maxMtime(path.join(dir, 'src')), ...inputs.map((file) => readStat(file)?.mtimeMs || 0)) >
    Math.min(...artifacts.map((st) => st.mtimeMs));
  return { hasDeps, hasDist, stale };
}

async function ensurePnpm() {
  if (which('pnpm')) return true;
  const npm = which('npm');
  if (!npm) {
    log('!! 未找到 pnpm 且无 npm，无法安装');
    return false;
  }
  log(`==> 未找到 pnpm，使用 npm 安装到 ${LOCAL_PREFIX}`);
  const r = await withProxyRetry(
    (env) => run(npm, ['install', '-g', 'pnpm', `--registry=${NPM_REGISTRY}`, `--prefix=${LOCAL_PREFIX}`],
      { env, timeoutMs: 600000 }),
    'npm install -g pnpm',
  );
  if (r.code !== 0 || !which('pnpm')) {
    log(`!! pnpm 安装失败(退出码 ${r.code})`);
    return false;
  }
  return true;
}

/**
 * pnpm 若是 corepack 托管（node 自带的 shim），首次调用会在后台下载对应版本，
 * 而且默认去 registry.npmjs.org、不打印任何日志、没有超时。2026-12-24 实测
 * 这一轮就在 `pnpm store path` 处静默卡了 6 分 34 秒，日志里是一段空白。
 * 所以：预热一次（走镜像 + 有超时 + 失败可感知），并把之后每次调用都带上
 * COREPACK_NPM_REGISTRY，避免再回落到 npmjs.org。
 */
function pnpmIsCorepackShim() {
  const bin = which('pnpm');
  if (!bin) return false;
  return realpathSafe(bin).includes(`${path.sep}corepack${path.sep}`);
}

function corepackEnv(extra = {}) {
  return {
    ...baseEnv(),
    COREPACK_ENABLE_DOWNLOAD_PROMPT: '0',
    COREPACK_NPM_REGISTRY: NPM_REGISTRY,
    ...extra,
  };
}

async function ensurePnpmReady(cwd) {
  const pnpm = which('pnpm');
  if (!pnpm) return false;
  const shim = pnpmIsCorepackShim();
  if (shim) log(`==> pnpm 由 corepack 托管，先预热一次（走 ${NPM_REGISTRY}）`);
  const r = await run(pnpm, ['--version'], { cwd, env: corepackEnv(), timeoutMs: shim ? 180000 : 60000 });
  if (r.code !== 0) log('!! pnpm 预热失败');
  return r.code === 0;
}

/** 读 pnpm store 路径：带超时并固定 corepack 的下载源。 */
async function capturePnpmStore(cwd) {
  if (opts.dryRun) return '';
  const r = await run(which('pnpm'), ['store', 'path'], {
    env: corepackEnv(),
    cwd,
    timeoutMs: 120000,
    capture: true,
  });
  const store = r.stdout.trim();
  return r.code === 0 && !/[\r\n]/.test(store) && path.isAbsolute(store) ? store : '';
}

/** profile 目录（dsh 注册插件时操作的地方） */
function profileDir() {
  return path.join(HOME, '.dsh', 'profiles', MULTICA_PROFILE);
}

function readModulesMeta(file) {
  try {
    const text = fs.readFileSync(file, 'utf8');
    const read = (key) => {
      const m = text.match(new RegExp(`"${key}"\\s*:\\s*"([^"]*)"`));
      if (m) return m[1];
      const yaml = text.match(new RegExp(`^\\s*${key}\\s*:\\s*(.+)$`, 'm'));
      return yaml ? yaml[1].trim().replace(/^["']|["']$/g, '') : null;
    };
    return { storeDir: read('storeDir'), packageManager: read('packageManager') };
  } catch {
    return null;
  }
}

/**
 * profile 的 node_modules 会绑定创建它时的 pnpm store 大版本。
 * 系统 pnpm 升级后（如 v10 -> v11）直接 add 插件会报 ERR_PNPM_UNEXPECTED_STORE，
 * 这里检测到不一致就在 profile 目录重建依赖链接。
 */
async function ensureProfileStore() {
  const dir = profileDir();
  const pkgFile = path.join(dir, 'package.json');
  const modulesFile = path.join(dir, 'node_modules', '.modules.yaml');
  if (!fs.existsSync(pkgFile) || !fs.existsSync(modulesFile)) return true;

  const pnpm = which('pnpm');
  if (!pnpm) return true;

  const meta = readModulesMeta(modulesFile);
  if (!meta || !meta.storeDir) return true;

  // 必须带超时：corepack shim 首次调用会静默下载，这里曾卡过 6 分 34 秒
  const current = await capturePnpmStore(dir);
  if (!current) {
    log('!! 无法可靠判定 profile 的 pnpm store，跳过自动重建');
    return true;
  }

  const oldStore = realpathSafe(path.resolve(dir, expandHome(meta.storeDir)));
  const newStore = realpathSafe(path.resolve(current));
  if (oldStore === newStore) {
    log(`==> profile pnpm store 一致: ${newStore}`);
    return true;
  }

  log(`!! profile 的 pnpm store 不一致: 已用=${oldStore}（${meta.packageManager || '未知'}），当前=${newStore}`);
  log(`==> 重建 profile 依赖链接: cd ${dir} && CI=true pnpm install --no-lockfile`);
  if (opts.dryRun) {
    log(`[dry-run] 将执行: cd ${dir} && CI=true pnpm install --no-lockfile`);
    return true;
  }

  const result = await run(pnpm, ['install', '--no-lockfile'], {
    cwd: dir,
    timeoutMs: 600000,
    env: corepackEnv({ CI: 'true' }),
  });
  if (result.code !== 0) {
    log('!! profile 依赖重建失败，跳过本轮 dsh plugin add');
    return false;
  } else {
    log('==> profile 依赖链接已重建');
  }
  return true;
}

async function ensureRuntime() {
  if (!which('dsh')) {
    failures += 1;
    log('!! 未找到 dsh，跳过 dsh-multica-runtime');
    return;
  }

  const dir = resolveRuntimeDir();
  log(`==> dsh-multica-runtime 目录: ${dir}`);

  if (!fs.existsSync(dir)) {
    if (!which('git')) {
      failures += 1;
      log('!! 未找到 git，无法克隆 dsh-multica-runtime');
      return;
    }
    log(`==> 目录不存在，克隆 ${RUNTIME_REPO}`);
    const clone = await withProxyRetry(
      (env) => run('git', ['clone', RUNTIME_REPO, dir], { env, timeoutMs: 900000 }),
      'git clone dsh-multica-runtime',
    );
    if (clone.code !== 0) {
      failures += 1;
      log('!! 克隆失败，跳过插件安装');
      return;
    }
  }

  const state = runtimeState(dir);
  log(`    状态: node_modules=${state.hasDeps ? '有' : '无'}，dist=${state.hasDist ? '有' : '无'}` +
      `${state.stale ? '（源码或构建配置有更新）' : ''}`);
  const needInstall = !state.hasDeps || !state.hasDist || state.stale || opts.forceRebuild;

  if (needInstall) {
    if (!(await ensurePnpm())) {
      failures += 1;
      return;
    }
    // corepack shim 首次调用会静默下载（无日志、无超时），先预热一次
    if (!(await ensurePnpmReady(dir))) {
      failures += 1;
      return;
    }
    const pnpm = which('pnpm');
    // pnpm 10+ 会拦住依赖的构建脚本，不放行会让 install 直接失败
    ensureRuntimeBuildAllowlist(dir);
    log('==> pnpm install --no-lockfile');
    const install = await run(pnpm, ['install', '--no-lockfile'], {
      cwd: dir,
      timeoutMs: 900000,
      // cron/无 TTY 环境下 pnpm 需要重建 modules 时会交互式确认，CI=true 关闭该确认
      env: corepackEnv({ CI: 'true' }),
    });
    if (install.code !== 0) {
      failures += 1;
      log(`!! pnpm install 失败(退出码 ${install.code})`);
      return;
    }
    log('==> pnpm check（typecheck + test + build）');
    const check = await run(pnpm, ['check'], { cwd: dir, timeoutMs: 900000, env: corepackEnv() });
    if (check.code !== 0) {
      failures += 1;
      log(`!! pnpm check 失败(退出码 ${check.code})`);
      return;
    }
    if (!runtimeState(dir).hasDist) {
      failures += 1;
      log('!! pnpm check 后仍缺少 runtime 入口产物，跳过注册');
      return;
    }
  } else {
    log('==> 依赖与 dist 已就绪，跳过 install/check');
  }

  // 注册：不再因为 engines.dsh 不匹配就提前跳过——dsh 已固定装 latest，
  // 插件必须自己跟上；真不兼容时由下面的 plugin add / 冒烟如实报失败。
  const range = pluginDshRange(dir);
  const cliVer = dshVersion();
  if (range && cliVer && !satisfiesDsh(cliVer, range)) {
    log(`!! 警告: dsh ${cliVer} 不在插件声明范围 ${range} 内，仍继续注册（插件需要适配 latest）`);
  }

  // 插件注册前先确保 profile 的 pnpm store 与当前 pnpm 匹配
  if (!(await ensureProfileStore())) {
    failures += 1;
    return;
  }

  // 传 link: 前缀而不是裸路径：profile 的 package.json 里记录的是
  // "link:/path"，pnpm 把裸绝对路径当成「另一个来源」，每次都 WARN
  // "Replaced ... with ... from a different source" 并改写依赖条目，
  // 语义会慢慢漂走，下一轮 resolveRuntimeDir() 用 startsWith('link:') 就解析不到。
  const pluginSpec = `link:${dir}`;
  log(`==> dsh plugin --profile ${MULTICA_PROFILE} add ${pluginSpec}`);
  const add = await run('dsh', ['plugin', '--profile', MULTICA_PROFILE, 'add', pluginSpec], {
    timeoutMs: 300000,
    env: corepackEnv(),
  });
  if (add.code !== 0) {
    failures += 1;
    log(`!! dsh plugin add 失败(退出码 ${add.code})`);
    if (/incompatible with dsh/i.test(`${add.stdout}\n${add.stderr}`)) {
      log(`    拒装原因: dsh ${cliVer || '未知'} 与插件不兼容（见上方 requirements）`);
      log('    处理: 适配并升级插件到 latest；不建议 allow-version 绕过（可能崩溃或丢数据）');
    }
    return;
  }

  // 冒烟：--list-models 会走完整 loader，能捕获 --probe 漏掉的加载失败
  if (opts.dryRun) {
    log(`==> [dry-run] 将执行 dsh --profile ${MULTICA_PROFILE} --list-models 冒烟`);
    return;
  }
  const smoke = await run('dsh', ['--profile', MULTICA_PROFILE, '--list-models'], {
    timeoutMs: 120000,
    capture: true,
  });
  if (smoke.code === 0 && !smoke.timedOut) {
    log(`==> dsh --profile ${MULTICA_PROFILE} --list-models 通过`);
    return;
  }

  failures += 1;
  log(`!! dsh --profile ${MULTICA_PROFILE} --list-models 失败，插件可能未正确加载`);
  let localAgent = '未安装';
  try {
    const pkg = JSON.parse(
      fs.readFileSync(path.join(dir, 'node_modules', '@deepseek-ai', 'dsh-agent', 'package.json'), 'utf8'),
    );
    localAgent = pkg.version || '未知';
  } catch {
    // 未安装时保持默认值
  }
  const dshBin = which('dsh');
  const globalVersion = dshBin ? firstLine(syncRun(dshBin, ['--version'], 20000).stdout) : '未找到';
  log(`   诊断: 全局 dsh=${globalVersion || '未知'} / 本地 dsh-agent=${localAgent}` +
      `（插件 peer 范围 ${range || '未声明'}；不在同一频道时需调整 dsh 或插件版本）`);
}

// ---------------------------------------------------------------------------
// openclaw（固定在 lark-cli 之前；缺失即装到 ~/.local + 自带 update）
// ---------------------------------------------------------------------------
//
// 官方 npm 包 openclaw，装到当前用户 ~/.local（无需 sudo）。
// 更新优先走自带的 `openclaw update --yes --json`：它检测安装类型、准备并切换
// 新版本、执行 doctor 与 gateway 重启，失败可自动回滚。npm 作为回退：
// 直接 `npm install -g openclaw@latest` 到 ~/.local。
//
// 两个要点：
//   1. npm 11.16+ / 12 默认拦截 install scripts，而 openclaw 的 postinstall 负责
//      整理内置插件 → 必须显式放行 --allow-scripts=openclaw；
//   2. `openclaw update` 走 npm 时同样需要 npm_config_prefix=~/.local 与
//      PATH 命中 ~/.local/bin/openclaw，否则可能装进别的全局前缀。
const OPENCLAW_NPM_PACKAGE = process.env.OPENCLAW_NPM_PACKAGE || 'openclaw';

/** 当前 openclaw 版本号（取不到返回 null） */
function openclawVersion(explicitBin) {
  const bin = explicitBin || which('openclaw');
  if (!bin) return null;
  const out = syncRun(bin, ['--version'], 20000).stdout;
  const m = out.match(/\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?/);
  return m ? m[0] : null;
}

/** npm 安装/重装 openclaw 到 prefix（放行 postinstall） */
async function openclawNpmInstall(prefix) {
  const npm = which('npm');
  if (!npm) throw new Error('未找到 npm');
  return withProxyRetry(
    (env) => run(npm, [
      'install', '-g', `${OPENCLAW_NPM_PACKAGE}@latest`,
      `--registry=${NPM_REGISTRY}`, `--prefix=${prefix}`,
      `--allow-scripts=${OPENCLAW_NPM_PACKAGE}`,
    ], { env, timeoutMs: 1200000 }),
    `npm install -g ${OPENCLAW_NPM_PACKAGE}@latest`,
  );
}

/** 用自带 update 升级（检测安装类型、校验并重启 gateway）。 */
async function openclawSelfUpdate(prefix) {
  return withProxyRetry(
    (env) => run(localBinFor('openclaw'), ['update', '--yes', '--json'], {
      env: {
        ...env,
        npm_config_prefix: prefix,
        npm_config_registry: NPM_REGISTRY,
      },
      timeoutMs: 1800000,
    }),
    'openclaw update',
  );
}

async function ensureOpenclaw() {
  const npm = which('npm');
  if (!npm && !which('openclaw')) {
    ensureNpmToolUnavailableNotice();
    return;
  }

  const plan = decideInstallPlan('openclaw', OPENCLAW_NPM_PACKAGE);
  const before = plan.existing ? openclawVersion(plan.existing) : null;

  log(`==> openclaw 安装方式=${plan.mode}，prefix=${plan.prefix}`);
  if (plan.existing) log(`    现有命令: ${plan.existing} -> ${plan.real}（当前版本 ${before || '未知'}）`);
  if (plan.mode === 'migrate') {
    log(`    需要迁移到 ${LOCAL_PREFIX}（旧位置：${plan.oldPrefix || '非 npm 安装'}）`);
  }

  // 缺失或装在别处：先归位到 ~/.local（与其他 agent 一样只保留一份）
  if (plan.mode !== 'local' && !(await installNpmTool('openclaw', OPENCLAW_NPM_PACKAGE, plan, openclawNpmInstall))) return;
  if (opts.dryRun) {
    await openclawSelfUpdate(plan.prefix);
    return;
  }

  // 让 shell 内 command -v 命中 ~/.local 里的那份
  ensureLocalBinOnPath();

  const bin = localBinFor('openclaw');
  if (!isExecutableFile(bin)) {
    failures += 1;
    log(`!! openclaw 安装后目标命令不可执行: ${bin}`);
    return;
  }

  // 自带 update：升级 CLI（并完成插件/gateway 收尾）
  const reinstall = () => installNpmTool('openclaw', OPENCLAW_NPM_PACKAGE, { ...plan, mode: 'local' }, openclawNpmInstall);
  const probe = await run(bin, ['update', '--help'], {
    env: baseEnv(), timeoutMs: 30000, capture: true,
  });
  if (probe.code === 0) {
    let upd = await openclawSelfUpdate(plan.prefix);
    if (upd.code !== 0) {
      log(`!! openclaw update 失败，改用 npm 重装到 ${plan.prefix}`);
      if (await reinstall()) {
        log('==> npm 已重装 openclaw，再试一次自带 update');
        upd = await openclawSelfUpdate(plan.prefix);
        if (upd.code !== 0) {
          failures += 1;
          log('!! openclaw update 仍失败：CLI 可能是新版但后置检查未完成');
        }
      } else {
        log('!! openclaw 重装失败');
        return;
      }
    }
  } else {
    log('==> 当前 openclaw 不支持 update 子命令，改用 npm 安装 latest');
    if (await reinstall()) {
      const upd = await openclawSelfUpdate(plan.prefix);
      if (upd.code !== 0) {
        failures += 1;
        log('!! openclaw update 仍不可用，跳过 CLI 自带升级');
      }
    } else {
      log('!! openclaw 更新失败');
      return;
    }
  }

  const after = openclawVersion();
  log(`==> openclaw 版本: ${before || '(未安装)'} -> ${after || '(未知)'}` +
      `（命令 ${which('openclaw') || '未找到'}）`);
  verifyToolInLocal('openclaw', plan.existing);
  warnShadowCopies('openclaw');
}

// ---------------------------------------------------------------------------
// hermes（固定在 lark-cli 之前；官方安装器 / 自带 update，装到当前用户）
// ---------------------------------------------------------------------------
//
// Hermes Agent 的官方分发是源码安装器（install.sh / install.ps1）：默认
// HERMES_HOME=~/.hermes，源码检出在 ~/.hermes/hermes-agent，启动器发布到
// ~/.local/bin/hermes（Windows 为 HERMES_HOME\bin）。更新由自带的
// `hermes update --yes` 完成（stable 通道、可回退）；失败或缺失时重跑官方
// 安装器即可修复/安装（--non-interactive 避免任何交互提示）。
//
// 注意：不要把 Hermes 当成普通 npm 工具；npm 上的 hermes-agent 是社区桥接包，
// 官方文档以 install.sh + `hermes update` 为准。
const HERMES_HOME = process.env.HERMES_HOME ||
  (IS_WIN
    ? path.join(process.env.LOCALAPPDATA || path.join(HOME, 'AppData', 'Local'), 'hermes')
    : path.join(HOME, '.hermes'));
const HERMES_INSTALL_URL = process.env.HERMES_INSTALL_URL || 'https://hermesagent.com/install.sh';
const HERMES_INSTALL_PS1_URL = process.env.HERMES_INSTALL_PS1_URL || 'https://hermesagent.com/install.ps1';

/** 当前 hermes 版本号（取不到返回 null） */
function hermesVersion(explicitBin) {
  const bin = explicitBin || which('hermes');
  if (!bin) return null;
  const out = syncRun(bin, ['--version'], 20000).stdout;
  const m = out.match(/\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?/);
  return m ? m[0] : null;
}

/** 官方安装器：缺失即装，也用于 update 失败后的回退/修复。 */
async function hermesRunInstaller() {
  if (IS_WIN) {
    const ps = which('powershell.exe') || which('powershell') || 'powershell.exe';
    return withProxyRetry(
      (env) => run(ps, [
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command',
        'irm -Uri $env:AWU_HERMES_INSTALL_URL | iex',
      ], { env: { ...env, HERMES_HOME, AWU_HERMES_INSTALL_URL: HERMES_INSTALL_PS1_URL }, timeoutMs: 1800000 }),
      'hermes install.ps1',
    );
  }
  const bash = which('bash') || '/bin/bash';
  return withProxyRetry(
    // 必须开 pipefail：否则 curl 失败时管道右侧 bash 读到空脚本仍退出 0，
    // 会把「下载失败」误记成安装成功。
    (env) => run(bash, ['-c', 'set -o pipefail; curl -fsSL -- "$1" | bash -s -- --non-interactive', 'bash', HERMES_INSTALL_URL], {
      env: { ...env, HERMES_HOME },
      timeoutMs: 1800000,
    }),
    'hermes install.sh',
  );
}

/** 自带 update：非交互升级源码检出、依赖与启动器。 */
async function hermesSelfUpdate() {
  return withProxyRetry(
    (env) => run('hermes', ['update', '--yes'], {
      env: { ...env, HERMES_HOME },
      timeoutMs: 1800000,
    }),
    'hermes update',
  );
}

async function ensureHermes() {
  const existing = userPathHit('hermes') || which('hermes');
  const before = existing ? hermesVersion(existing) : null;

  if (!existing) {
    log(`==> hermes 未安装，运行官方安装器（HERMES_HOME=${HERMES_HOME}）`);
  } else {
    log(`==> hermes 现有命令: ${existing}（当前版本 ${before || '未知'}）`);
  }

  if (opts.dryRun) {
    if (existing) {
      log(`[dry-run] 将执行: HERMES_HOME=${HERMES_HOME} hermes update --yes`);
    } else {
      log(`[dry-run] 将执行: HERMES_HOME=${HERMES_HOME} curl -fsSL ${HERMES_INSTALL_URL} | bash -s -- --non-interactive`);
    }
    return;
  }

  // 已有安装：优先自带 update；不支持或失败则回退官方安装器修复。
  if (existing) {
    const probe = await run('hermes', ['update', '--help'], {
      env: { ...baseEnv(), HERMES_HOME }, timeoutMs: 30000, capture: true,
    });
    if (probe.code === 0) {
      const upd = await hermesSelfUpdate();
      if (upd.code !== 0) {
        log('!! hermes update 失败，改用官方安装器修复/更新');
        const inst = await hermesRunInstaller();
        if (inst.code !== 0) {
          failures += 1;
          log('!! hermes 官方安装器失败');
          return;
        }
      }
    } else {
      log('==> 当前 hermes 不支持 update 子命令，运行官方安装器更新');
      const inst = await hermesRunInstaller();
      if (inst.code !== 0) {
        failures += 1;
        log('!! hermes 官方安装器失败');
        return;
      }
    }
  } else {
    const inst = await hermesRunInstaller();
    if (inst.code !== 0) {
      failures += 1;
      log('!! hermes 官方安装器失败');
      return;
    }
  }

  // 官方安装器把启动器发布到 ~/.local/bin；确保本脚本命中那一份
  ensureLocalBinOnPath();

  if (!which('hermes')) {
    failures += 1;
    log('!! hermes 安装/更新后不在 PATH 上');
    return;
  }

  // 旧位置不是 ~/.local/bin 的启动器：改指向 ~/.local/bin/hermes（可写才接管）。
  // Windows 的启动器由 Hermes 自己发布在 HERMES_HOME\bin，不按 npm 的 ~/.local 规则处理。
  if (!IS_WIN) {
    const hermesNewBin = localBinFor('hermes');
    if (existing && isExecutableFile(hermesNewBin) &&
        realpathSafe(existing) !== realpathSafe(hermesNewBin)) {
      await takeoverCommand('hermes', existing, hermesNewBin);
    }
  }

  const after = hermesVersion();
  log(`==> hermes 版本: ${before || '(未安装)'} -> ${after || '(未知)'}` +
      `（命令 ${which('hermes') || '未找到'}）`);
  if (!IS_WIN) verifyToolInLocal('hermes', existing);
}

// ---------------------------------------------------------------------------
// lark-cli（固定在 multica 之前；缺失即装 + 当前用户 ~/.local 内更新）
// ---------------------------------------------------------------------------
//
// npm 包 @larksuite/cli，装到当前用户 ~/.local（无需 sudo）。
// 更新走自带的 `lark-cli update --json`：它会安装新版 CLI 并同步 CLI 管理的
// Skills（~/.agents/skills 等）。
//
// 两个必须满足的条件（2026-12-19 实测）：
//   1. npm 11 默认拦截 install scripts，而该包 postinstall 负责下载原生二进制
//      → npm 安装必须显式放行 --allow-scripts=@larksuite/cli；
//   2. `lark-cli update` 内部执行 `npm install -g @larksuite/cli@<最新>`，随后用
//      PATH 命中的 lark-cli --version 校验。npm 默认装到全局 prefix（如
//      /opt/homebrew）不会动 ~/.local 的那份 → 必须传 npm_config_prefix=<目标>
//      且 PATH 最先命中同一份二进制，否则报 update_error
//      "new binary verification failed"。
const LARK_CLI_NPM_PACKAGE = process.env.LARK_CLI_NPM_PACKAGE || '@larksuite/cli';

/** 当前 lark-cli 版本号（取不到返回 null） */
function larkCliVersion(explicitBin) {
  const bin = explicitBin || which('lark-cli');
  if (!bin) return null;
  const out = syncRun(bin, ['--version'], 20000).stdout;
  const m = out.match(/\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?/);
  return m ? m[0] : null;
}

/** npm 安装/重装 lark-cli 到 prefix（放行 postinstall 下载原生二进制） */
async function larkNpmInstall(prefix) {
  const npm = which('npm');
  if (!npm) throw new Error('未找到 npm');
  return withProxyRetry(
    (env) => run(npm, [
      'install', '-g', `${LARK_CLI_NPM_PACKAGE}@latest`,
      `--registry=${NPM_REGISTRY}`, `--prefix=${prefix}`,
      `--allow-scripts=${LARK_CLI_NPM_PACKAGE}`,
    ], { env, timeoutMs: 600000 }),
    `npm install -g ${LARK_CLI_NPM_PACKAGE}@latest`,
  );
}

/**
 * 用自带 update 升级 CLI 并同步 managed Skills。
 * npm_config_prefix 必须指向该二进制的 prefix，否则 npm 会装到别处、校验到旧版。
 */
async function larkCliSelfUpdate(prefix) {
  return withProxyRetry(
    (env) => run(localBinFor('lark-cli'), ['update', '--json'], {
      env: {
        ...env,
        npm_config_prefix: prefix,
        npm_config_registry: NPM_REGISTRY,
      },
      timeoutMs: 900000,
    }),
    'lark-cli update',
  );
}

async function ensureLark() {
  const npm = which('npm');
  if (!npm && !which('lark-cli')) {
    ensureNpmToolUnavailableNotice();
    return;
  }

  const plan = decideInstallPlan('lark-cli', LARK_CLI_NPM_PACKAGE);
  const before = plan.existing ? larkCliVersion(plan.existing) : null;

  log(`==> lark-cli 安装方式=${plan.mode}，prefix=${plan.prefix}`);
  if (plan.existing) log(`    现有命令: ${plan.existing} -> ${plan.real}（当前版本 ${before || '未知'}）`);
  if (plan.mode === 'migrate') {
    log(`    需要迁移到 ${LOCAL_PREFIX}（旧位置：${plan.oldPrefix || '非 npm 安装'}）`);
  }

  // 缺失或装在别处：先归位到 ~/.local（与其他 agent 一样只保留一份）
  if (plan.mode !== 'local' && !(await installNpmTool('lark-cli', LARK_CLI_NPM_PACKAGE, plan, larkNpmInstall))) return;
  if (opts.dryRun) {
    await larkCliSelfUpdate(plan.prefix);
    return;
  }

  // 让 shell 内 command -v 命中 ~/.local 里的那份
  ensureLocalBinOnPath();

  const bin = localBinFor('lark-cli');
  if (!isExecutableFile(bin)) {
    failures += 1;
    log(`!! lark-cli 安装后目标命令不可执行: ${bin}`);
    return;
  }

  // 自带 update：升级 CLI + 同步 managed Skills
  const reinstall = () => installNpmTool('lark-cli', LARK_CLI_NPM_PACKAGE, { ...plan, mode: 'local' }, larkNpmInstall);
  const probe = await run(bin, ['update', '--help'], {
    env: baseEnv(), timeoutMs: 30000, capture: true,
  });
  if (probe.code === 0) {
    let upd = await larkCliSelfUpdate(plan.prefix);
    if (upd.code !== 0) {
      log('!! lark-cli update 失败，改用 npm 重装到 ' + plan.prefix);
      if (await reinstall()) {
        log('==> npm 已重装 lark-cli，再试一次自带 update 同步 skills');
        upd = await larkCliSelfUpdate(plan.prefix);
        if (upd.code !== 0) {
          failures += 1;
          log('!! lark-cli update 仍失败：CLI 可能是新版但 skills 未同步');
        }
      } else {
        log('!! lark-cli 重装失败');
        return;
      }
    }
  } else {
    log('==> 当前 lark-cli 不支持 update 子命令，改用 npm 安装 latest');
    if (await reinstall()) {
      const upd = await larkCliSelfUpdate(plan.prefix);
      if (upd.code !== 0) {
        failures += 1;
        log('!! lark-cli update 仍不可用，跳过 skills 同步');
      }
    } else {
      log('!! lark-cli 更新失败');
      return;
    }
  }

  const after = larkCliVersion();
  log(`==> lark-cli 版本: ${before || '(未安装)'} -> ${after || '(未知)'}` +
      `（命令 ${which('lark-cli') || '未找到'}）`);
  verifyToolInLocal('lark-cli', plan.existing);
  // 实测 /usr/local 那份 owner 为 nobody、自动卸载不了：只靠 verifyToolInLocal
  // （脚本内已把 ~/.local 前置）会误报成功，而用户的 shell 仍命中旧版。
  warnShadowCopies('lark-cli');
}

// ---------------------------------------------------------------------------
// multica：CLI 安装/升级 + self-host 配置 + daemon（需求 7）
// ---------------------------------------------------------------------------

// multica CLI 自带 `update` 子命令，是比官方 install.sh 更适合的升级路径：
//   - 它用 selfexec.Resolve + EvalSymlinks 取「当前真正在跑的二进制」，在同一目录
//     建临时文件再 rename 覆盖（server/internal/cli/update.go），全程不写
//     /usr/local/bin，因此非 root 用户永不触发 sudo；
//   - 原地替换，PATH 与已有安装位置都不变，不需要接管旧路径；
//   - 自带 SHA-256 校验，brew 安装自动走 brew upgrade。
// 唯一前提是二进制所在目录可写：当年用 sudo 装进 /usr/local/bin 的那种，会在
// CreateTemp 处报 permission denied（实测 exit 1，非交互、不卡密码）。
// 所以策略是：先试 `multica update`，失败再回退官方 install.sh + MULTICA_BIN_DIR。

/** 老版本没有 update 子命令时不能盲试（会以 unknown command 失败并浪费一次网络）。 */
async function multicaUpdateSupported() {
  if (!which('multica')) return false;
  const r = await run('multica', ['update', '--help'], {
    env: baseEnv(),
    timeoutMs: 30000,
    capture: true,
  });
  return r.code === 0;
}

/** 原地升级。成功返回 true；失败由调用方决定是否回退安装器。 */
async function multicaCliUpdate() {
  const before = versionOf('multica');
  log('==> multica CLI 原地升级: multica update');

  // 不用 withProxyRetry：它把任何失败都描述成「直连失败」，而这里最常见的
  // 失败是二进制目录不可写（当年 sudo 装进 /usr/local/bin）。
  let result = await run('multica', ['update'], { env: baseEnv(), timeoutMs: 900000 });

  if (result.code !== 0) {
    const text = `${result.stdout || ''}\n${result.stderr || ''}`;
    if (/permission denied/i.test(text)) {
      log('!! multica update 无法写入自身目录（该二进制可能是 sudo 安装的），改走回退安装器');
    } else if (result.code !== 124 && result.code !== 137 && proxyAvailable) {
      // 超时（124）与 SIGKILL（137，疑似 OOM）都不换代理：重试只会再失败一次。
      log(`!! multica update 失败，改用代理 ${PROXY_HTTP} 重试一次`);
      result = await run('multica', ['update'], { env: proxyEnv(), timeoutMs: 900000 });
    }
  }

  const after = versionOf('multica');
  log(`==> multica 版本: ${before || '未知'} -> ${after || '未知'}`);
  return result.code === 0;
}

/**
 * 官方安装器。up 官方 install.sh 的 detect_os 明确拒绝 MINGW/MSYS/CYGWIN，
 * 因此 Windows 走 install.ps1（上游给出的替代方案）。
 */
async function runMulticaInstaller() {
  if (opts.dryRun) return { code: 0, stdout: '', stderr: '', skipped: true };
  if (IS_WIN) {
    const ps = which('powershell.exe') || which('powershell') || 'powershell.exe';
    // install.ps1 固定写 %USERPROFILE%\.multica\bin，无覆盖变量，不需要注入。
    return withProxyRetry(
      (env) => run(
        ps,
        ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', `irm ${MULTICA_INSTALL_PS1} | iex`],
        { env, timeoutMs: 900000 },
      ),
      'multica install.ps1',
    );
  }

  // POSIX 安装目录必须可写，否则安装器会退到 sudo 分支（见文件顶部注释）。
  try {
    fs.mkdirSync(MULTICA_BIN_DIR, { recursive: true });
  } catch {
    // 下面统一判断可写性
  }
  if (!canWriteDir(MULTICA_BIN_DIR)) {
    log(`!! multica 安装目录不可写: ${MULTICA_BIN_DIR}（请设置 MULTICA_BIN_DIR 指向可写目录）`);
    return { code: 1, stdout: '', stderr: '' };
  }
  // POSIX 安装器结尾用 `command -v multica` 自检。
  ensureMulticaBinOnPath();

  const bash = which('bash') || '/bin/bash';
  return withProxyRetry(
    // 开 pipefail，避免 curl 下载失败被管道右侧的 bash 退出码掩盖。
    (env) => run(bash, ['-c', `set -o pipefail; curl -fsSL ${MULTICA_INSTALL_SH} | bash`], {
      // 管道右侧的 bash 继承父进程环境，因此 MULTICA_BIN_DIR 会传到安装器里。
      env: { ...env, MULTICA_BIN_DIR },
      timeoutMs: 900000,
    }),
    'multica install.sh',
  );
}

function daemonRunning(result) {
  const text = `${result.stdout}\n${result.stderr}`.toLowerCase();
  if (/not running|stopped|inactive|no daemon|未运行/.test(text)) return false;
  return result.code === 0;
}

/**
 * 安装/接管之后核对：用户原始 PATH 上实际命中的 multica 必须是 MULTICA_BIN_DIR
 * 里那个。旧版本常装在 /usr/local/bin（删它要 sudo），若用户 shell 的 PATH 把
 * 该目录排在 ~/.local/bin 之前就会一直跑旧二进制：脚本看着升级成功，用户是旧版。
 * 必须拿 ORIGINAL_PATH 判断——脚本自己会把新目录前置，事后看永远「正确」。
 */
function verifyMulticaResolution() {
  // dry-run 什么都没装，此时的「命中旧版本」是必然结果，不是问题
  if (opts.dryRun) return;
  const want = path.join(MULTICA_BIN_DIR, IS_WIN ? 'multica.exe' : 'multica');
  const dirs = ORIGINAL_PATH.split(path.delimiter).filter(Boolean);
  const hit = dirs
    .map((dir) => path.join(dir, IS_WIN ? 'multica.exe' : 'multica'))
    .find((candidate) => isExecutableFile(candidate));
  if (!hit) return;
  if (realpathSafe(hit) === realpathSafe(want)) return;
  log(`!! 用户 shell 会先命中 ${hit}（不是 ${want}）：那里仍是旧版本 multica`);
  log(`   请把 ${MULTICA_BIN_DIR} 排在 ${path.dirname(hit)} 之前，或删除旧文件：sudo rm -f ${hit}`);
}

async function ensureMultica() {
  const existing = which('multica');

  if (existing) {
    // 首选 CLI 自带 update：原地替换、免 root、不动 PATH。
    if (await multicaUpdateSupported()) {
      if (opts.dryRun) {
        log('[dry-run] multica update（原地升级，免 root）');
        return;
      }
      if (await multicaCliUpdate()) {
        // 原地升级不改安装位置，PATH 命中的仍是同一个文件，无需核对
        return;
      }
      log('!! multica update 未能完成，回退官方安装器（会装到 MULTICA_BIN_DIR）');
    } else {
      log('==> 当前 multica 不支持 update 子命令，直接走官方安装器');
    }

    // 回退：旧版本没有 update，或 update 因权限/网络失败。
    const upgrade = await runMulticaInstaller();
    if (upgrade.code !== 0) {
      failures += 1;
      log(`!! multica 升级失败(退出码 ${upgrade.code})，继续后续步骤`);
      return;
    }
    ensureMulticaBinOnPath();
    // 安装器只写 MULTICA_BIN_DIR。旧版本若还在 /usr/local/bin，PATH 里可能仍
    // 先命中旧路径，于是「升级了但版本没变」，故把旧路径改指向新二进制。
    // 先确认新二进制真的落盘：macOS 走 Homebrew 分支时不写该目录，
    // 此时接管会指向不存在的文件，反而把 multica 弄坏。
    const multicaNewBin = IS_WIN
      ? path.join(MULTICA_BIN_DIR, 'multica.exe')
      : path.join(MULTICA_BIN_DIR, 'multica');
    if (isExecutableFile(multicaNewBin)) {
      await takeoverCommand('multica', existing, multicaNewBin);
    }
    verifyMulticaResolution();
    return;
  }

  log('==> multica 未安装，运行官方安装器');
  const install = await runMulticaInstaller();
  if (install.code !== 0) {
    failures += 1;
    log(`!! multica 安装失败(退出码 ${install.code})`);
    return;
  }
  ensureMulticaBinOnPath();
  // dry-run 下安装器不会真的执行，跳过「安装后命令仍不存在」的检查
  if (!opts.dryRun && !which('multica')) {
    failures += 1;
    log('!! 安装器执行完成但未找到 multica 命令，请检查 PATH');
    return;
  }
  verifyMulticaResolution();

  log(`==> multica setup self-host --server-url ${MULTICA_SERVER_URL} --app-url ${MULTICA_SERVER_URL}`);
  const setup = await run(
    'multica',
    ['setup', 'self-host', '--server-url', MULTICA_SERVER_URL, '--app-url', MULTICA_SERVER_URL],
    { timeoutMs: 600000 },
  );
  if (setup.code !== 0) {
    failures += 1;
    log(`!! multica setup 失败(退出码 ${setup.code})，请查看上方输出`);
  }

}

// ---------------------------------------------------------------------------
// 收尾：所有 agent 更新完成后统一重启一次 multica daemon
// ---------------------------------------------------------------------------
//
// 之前只在「multica CLI 版本变了」时才 restart，codex/claude/dsh 换了版本 daemon
// 并不会重新扫描，导致已升级的 agent 仍以旧二进制在跑。现在统一在末尾 restart，
// daemon 重启时重新扫描 PATH 上的 CLI，并校验它们是否都被注册。
async function restartMulticaDaemon() {
  if (!which('multica')) {
    log('==> 未找到 multica，跳过 daemon restart');
    return;
  }

  // baseEnv() 已剔除代理变量：daemon 是长驻进程，
  // 继承 http_proxy/all_proxy 会把它传给之后每个 agent 子进程（2026-09-23 教训）。
  const status = await run('multica', ['daemon', 'status'], {
    env: baseEnv(),
    timeoutMs: 5000,
    capture: true,
  });
  if (status.timedOut || status.code === 124) {
    failures += 1;
    log('!! 无法确定 daemon 状态（探测超时），不执行启动或重启');
    return;
  }
  if (status.code === 137 || status.signal === 'SIGKILL') {
    failures += 1;
    log('!! daemon status 探测被 SIGKILL 杀掉（疑似 OOM），不执行启动或重启；请检查 dmesg');
    return;
  }

  if (daemonRunning(status)) {
    log('==> multica daemon restart（加载本轮更新的 agent，已清除代理变量）');
    const restart = await run('multica', ['daemon', 'restart'], { env: baseEnv(), timeoutMs: 300000 });
    if (restart.code !== 0) {
      failures += 1;
      log(`!! multica daemon restart 失败(退出码 ${restart.code})`);
      return;
    }
  } else {
    log('==> multica daemon 未运行，执行 daemon start（已清除代理变量）');
    const start = await run('multica', ['daemon', 'start'], { env: baseEnv(), timeoutMs: 300000 });
    if (start.code !== 0) {
      failures += 1;
      log(`!! multica daemon start 失败(退出码 ${start.code})`);
      return;
    }
  }

  if (opts.dryRun) return;
  let after;
  for (let attempt = 0; attempt < 4; attempt += 1) {
    if (attempt > 0) await new Promise((resolve) => setTimeout(resolve, 1000));
    after = await run('multica', ['daemon', 'status'], {
      env: baseEnv(),
      timeoutMs: 5000,
      capture: true,
    });
    if (daemonRunning(after)) break;
  }
  if (!daemonRunning(after)) {
    failures += 1;
    log(`!! daemon 收尾后未通过健康检查（status=${after.code}）：${firstLine(after.stdout) || firstLine(after.stderr) || '无输出'}`);
    return;
  }
  const agentsLine = `${after.stdout}\n${after.stderr}`
    .split('\n')
    .find((line) => /^agents:/i.test(line.trim()));
  log(`    daemon 已运行；注册列表: ${agentsLine ? agentsLine.trim() : '（当前版本未输出 Agents 行）'}`);
  // status 没给出 Agents 行时只提示，不判失败：不同 multica 版本的表格式可能不同
  if (!agentsLine) return;
  for (const want of opts.selectedAgents) {
    if (which(want) && !new RegExp(`(^|[^\\w-])${want}([^\\w-]|$)`, 'i').test(agentsLine || '')) {
      failures += 1;
      log(`!! daemon 未注册 ${want}（PATH 或扫描问题），该 agent 将离线`);
    }
  }
}

// ---------------------------------------------------------------------------
// main
// ---------------------------------------------------------------------------

function previewNpmTool(name, pkg, spec = pkg, workflow = '') {
  const plan = decideInstallPlan(name, pkg);
  if (plan.mode !== 'local' || !workflow) {
    log(`[dry-run] ${name} (${plan.mode}): npm install -g ${spec} --registry=${NPM_REGISTRY} --prefix=${plan.prefix}；校验 ${localBinFor(name)} --version`);
    if (plan.mode === 'migrate') {
      log(`[dry-run] 校验通过后处理旧路径: ${plan.existing}${plan.oldPrefix ? `（npm prefix: ${plan.oldPrefix}）` : ''}`);
    }
  }
  if (workflow) log(`[dry-run] ${workflow}；需要时用 npm 安装 ${spec} 到 ${plan.prefix}`);
}

function previewUpdates() {
  ensureLocalBinOnPath();
  for (const { name, pkg } of NPM_TOOLS) {
    if (selectedTool(name)) previewNpmTool(name, pkg);
  }
  if (selectedTool('dsh')) previewNpmTool('dsh', DSH_PKG, `${DSH_PKG}@${DSH_VERSION || DSH_VERSION_TAG}`);
  if (selectedStage('runtime')) {
    log(`[dry-run] runtime: 检查本地源码及依赖，按需 clone/安装/构建；注册 ${MULTICA_PROFILE} 并冒烟`);
  }
  if (selectedStage('openclaw')) {
    previewNpmTool('openclaw', OPENCLAW_NPM_PACKAGE, `${OPENCLAW_NPM_PACKAGE}@latest`, `${localBinFor('openclaw')} update --yes --json`);
  }
  if (selectedStage('hermes')) {
    log(`[dry-run] hermes: 优先 hermes update --yes，缺失或失败时用官方安装器（HERMES_HOME=${HERMES_HOME}）`);
  }
  if (selectedStage('lark')) {
    previewNpmTool('lark-cli', LARK_CLI_NPM_PACKAGE, `${LARK_CLI_NPM_PACKAGE}@latest`, `${localBinFor('lark-cli')} update --json`);
  }
  if (selectedStage('multica')) {
    log(`[dry-run] multica: 优先原地 update，缺失或失败时用官方安装器（落点 ${MULTICA_BIN_DIR}）`);
  }
  if (selectedStage('multica') || which('multica')) {
    log('[dry-run] 更新全部通过后，才检查并启动或重启 multica daemon');
  }
  log('==> 预览完成；未运行安装、查询 registry 或写入文件');
  return 0;
}

async function main() {
  parseArgs(process.argv.slice(2));
  if (opts.help) {
    printHelp();
    return 0;
  }
  if (opts.parseError) {
    log('!! 参数无效，已中止（使用 --help 查看用法）');
    return 1;
  }

  log('========== agent-weekly-update 开始 ==========');
  log(`==> 参数: ${opts.dryRun ? 'dry-run ' : ''}${opts.forceRebuild ? 'force-rebuild ' : ''}${opts.existsOnly ? 'exists ' : ''}（解析 agent 选择）`);

  // agent 选择必须在任何安装动作之前定下来：默认只有 dsh
  if (!resolveSelection()) {
    log('!! agent 选择无效，请用 --help 查看可选值');
    return 1;
  }
  log(`==> 本轮更新 agents: ${opts.selectedAgents.join(' ')}` +
      `${opts.stages.size > 0 ? `（附加阶段: ${[...opts.stages].join(' ')}）` : ''}`);
  if (opts.selectedAgents.length === 0 && opts.stages.size === 0) {
    log('==> 没有可更新的工具，跳过所有操作');
    return 0;
  }

  if (opts.dryRun) return previewUpdates();
  const lock = path.join(LOG_DIR, 'weekly-update.lock');
  try {
    fs.mkdirSync(LOG_DIR, { recursive: true });
    fs.mkdirSync(lock);
  } catch (err) {
    log(`!! 无法获取运行锁 ${lock} (${err.code})；如有其它更新正在执行，请等待它结束`);
    return 1;
  }
  logWrites = true;
  try {
    return await applySelectedUpdates();
  } finally {
    logWrites = false;
    try { fs.rmdirSync(lock); } catch (err) { log(`!! 无法释放运行锁 ${lock}: ${err.code}`); }
  }
}

async function applySelectedUpdates() {
  ensureLocalBinOnPath();
  await detectProxy();
  await diagnose();

  // 更新前可用内存预检：过低时跳过本轮（返回 2），避免升级过程被 OOM 杀掉。
  if (memoryPrecheck() === 2) {
    failures += 1;
    log(`==> 本轮完成，可用内存不足，已跳过全部更新`);
    return 1;
  }

  for (const tool of NPM_TOOLS) {
    if (selectedTool(tool.name)) await ensureNpmTool(tool);
  }
  // dsh 单独处理：直接装 latest，并带安装方式迁移与自检
  let dshFailed = false;
  if (selectedTool('dsh')) {
    const prior = failures;
    await ensureDsh();
    dshFailed = failures !== prior || !which('npm');
  }

  if (selectedStage('runtime')) {
    if (dshFailed) log('!! dsh 阶段失败，跳过依赖它的 runtime 阶段');
    else await ensureRuntime();
  }
  if (selectedStage('openclaw')) await ensureOpenclaw();
  if (selectedStage('hermes')) await ensureHermes();
  if (selectedStage('lark')) await ensureLark();
  if (selectedStage('multica')) await ensureMultica();

  // 所有 agent 更新完再统一重启一次 daemon（不再在每个阶段里各自 restart）
  if (failures === 0) await restartMulticaDaemon();
  else log('!! 更新阶段失败，不启动或重启 daemon');

  log(`==> 本轮完成${failures > 0 ? `，有 ${failures} 个步骤失败` : '，全部成功'}`);
  return failures > 0 ? 1 : 0;
}

const isDirectRun = process.argv[1] &&
  path.resolve(process.argv[1]) === path.resolve(fileURLToPath(import.meta.url));

if (isDirectRun) {
  main()
    .then((code) => {
      process.exitCode = code;
    })
    .catch((err) => {
      log(`!! 未捕获异常: ${err && err.stack ? err.stack : err}`);
      process.exitCode = 1;
    });
}

export {
  IS_WIN,
  LOCAL_BIN,
  LOCAL_PREFIX,
  LOG_FILE,
  NPM_TOOLS,
  NPM_REGISTRY,
  baseEnv,
  cleanupNpmStaging,
  compareVersionsSafe,
  decideInstallPlan,
  diagnose,
  dirHasEntries,
  ensureDsh,
  ensureHermes,
  ensureMultica,
  ensureNpmTool,
  ensureOpenclaw,
  ensurePnpm,
  ensureRuntime,
  ensureRuntimeBuildAllowlist,
  expandHome,
  firstLine,
  isInside,
  localBinFor,
  log,
  main,
  memoryPrecheck,
  npmGlobalNodeModules,
  npmLatestVersion,
  probePort,
  proxyEnv,
  realpathSafe,
  resolveRuntimeDir,
  restartMulticaDaemon,
  resolveSelection,
  ensureLark,
  hermesVersion,
  larkCliVersion,
  openclawVersion,
  pluginDshRange,
  run,
  runtimeState,
  satisfiesDsh,
  selectedStage,
  selectedTool,
  semverOf,
  takeoverCommand,
  versionOf,
  which,
  withProxyRetry,
};
