#!/usr/bin/env bash
# agent-weekly-update.sh — 定时升级本地 agent 工具链（macOS / Linux，不兼容 Windows）
#
# 覆盖：
#   reasonix / codex / claude / dsh   npm 全局安装（默认装到 ~/.local，已装则原地）
#   dsh-multica-runtime               目录解析、按需安装构建、注册、冒烟
#   openclaw                          npm 全局安装到 ~/.local，自带 update 升级（位于 lark-cli 之前）
#   hermes                            官方安装器 / 自带 update，升级到当前用户（位于 lark-cli 之前）
#   lark-cli                          缺失即装到 ~/.local，自带 update 同步 skills
#   multica                           CLI 安装/升级 + self-host 配置 + daemon 状态/启停
#
# 约定：
#   - 日志写 ~/.local/state/weekly-update.log，同时输出到终端
#   - 单步失败只计数，不中断后续步骤；末尾有失败则 exit 1
#   - 代理默认不用；网络步骤直连失败且本机代理可达时，带代理重试一次
#   - daemon 相关命令一律剔除代理变量，避免长驻进程继承（2026-09-23 教训）
#   - 默认只更新 dsh + runtime；用 --agents 选择其它 agent，--all 更新全部，
#     --exists 只更新本机已安装的 agent
#   - 所有 agent 更新完成后，统一执行一次 multica daemon restart
#   - openclaw / hermes 视为 agent，但安装步骤固定在 lark-cli 之前执行
#
# 调度：
#   30 2 * * * /usr/bin/env bash /path/to/agent-weekly-update.sh
#
# 用法：
#   bash agent-weekly-update.sh [--agents dsh|all|reasonix,codex,...] [--all|--exists]
#                              [--dry-run] [--force-rebuild] [--help]
#
# 环境变量：
#   PROXY_HTTP / PROXY_SOCKS   默认 http://127.0.0.1:7890 / socks5://127.0.0.1:7891
#   DSH_MULTICA_RUNTIME        插件目录，优先级最高
#   MULTICA_PROFILE            默认 multica
#
# 兼容性说明：
#   - 按 bash 3.2 编写（macOS 自带版本）：不使用关联数组、mapfile、${var,,}
#   - macOS 无 timeout 命令时自动降级为「后台 + 定时 kill」，超时返回 124
#   - 超时降级模式下命令输出在结束后统一显示（有 timeout/gtimeout 时实时）

set -u

# >>> AWU_RESOLVER_BEGIN（由 node tools/embed-resolver.mjs 生成，勿手改）

awu_write_resolver() {
    local dest="$1"
    mkdir -p "$(dirname "$dest")" 2>/dev/null || return 1
    # 每次覆盖写：只写一次会在脚本升级后继续复用旧解析器，
    # 使新逻辑（如回滚方向）被静默忽略。13KB 的写入可忽略不计。
    cat >"$dest" <<'AWU_RESOLVER_EOF'
'use strict'
// DSH 版本解析器（无第三方依赖）。
//
// 存在的意义：npm 解析 semver 范围时会排除预发布版，
// `>=0.2.2-rc.1 <0.4.0` 只命中 0.2.2-rc.x；而 DSH 自己判定插件兼容性时用的是
// semver.satisfies(range, { includePrerelease: true })，0.3.0-rc.1 是合格的。
// 两边语义不一致，所以「跟随插件 peer 范围装 dsh」永远不会升到 0.3。
// 这里先把候选版本枚举出来，再按 DSH 的语义筛选，绝不能把这个范围直接交给 npm。

const { createRequire } = require('node:module')
const fs = require('node:fs')
const crypto = require('node:crypto')

// 内容指纹：单文件部署时用于缓存文件名，保证脚本更新后不会继续用旧副本。
// （踩过：缓存里留着旧解析器，新脚本的回滚参数被静默忽略。）
const RESOLVER_REVISION = crypto
  .createHash('sha256')
  .update(fs.readFileSync(__filename, 'utf8'))
  .digest('hex')
  .slice(0, 12)

function loadSemver() {
  if (process.env.AWU_FORCE_FALLBACK === '1') return null
  const candidates = [
    process.env.AWU_SEMVER_ROOT,
    '/opt/homebrew/lib/node_modules/npm',
    '/usr/local/lib/node_modules/npm',
    '/usr/lib/node_modules/npm',
  ].filter(Boolean)
  for (const root of candidates) {
    try {
      return createRequire(root + '/').require('semver')
    } catch {
      // 换下一个位置
    }
  }
  return null
}

const SEMVER = loadSemver()

// ---------------------------------------------------------------------------
// 内置 semver 实现：与 node-semver 的 includePrerelease 语义逐位对齐
// （已用 2000+ 组真实版本/范围做过差分验证，见测试）
// ---------------------------------------------------------------------------

function parse(v) {
  const m = /^v?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?$/.exec(String(v).trim())
  if (!m) return null
  return { major: +m[1], minor: +m[2], patch: +m[3], pre: m[4] ? m[4].split('.') : [] }
}

function comparePre(a, b) {
  if (a.length === 0 && b.length === 0) return 0
  if (a.length === 0) return 1
  if (b.length === 0) return -1
  for (let i = 0; i < Math.max(a.length, b.length); i += 1) {
    const x = a[i]
    const y = b[i]
    if (x === undefined) return -1
    if (y === undefined) return 1
    const xn = /^\d+$/.test(x)
    const yn = /^\d+$/.test(y)
    if (xn && yn) {
      if (+x !== +y) return +x < +y ? -1 : 1
      continue
    }
    if (xn) return -1
    if (yn) return 1
    if (x !== y) return x < y ? -1 : 1
  }
  return 0
}

function compare(a, b) {
  const pa = parse(a)
  const pb = parse(b)
  if (!pa || !pb) throw new Error(`invalid version: ${!pa ? a : b}`)
  for (const k of ['major', 'minor', 'patch']) if (pa[k] !== pb[k]) return pa[k] < pb[k] ? -1 : 1
  return comparePre(pa.pre, pb.pre)
}

function str(p) {
  return `${p.major}.${p.minor}.${p.patch}${p.pre.length ? '-' + p.pre.join('.') : ''}`
}

const isX = (s) => s === undefined || s === '' || s === '*' || s === 'x' || s === 'X'
const M = (major, minor, patch, pre) => ({ major, minor, patch, pre: pre || [] })

// 解析可能省略段位的版本号：1 / 1.2 / 1.2.3 / 1.2.3-rc.1 / 1.2.x
function parsePartial(text) {
  const m = /^v?(\d+|[xX*])(?:\.(\d+|[xX*]))?(?:\.(\d+|[xX*]))?(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?$/.exec(String(text).trim())
  if (!m) return null
  const [, a, b, c, pre] = m
  return {
    major: isX(a) ? undefined : +a,
    minor: isX(b) ? undefined : +b,
    patch: isX(c) ? undefined : +c,
    pre: pre ? pre.split('.') : [],
    hasPre: pre !== undefined,
  }
}

// 段位缺失时下界补 -0（node-semver：>=1.2 等价于 >=1.2.0-0）
function lowerBound(p) {
  const missing = p.minor === undefined || p.patch === undefined
  return M(p.major || 0, p.minor || 0, p.patch || 0, p.hasPre ? p.pre : missing ? ['0'] : [])
}

// 段位缺失时上界是「下一段」再加 -0
function nextBoundary(p, part) {
  if (part === 'major') return M((p.major || 0) + 1, 0, 0, ['0'])
  if (part === 'minor') return M(p.major || 0, (p.minor || 0) + 1, 0, ['0'])
  return M(p.major || 0, p.minor || 0, (p.patch || 0) + 1, ['0'])
}

function comparators(token) {
  const m = /^(>=|<=|>|<|=|\^|~>|~)?\s*(.*)$/.exec(token)
  const op = m[1] || ''
  const p = parsePartial(m[2])
  if (!p) throw new Error(`unsupported range token: ${token}`)
  if (p.major === undefined) return [] // * / x -> 无约束
  const lo = lowerBound(p)
  const patchMissing = p.patch === undefined
  const minorMissing = p.minor === undefined
  const wildcardUpper = () => {
    if (minorMissing) return nextBoundary(p, 'major')
    if (patchMissing) return nextBoundary(p, 'minor')
    return null
  }
  switch (op) {
    case '':
    case '=': {
      const hi = wildcardUpper()
      return hi
        ? [{ op: '>=', ver: str(lo) }, { op: '<', ver: str(hi) }]
        : [{ op: '=', ver: str(lo) }]
    }
    case '>': {
      // `>1.2` 展开成 `>=1.3.0-0`；`>1.2.3`（含预发布）保持严格大于
      const hi = wildcardUpper()
      return hi ? [{ op: '>=', ver: str(hi) }] : [{ op: '>', ver: str(lo) }]
    }
    case '>=':
      return [{ op: '>=', ver: str(lo) }]
    case '<':
      return [{ op: '<', ver: str(lo) }]
    case '<=': {
      const hi = wildcardUpper()
      return [{ op: '<', ver: str(hi || lo) }].map((c) => (hi ? c : { op: '<=', ver: str(lo) }))
    }
    case '^': {
      let hi
      if (minorMissing || p.major !== 0) hi = nextBoundary(p, 'major')
      else if (patchMissing) hi = nextBoundary(p, 'minor')
      else if (p.minor !== 0) hi = nextBoundary(p, 'minor')
      else hi = nextBoundary(p, 'patch')
      return [{ op: '>=', ver: str(lo) }, { op: '<', ver: str(hi) }]
    }
    case '~':
    case '~>': {
      const hi = minorMissing ? nextBoundary(p, 'major') : nextBoundary(p, 'minor')
      return [{ op: '>=', ver: str(lo) }, { op: '<', ver: str(hi) }]
    }
    default:
      throw new Error(`unsupported operator: ${op}`)
  }
}

function test(version, op, ver) {
  const c = compare(version, ver)
  switch (op) {
    case '=': return c === 0
    case '>': return c > 0
    case '>=': return c >= 0
    case '<': return c < 0
    case '<=': return c <= 0
    default: throw new Error(`bad op ${op}`)
  }
}

function satisfiesFallback(version, range) {
  if (!parse(version)) return false
  for (const group of String(range).split('||')) {
    const text = group.trim()
    if (text === '') continue
    let comps = []
    let ok = true
    const hyphen = /^(\S+)\s+-\s+(\S+)$/.exec(text)
    if (hyphen) {
      const lo = parsePartial(hyphen[1])
      const hi = parsePartial(hyphen[2])
      if (!lo || !hi) throw new Error(`invalid hyphen range: ${text}`)
      if (lo.major !== undefined) comps.push({ op: '>=', ver: str(lowerBound(lo)) })
      if (hi.major !== undefined) {
        comps.push(
          hi.patch === undefined
            ? { op: '<', ver: str(hi.minor === undefined ? nextBoundary(hi, 'major') : nextBoundary(hi, 'minor')) }
            : { op: '<=', ver: str(lowerBound(hi)) },
        )
      }
    } else {
      for (const token of text.replace(/(>=|<=|>|<|=|\^|~)\s+/g, '$1').split(/\s+/).filter(Boolean)) {
        comps.push(...comparators(token))
      }
    }
    for (const c of comps) {
      if (!test(version, c.op, c.ver)) {
        ok = false
        break
      }
    }
    if (ok) return true
  }
  return false
}

// ---------------------------------------------------------------------------

const OPTS = { includePrerelease: true }

function satisfies(version, range) {
  if (!parse(version)) return false
  if (SEMVER) return SEMVER.satisfies(version, range, OPTS)
  return satisfiesFallback(version, range)
}

function compareVersions(a, b) {
  if (SEMVER) return SEMVER.compare(a, b)
  return compare(a, b)
}

function sortDesc(list) {
  return [...list].sort((a, b) => compareVersions(b, a))
}

function readJson(file, fallback) {
  try {
    return JSON.parse(fs.readFileSync(file, 'utf8'))
  } catch {
    return fallback
  }
}

function writeJson(file, value) {
  fs.writeFileSync(file, JSON.stringify(value))
}

// 插件约束：engines.dsh 单独生效（与 DSH 的判定顺序一致），否则取全部 dsh-* peer。
// 返回 '' 表示插件没有可用的声明（交给最新版兜底）。
function pluginRange(manifest) {
  if (!manifest || typeof manifest !== 'object') return ''
  const engines = manifest.engines && typeof manifest.engines === 'object' ? manifest.engines : {}
  if (typeof engines.dsh === 'string' && engines.dsh.trim()) return engines.dsh.trim()
  const peers = manifest.peerDependencies && typeof manifest.peerDependencies === 'object' ? manifest.peerDependencies : {}
  const ranges = []
  for (const key of Object.keys(peers)) {
    if (key !== '@deepseek-ai/dsh' && !key.startsWith('@deepseek-ai/dsh-')) continue
    const r = peers[key]
    if (['workspace:^', 'workspace:~', 'workspace:*'].includes(r)) return ''
    if (typeof r === 'string' && r.trim()) ranges.push(r.trim())
  }
  if (ranges.length === 0) return ''
  // 与 DSH 一致：每个 dsh-* peer 都必须成立
  return ranges.join(' ')
}

// 与本机 node 版本比对。未声明 engines.node 视为不拦（npm 也不会拦）。
function nodeAdmits(nodeVersion, engines) {
  const range = engines && typeof engines === 'object' ? engines.node : undefined
  if (typeof range !== 'string' || !range.trim()) return true
  return satisfies(nodeVersion, range.trim())
}

// 从 registry 的 packument 抽出需要的字段：
//   <versionsFile> = ["0.2.2-rc.5", ...]   <enginesFile> = {"0.3.0-rc.1":{"node":"..."}}
function cmdFromPackument(packumentPath, versionsPath, enginesPath) {
  const doc = readJson(packumentPath, null)
  if (!doc || typeof doc !== 'object') return 2
  const table = doc.versions && typeof doc.versions === 'object' ? doc.versions : {}
  const versions = Object.keys(table).filter((v) => parse(v))
  const engines = {}
  for (const v of versions) {
    const e = table[v] && table[v].engines
    if (e && typeof e === 'object' && typeof e.node === 'string') engines[v] = { node: e.node }
  }
  writeJson(versionsPath, versions)
  writeJson(enginesPath, engines)
  const latest = doc['dist-tags'] && doc['dist-tags'].latest
  process.stdout.write(typeof latest === 'string' ? latest : '')
  return 0
}

// 版本稳定性分层：正式版 > rc > beta > alpha > 其它预发布。
// 为什么不能只按 semver 大小排：0.2.3-alpha.4 > 0.2.2-rc.5，但 alpha 是更不稳定的
// 早期预览，自动升级脚本把生产机从 rc 拖到 alpha 是错的。
function tier(version) {
  const p = parse(version)
  if (!p) return 9
  if (p.pre.length === 0) return 0
  const head = p.pre[0]
  if (head === 'rc') return 1
  if (head === 'beta') return 2
  if (head === 'alpha') return 3
  return 4
}

// 按「先稳定层、再版本号」排序（高优先在前）
function sortByPreference(list) {
  return [...list].sort((a, b) => {
    const ta = tier(a)
    const tb = tier(b)
    if (ta !== tb) return ta - tb
    return compareVersions(b, a)
  })
}

// 选出要安装的 dsh 版本。
//   range  插件声明的 dsh 范围（'' 表示没有声明 -> 跟随 latest 标签）
//   latest dist-tags.latest（range 为空时作为上界，避免越到更新的频道）
//   skip   逗号分隔的排除列表
//   below  只接受严格低于此版本（回滚用：绝不「回滚」到更新的预发布版）
// 输出：PICK <v> / NONE
function cmdPick(versionsPath, enginesPath, nodeVersion, range, latest, skip, below) {
  const all = readJson(versionsPath, [])
  const engines = readJson(enginesPath, {})
  if (!Array.isArray(all) || all.length === 0) {
    process.stdout.write('NONE')
    return
  }
  const excluded = new Set(String(skip || '').split(',').map((s) => s.trim()).filter(Boolean))
  const admits = (v) => {
    if (typeof v !== 'string' || !parse(v) || excluded.has(v)) return false
    // 回滚只往低版本走：装 0.3.0-rc.1 失败时不能「回滚」到更新的 0.3.0-rc.2，
    // 那是未经本机验证的前瞻版本，比失败本身更危险。
    if (below) {
      try {
        if (compareVersions(v, below) >= 0) return false
      } catch {
        return false
      }
    }
    if (range) {
      let ok = false
      try {
        ok = satisfies(v, range)
      } catch {
        ok = false
      }
      if (!ok) return false
    } else if (latest && compareVersions(v, latest) > 0) {
      return false
    }
    const e = engines[v]
    return e === undefined ? true : nodeAdmits(nodeVersion, e)
  }

  const candidates = all.filter(admits)
  if (candidates.length === 0) {
    process.stdout.write('NONE')
    return
  }
  // 首次安装：优先维护者的 latest 标签（官方认可的当前通道），
  // 它被拒绝时再按稳定性分层往下找。
  if (!below && latest && candidates.includes(latest)) {
    process.stdout.write('PICK ' + latest)
    return
  }
  const [best] = sortByPreference(candidates)
  process.stdout.write('PICK ' + best)
}

function cmdSat(version, range) {
  let ok = false
  try {
    ok = satisfies(version, range)
  } catch {
    ok = false
  }
  process.stdout.write(ok ? 'yes' : 'no')
}

module.exports = {
  satisfies,
  compareVersions,
  sortDesc,
  pluginRange,
  nodeAdmits,
  readJson,
  parse,
  satisfiesFallback,
  tier,
  sortByPreference,
}

if (require.main === module) {
  const [cmd, ...rest] = process.argv.slice(2)
  let code = 0
  try {
    if (cmd === 'range') process.stdout.write(pluginRange(readJson(rest[0], null)))
    else if (cmd === 'pick') cmdPick(rest[0], rest[1], rest[2], rest[3] || '', rest[4] || '', rest[5] || '', rest[6] || '')
    else if (cmd === 'packument') code = cmdFromPackument(rest[0], rest[1], rest[2])
    else if (cmd === 'sat') cmdSat(rest[0], rest[1] || '')
    else {
      process.stderr.write(`unknown command: ${cmd}\n`)
      code = 2
    }
  } catch (err) {
    process.stderr.write(`resolver: ${err && err.message ? err.message : err}\n`)
    code = 3
  }
  process.exitCode = code
}
AWU_RESOLVER_EOF
}
# <<< AWU_RESOLVER_END


IS_WIN=0
HOME_DIR="${HOME:-}"
LOCAL_PREFIX="$HOME_DIR/.local"
LOCAL_BIN="$LOCAL_PREFIX/bin"
LOG_DIR="$LOCAL_PREFIX/state"
LOG_FILE="$LOG_DIR/weekly-update.log"

NPM_REGISTRY="https://registry.npmmirror.com/"
PROXY_HTTP="${PROXY_HTTP:-http://127.0.0.1:7890}"
PROXY_SOCKS="${PROXY_SOCKS:-http://127.0.0.1:7891}"
MULTICA_PROFILE="${MULTICA_PROFILE:-multica}"
MULTICA_SERVER_URL="https://mica.os-uat.tcredit.com"
MULTICA_INSTALL_SH="https://raw.githubusercontent.com/multica-ai/multica/main/scripts/install.sh"
# multica CLI 的落点。官方 install.sh 的 install_cli_binary 先试
# ${MULTICA_BIN_DIR:-/usr/local/bin}：不可写且本机有 sudo 时直接 `sudo mv`，
# 非 root 用户在 cron 或无人值守场景下会永久卡在密码提示（2026-12-15 实测）。
# 所以这里显式指定用户可写目录，绝不让安装器走进 sudo 分支。
MULTICA_BIN_DIR="${MULTICA_BIN_DIR:-$LOCAL_BIN}"
# 记录用户进入本脚本时的原始 PATH：脚本自己会把 $LOCAL_BIN / $MULTICA_BIN_DIR
# 前置，事后看 PATH 永远「正确」，掩盖了用户 shell 仍命中旧 multica 的事实。
ORIGINAL_PATH="$PATH"
RUNTIME_REPO="https://github.com/yujipeng/dsh-multica-runtime"

# dsh 版本策略（2026-12-19 改版）
#
# 用户要求：dsh 直接装 npm 的 latest，不再按插件 engines.dsh / node 范围挑版本。
# 插件跟不上就改插件（engines.dsh、peers、devDependencies 与代码），而不是让
# 脚本留在旧版本上。旧的「按插件范围筛 + 失败回滚到低版本」逻辑已移除。
#
# 仍保留两个应急开关（一般不需要）：
#   DSH_VERSION=0.3.0-rc.4              钉死某个确切版本
#   DSH_VERSION_TAG=next                跟随其它 dist-tag（默认 latest）
#   DSH_NPM_PACKAGE=@deepseek-ai/dsh    换包名（测试用）
DSH_NPM_PACKAGE="${DSH_NPM_PACKAGE:-@deepseek-ai/dsh}"
DSH_VERSION_TAG="${DSH_VERSION_TAG:-latest}"
DSH_VERSION="${DSH_VERSION:-}"
# npm 11 默认拦截 install scripts；这几个原生模块不跑脚本会缺编译产物
DSH_ALLOW_SCRIPTS="${DSH_ALLOW_SCRIPTS:-@deepseek-ai/dsh-subprocess-local,koffi,node-pty,protobufjs}"

DRY_RUN=0
FORCE_REBUILD=0
AGENTS=""          # 空 = 用默认（dsh）；具体由 resolve_agents 填充
AGENTS_GIVEN=0     # 用户是否显式指定过 --agents/--only/--all
EXISTS_ONLY=0      # --exists：只更新本机已安装的 agent
SHOW_HELP=0

failures=0
proxy_ok=0
npm_missing_reported=0
TIMEOUT_BIN=""

# 可被 --agents 选择的 agent（顺序即安装顺序；--exists 也按此列表探测）
ALL_AGENTS="reasonix codex claude dsh openclaw hermes"
# 在 main 的工具循环里直接安装的 agent（openclaw/hermes 由后面的阶段函数按顺序执行）
NPM_AGENT_TOOLS="reasonix codex claude dsh"
DEFAULT_AGENTS="dsh"

# ---------------------------------------------------------------------------
# 基础工具
# ---------------------------------------------------------------------------

log() {
    local line
    line="[$(date '+%F %T')] $*"
    printf '%s\n' "$line"
    printf '%s\n' "$line" >>"$LOG_FILE" 2>/dev/null
}

# 仅供被 $(...) 捕获的函数内部使用：终端输出走 stderr，避免污染返回的版本号
log_err() {
    log "$@" >&2
}

usage() {
    cat <<EOF
用法: bash agent-weekly-update.sh [选项]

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
更新完成后统一执行一次 multica daemon restart，让 daemon 重新扫描到新版本 CLI
日志文件: $LOG_FILE
示例:
  bash $(cd "$(dirname "$0")" && pwd)/agent-weekly-update.sh              # 只更新 dsh + runtime
  bash $(cd "$(dirname "$0")" && pwd)/agent-weekly-update.sh --all        # 更新全部
  bash $(cd "$(dirname "$0")" && pwd)/agent-weekly-update.sh --agents codex,claude
  bash $(cd "$(dirname "$0")" && pwd)/agent-weekly-update.sh --exists     # 只更新已安装的 agent
调度示例: 30 2 * * * /usr/bin/env bash $(cd "$(dirname "$0")" && pwd)/agent-weekly-update.sh --all
EOF
}

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --dry-run) DRY_RUN=1 ;;
            --force-rebuild) FORCE_REBUILD=1 ;;
            --agents)
                shift
                AGENTS="${1:-}"
                AGENTS_GIVEN=1
                ;;
            --agents=*) AGENTS="${1#--agents=}"; AGENTS_GIVEN=1 ;;
            --all) AGENTS="all"; AGENTS_GIVEN=1 ;;
            --exists) EXISTS_ONLY=1 ;;
            # --only 是旧参数名，保留兼容：同样可选 agent 名，另支持 runtime/multica/npm
            --only)
                shift
                AGENTS="${1:-}"
                AGENTS_GIVEN=1
                ;;
            --only=*) AGENTS="${1#--only=}"; AGENTS_GIVEN=1 ;;
            --help|-h) SHOW_HELP=1 ;;
            *) log "!! 未知参数: $1（使用 --help 查看用法）" ;;
        esac
        shift
    done
}

# ---------------------------------------------------------------------------
# agent 选择
# ---------------------------------------------------------------------------
#
# --agents 描述「更新哪些 agent」，另外还可显式点名 runtime / lark / multica：
#   - 默认（无参数）只更新 dsh + runtime，然后统一重启 multica daemon；
#   - --all 安装/更新全部 agent（reasonix/codex/claude/dsh/openclaw/hermes），
#     并重建 runtime、更新 lark-cli 与 multica CLI；
#   - --exists 探测本机已安装的 agent，只更新其中存在的那些（含缺失的 openclaw/hermes 不安装）；
#   - openclaw / hermes 是合法 agent 名，也可单独 --agents openclaw,hermes。
SELECTED_AGENTS=""   # 归一化后的 agent 列表（空格分隔）
SELECTED_STAGES=""   # runtime / openclaw / hermes / lark / multica

is_known_agent() {
    case " $ALL_AGENTS " in
        *" $1 "*) return 0 ;;
    esac
    return 1
}

resolve_selection() {
    local raw names="" tok stages="" bad="" want_all=0

    if [ "$EXISTS_ONLY" = 1 ]; then
        # --exists：沿 ALL_AGENTS 逐个探测可执行文件；本地 ~/.local/bin 也算
        # （resolve_selection 在 PATH 前置之前执行，必须显式检查该目录）。
        # 注意：--exists 只更新已存在的 agent，不额外附带 runtime/lark/multica；
        # 末尾仍统一执行 multica daemon restart。
        for tok in $ALL_AGENTS; do
            if command -v "$tok" >/dev/null 2>&1 || [ -x "$LOCAL_BIN/$tok" ]; then
                names="$names $tok"
            fi
        done
        names="${names# }"
        if [ -n "$names" ]; then
            log "==> --exists 检测到已安装的 agent: $names"
        else
            log "==> --exists 未检测到任何已安装的 agent（仅执行 multica daemon restart）"
        fi
        # 与显式 --agents 一样，由选中 agent 反推阶段（dsh -> runtime 等）
        if [ -z "$names" ]; then
            SELECTED_AGENTS=""
            SELECTED_STAGES=""
            return 0
        fi
    elif [ "$AGENTS_GIVEN" = 0 ]; then
        SELECTED_AGENTS="$DEFAULT_AGENTS"
        SELECTED_STAGES="runtime"
        return 0
    else
        raw="$(printf '%s' "$AGENTS" | tr ',' ' ')"
        for tok in $raw; do
            case "$tok" in
                all|npm) want_all=1 ;;
                runtime) stages="$stages runtime" ;;
                lark|lark-cli) stages="$stages lark" ;;
                multica)  stages="$stages multica" ;;
                *)
                    if is_known_agent "$tok"; then
                        case " $names " in
                            *" $tok "*) ;;
                            *) names="$names $tok" ;;
                        esac
                    else
                        bad="$bad $tok"
                    fi
                    ;;
            esac
        done

        if [ -n "$bad" ]; then
            log "!! 未知 agent:${bad}（可选 agent: ${ALL_AGENTS} all；附加阶段: runtime lark multica）" >&2
            return 1
        fi

        if [ "$want_all" = 1 ]; then
            names="$ALL_AGENTS"
            stages="$stages runtime lark multica"
        fi
    fi

    # 由选中的 agent 反推必须执行的阶段：
    #   dsh -> runtime；openclaw -> openclaw 阶段；hermes -> hermes 阶段。
    case " $names " in
        *" dsh "*) case " $stages " in *" runtime "*) ;; *) stages="$stages runtime" ;; esac ;;
    esac
    case " $names " in
        *" openclaw "*) case " $stages " in *" openclaw "*) ;; *) stages="$stages openclaw" ;; esac ;;
    esac
    case " $names " in
        *" hermes "*) case " $stages " in *" hermes "*) ;; *) stages="$stages hermes" ;; esac ;;
    esac

    # 统一成固定展示/执行顺序（main 的实际执行顺序由 stage_selected 调用点决定）
    local ordered="" s
    for s in runtime openclaw hermes lark multica; do
        case " $stages " in
            *" $s "*) ordered="$ordered $s" ;;
        esac
    done
    stages="$ordered"

    SELECTED_AGENTS="${names# }"
    SELECTED_STAGES="${stages# }"
    return 0
}

stage_selected() {
    case " $SELECTED_STAGES " in
        *" $1 "*) return 0 ;;
    esac
    return 1
}

tool_selected() {
    case " $SELECTED_AGENTS " in
        *" $1 "*) return 0 ;;
    esac
    return 1
}

expand_home() {
    case "$1" in
        "~") printf '%s\n' "$HOME_DIR" ;;
        "~/"*) printf '%s\n' "$HOME_DIR/${1#\~/}" ;;
        *) printf '%s\n' "$1" ;;
    esac
}

# 纯 bash 解析符号链接并规范化路径（macOS 无 GNU realpath）
resolve_path() {
    local p="$1" n=0 t dir base
    while [ -L "$p" ] && [ "$n" -lt 40 ]; do
        t="$(readlink "$p")"
        case "$t" in
            /*) p="$t" ;;
            *) p="$(dirname "$p")/$t" ;;
        esac
        n=$((n + 1))
    done
    # 规范化 bin/../lib 这类路径，否则 prefix 前缀匹配会失败
    dir="$(dirname "$p")"
    base="$(basename "$p")"
    if [ -d "$dir" ]; then
        dir="$(cd "$dir" && pwd -P)"
    fi
    printf '%s\n' "$dir/$base"
}

can_write_dir() {
    [ -d "$1" ] && [ -w "$1" ]
}

file_mtime() {
    stat -f %m "$1" 2>/dev/null || stat -c %Y "$1" 2>/dev/null || echo 0
}

dir_newest() {
    local d="$1" newest=0 t f
    [ -d "$d" ] || { printf '0\n'; return 0; }
    while IFS= read -r f; do
        t="$(file_mtime "$f")"
        if [ "${t:-0}" -gt "$newest" ] 2>/dev/null; then
            newest="$t"
        fi
    done < <(find "$d" -type f -not -path "*/node_modules/*" -not -path "*/.git/*" 2>/dev/null)
    printf '%s\n' "$newest"
}

# ---------------------------------------------------------------------------
# 解析器（只服务插件 engines.dsh 的兼容性自检；dsh 版本不再由它挑选）
# ---------------------------------------------------------------------------
#
# 解析器落点优先级：
#   1) 显式 AWU_RESOLVER
#   2) 脚本同目录的 tools/（仓库内运行）
#   3) 脚本同目录的 .awu/（部署时脚本自带解析器）
#   4) 从脚本内嵌副本解出来（单文件拷贝到 ~/.local/bin 的场景）
AWU_EMBEDDED_RESOLVER=""

resolver_path() {
    local self_dir
    # BASH_SOURCE 可能是 /dev/fd/N（脚本经 source/进程替换执行时），此时没有可靠的
    # 同目录可查，直接走内嵌副本；路径不可解析也不应该让整个 dsh 阶段失败。
    self_dir="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)" || self_dir=""

    if [ -n "${AWU_RESOLVER:-}" ] && [ -f "$AWU_RESOLVER" ]; then
        printf '%s\n' "$AWU_RESOLVER"
        return 0
    fi
    if [ -n "$self_dir" ] && [ -f "$self_dir/tools/dsh-version-resolver.cjs" ]; then
        printf '%s\n' "$self_dir/tools/dsh-version-resolver.cjs"
        return 0
    fi
    if [ -n "$self_dir" ] && [ -f "$self_dir/.awu/dsh-version-resolver.cjs" ]; then
        printf '%s\n' "$self_dir/.awu/dsh-version-resolver.cjs"
        return 0
    fi

    # 单文件部署：把内嵌副本写到用户缓存目录（只写一次）
    if [ -z "$AWU_EMBEDDED_RESOLVER" ]; then
        AWU_EMBEDDED_RESOLVER="${XDG_CACHE_HOME:-$HOME/.cache}/agent-weekly-update/dsh-version-resolver.cjs"
        awu_write_resolver "$AWU_EMBEDDED_RESOLVER" 2>/dev/null || true
        # 缓存目录不可写时退到临时目录
        if [ ! -f "$AWU_EMBEDDED_RESOLVER" ]; then
            AWU_EMBEDDED_RESOLVER="${TMPDIR:-/tmp}/awu-resolver-$$.cjs"
            awu_write_resolver "$AWU_EMBEDDED_RESOLVER" 2>/dev/null || true
        fi
    fi
    if [ -f "$AWU_EMBEDDED_RESOLVER" ]; then
        printf '%s\n' "$AWU_EMBEDDED_RESOLVER"
        return 0
    fi
    return 1
}

# 读插件声明的 dsh 范围；读不到时输出空串（由调用方决定兜底策略）
plugin_dsh_range() {
    local dir="$1" rp
    [ -n "$dir" ] && [ -f "$dir/package.json" ] || { printf '\n'; return 0; }
    rp="$(resolver_path)" || { printf '\n'; return 0; }
    command -v node >/dev/null 2>&1 || { printf '\n'; return 0; }
    node "$rp" range "$dir/package.json" 2>/dev/null || printf '\n'
}

# ---------------------------------------------------------------------------
# 执行封装：日志 tee、代理 env、超时
# ---------------------------------------------------------------------------

env_base() {
    env -u https_proxy -u http_proxy -u all_proxy \
        -u HTTPS_PROXY -u HTTP_PROXY -u ALL_PROXY \
        -u no_proxy -u NO_PROXY "$@"
}

env_proxy() {
    env https_proxy="$PROXY_HTTP" http_proxy="$PROXY_HTTP" all_proxy="$PROXY_SOCKS" \
        HTTPS_PROXY="$PROXY_HTTP" HTTP_PROXY="$PROXY_HTTP" ALL_PROXY="$PROXY_SOCKS" "$@"
}

# run_cmd <秒> [--proxy] <命令...>
run_cmd() {
    local secs="$1"; shift
    local envmode=base
    if [ "${1:-}" = "--proxy" ]; then
        envmode=proxy
        shift
    fi

    if [ "$DRY_RUN" = 1 ]; then
        log "[dry-run] timeout ${secs}s: $*"
        return 0
    fi

    log "\$ $*"

    local rc=0
    if [ -n "$TIMEOUT_BIN" ]; then
        if [ "$envmode" = proxy ]; then
            "$TIMEOUT_BIN" "$secs" env https_proxy="$PROXY_HTTP" http_proxy="$PROXY_HTTP" \
                all_proxy="$PROXY_SOCKS" HTTPS_PROXY="$PROXY_HTTP" HTTP_PROXY="$PROXY_HTTP" \
                ALL_PROXY="$PROXY_SOCKS" "$@" 2>&1 | tee -a "$LOG_FILE"
        else
            "$TIMEOUT_BIN" "$secs" env -u https_proxy -u http_proxy -u all_proxy \
                -u HTTPS_PROXY -u HTTP_PROXY -u ALL_PROXY -u no_proxy -u NO_PROXY \
                "$@" 2>&1 | tee -a "$LOG_FILE"
        fi
        rc=${PIPESTATUS[0]}
    else
        # 降级：后台执行 + 定时 kill，超时返回 124
        local out flag pid wd
        out="$(mktemp "${TMPDIR:-/tmp}/awu-out.XXXXXX")"
        flag="$(mktemp "${TMPDIR:-/tmp}/awu-flag.XXXXXX")"
        rm -f "$flag"

        if [ "$envmode" = proxy ]; then
            env https_proxy="$PROXY_HTTP" http_proxy="$PROXY_HTTP" all_proxy="$PROXY_SOCKS" \
                HTTPS_PROXY="$PROXY_HTTP" HTTP_PROXY="$PROXY_HTTP" ALL_PROXY="$PROXY_SOCKS" \
                "$@" >"$out" 2>&1 &
        else
            env -u https_proxy -u http_proxy -u all_proxy \
                -u HTTPS_PROXY -u HTTP_PROXY -u ALL_PROXY -u no_proxy -u NO_PROXY \
                "$@" >"$out" 2>&1 &
        fi
        pid=$!

        ( sleep "$secs"; : >"$flag"; kill -TERM "$pid" 2>/dev/null; sleep 2; kill -KILL "$pid" 2>/dev/null ) >/dev/null 2>&1 &
        wd=$!

        wait "$pid"
        rc=$?
        kill "$wd" 2>/dev/null
        wait "$wd" 2>/dev/null

        tee -a "$LOG_FILE" <"$out"
        rm -f "$out"

        if [ -f "$flag" ]; then
            rm -f "$flag"
            log "!! 命令超时(${secs}s): $*"
            return 124
        fi
    fi

    return "$rc"
}

# 只读捕获：版本、npm prefix、daemon status 等，dry-run 下也执行
capture_base() {
    env -u https_proxy -u http_proxy -u all_proxy \
        -u HTTPS_PROXY -u HTTP_PROXY -u ALL_PROXY \
        -u no_proxy -u NO_PROXY "$@" 2>&1
}

# 判断本次失败是否属于网络类问题：只有网络问题才值得换代理重试。
#
# EEXIST（旧文件占着目标路径）、EACCES、EBADENGINE 等都是纯本地问题，
# 换代理重试只是再等一遍、拿到同样的错误，还把日志引向「网络问题」的
# 错误方向（2026-12-24 排查 claude 安装失败时正是被这条日志带偏的）。
net_failure_since() {
    local start="$1" new
    [ -f "$LOG_FILE" ] || return 1
    new="$(tail -n +$(( ${start:-0} + 1 )) "$LOG_FILE" 2>/dev/null)"
    [ -n "$new" ] || return 1
    printf '%s' "$new" | grep -qiE \
        'ETIMEDOUT|ECONNREFUSED|ECONNRESET|ENOTFOUND|EAI_AGAIN|EHOSTUNREACH|ENETUNREACH|ERR_SOCKET|getaddrinfo|socket hang up|connection refused|network error|network timeout|request to .* failed|certificate|TLS handshake|(^|[^0-9])(429|502|503|504)([^0-9]|$)'
}

# 网络步骤：直连失败且失败原因确实与网络有关时，才带代理重试一次
retry_net() {
    local secs="$1" label="$2"; shift 2
    local rc=0 log_start="" net=0
    # 记录本轮开始前的日志行数，只看「这次」的输出，别被历史报错带偏
    [ -f "$LOG_FILE" ] && log_start="$(wc -l <"$LOG_FILE" 2>/dev/null | tr -d ' ')"

    run_cmd "$secs" "$@" || rc=$?
    [ "$rc" -eq 0 ] && return 0

    # 超时基本等同「等不到响应」，同样值得换代理再试
    [ "$rc" -eq 124 ] && net=1
    if [ "$net" -eq 0 ] && net_failure_since "${log_start:-0}"; then
        net=1
    fi
    if [ "$net" -eq 0 ]; then
        log "!! $label 失败(退出码 $rc)，输出中没有网络错误特征（多为本地问题：权限/文件占用/版本约束），不换代理重试"
        return "$rc"
    fi

    if [ "$proxy_ok" != 1 ]; then
        log "!! $label 直连失败，且无可用代理，跳过重试"
        return 1
    fi
    log "!! $label 直连失败，改用代理 $PROXY_HTTP 重试一次"
    run_cmd "$secs" --proxy "$@"
}

# ---------------------------------------------------------------------------
# 探测与诊断
# ---------------------------------------------------------------------------

detect_proxy() {
    local port
    port="$(printf '%s' "$PROXY_HTTP" | sed -n 's/.*:\([0-9][0-9]*\)$/\1/p')"
    [ -n "$port" ] || port=7890
    if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
        proxy_ok=1
        log "==> 代理可用: ${PROXY_HTTP}（默认直连，网络步骤失败时才使用）"
    else
        proxy_ok=0
        log "==> 代理不可达: ${PROXY_HTTP}（全部直连）"
    fi
}

tool_version() {
    local name="$1" bin
    bin="$(command -v "$name" 2>/dev/null)" || return 0
    [ -n "$bin" ] || return 0
    "$bin" --version 2>/dev/null | head -n 1
}

npm_global_prefix() {
    local npm
    npm="$(command -v npm 2>/dev/null)" || return 1
    [ -n "$npm" ] || return 1
    "$npm" prefix -g 2>/dev/null | tail -n 1
}

diagnose() {
    log "==> 环境诊断"
    log "    平台: $(uname -s)/$(uname -m) | bash ${BASH_VERSION}"
    log "    npm: $(command -v npm 2>/dev/null || echo 未找到)"
    local npm
    npm="$(command -v npm 2>/dev/null)" || npm=""
    if [ -n "$npm" ]; then
        log "    npm 版本: $("$npm" -v 2>/dev/null | head -n 1)"
    fi
    log "    npm 全局 prefix: $(npm_global_prefix || echo 未知)"
    log "    git: $(command -v git 2>/dev/null || echo 未找到)"
    log "    pnpm: $(command -v pnpm 2>/dev/null || echo 未找到)"
    log "    安装前缀: $LOCAL_PREFIX"

    local t bin ver
    for t in reasonix codex claude dsh; do
        bin="$(command -v "$t" 2>/dev/null)" || bin=""
        if [ -z "$bin" ]; then
            log "    $t: 未安装"
        else
            ver="$(tool_version "$t")"
            log "    $t: $(resolve_path "$bin")${ver:+ ($ver)}"
        fi
    done

    bin="$(command -v openclaw 2>/dev/null)" || bin=""
    if [ -z "$bin" ]; then
        log "    openclaw: 未安装"
    else
        ver="$(openclaw_version)"
        log "    openclaw: $(resolve_path "$bin")${ver:+ ($ver)}"
    fi

    bin="$(command -v hermes 2>/dev/null)" || bin=""
    if [ -z "$bin" ]; then
        log "    hermes: 未安装"
    else
        ver="$(hermes_version)"
        log "    hermes: $(resolve_path "$bin")${ver:+ ($ver)}"
    fi

    bin="$(command -v lark-cli 2>/dev/null)" || bin=""
    if [ -z "$bin" ]; then
        log "    lark-cli: 未安装"
    else
        ver="$(lark_cli_version)"
        log "    lark-cli: $(resolve_path "$bin")${ver:+ ($ver)}"
    fi

    bin="$(command -v multica 2>/dev/null)" || bin=""
    if [ -z "$bin" ]; then
        log "    multica: 未安装"
    else
        ver="$(multica_version)"
        log "    multica: $(resolve_path "$bin")${ver:+ ($ver)}"
    fi

    command -v npm >/dev/null 2>&1 || \
        log "!! 未找到 npm：npm 工具、pnpm 与 multica 的安装步骤将无法执行"
    command -v git >/dev/null 2>&1 || \
        log "!! 未找到 git：dsh-multica-runtime 不存在时无法 clone"
}

# ---------------------------------------------------------------------------
# npm 工具：一律装到 ~/.local
# ---------------------------------------------------------------------------
#
# 约定（2026-12-15 用户要求）：reasonix / codex / claude / dsh 必须全部安装在
# 当前用户目录下的 ~/.local，不再接受「跟着原 npm 全局 prefix 原地升级」。
#
# 为什么必须这样：多份安装并存时，「哪份在跑」由 PATH 顺序决定。实测机器上
# /opt/homebrew/bin 排在 ~/.local/bin 之前，于是 npm 把新版本装进 ~/.local 后，
# `command -v` 仍命中 /opt/homebrew 里的旧版——脚本日志显示升级成功，用户跑的
# 却是旧二进制。所以「装到哪」必须唯一，并且旧位置要真的清掉。
#
# 三种情形：
#   fresh   没装过            -> 直接装到 ~/.local
#   local   已在 ~/.local     -> 原地升级（唯一允许 in-place 的情形）
#   migrate 装在别处          -> 先卸载旧位置，再装到 ~/.local
PLAN_MODE=""
PLAN_PREFIX=""
PLAN_EXISTING=""
PLAN_REAL=""
PLAN_OLD_PREFIX=""   # migrate 时旧安装所在的 npm prefix（非 npm 安装时为空）

is_npm_managed() {
    local real="$1" prefix="$2" rp
    [ -n "$prefix" ] || return 1
    case "$real" in
        "$prefix"/lib/node_modules/*) return 0 ;;
    esac
    # 两侧都要规范化再比：resolve_path 用 pwd -P 解析过实路径（macOS 上
    # /tmp -> /private/tmp、/var -> /private/var），而 LOCAL_PREFIX 来自 $HOME，
    # 未经解析。只做字符串前缀匹配时两侧形式不同就会误判——实测把「已装在
    # ~/.local」误判成 migrate，进而去卸载自己。
    rp="$(resolve_path "$prefix/lib/node_modules" 2>/dev/null || true)"
    case "$real" in
        "${rp:-$prefix/lib/node_modules}"/*) return 0 ;;
    esac
    return 1
}

# 找出某个真实路径所属的 npm 全局 prefix。
# 不能只用 `npm prefix -g`：它只报告「当前」全局前缀，而包可能是用 --prefix
# 装进另一个（比如 Homebrew 的 /opt/homebrew）前缀的。
npm_prefix_of_path() {
    local real="$1" dir
    [ -n "$real" ] || return 1
    case "$real" in
        */lib/node_modules/*)
            dir="${real%%/lib/node_modules/*}"
            [ -n "$dir" ] && printf '%s\n' "$dir"
            return 0
            ;;
    esac
    return 1
}

decide_install_plan() {
    local name="$1" existing real prefix old_prefix
    existing="$(command -v "$name" 2>/dev/null)" || existing=""
    if [ -z "$existing" ]; then
        PLAN_MODE=fresh
        PLAN_PREFIX="$LOCAL_PREFIX"
        PLAN_EXISTING=""
        PLAN_REAL=""
        PLAN_OLD_PREFIX=""
        return 0
    fi

    real="$(resolve_path "$existing")"
    PLAN_EXISTING="$existing"
    PLAN_REAL="$real"
    PLAN_PREFIX="$LOCAL_PREFIX"
    PLAN_OLD_PREFIX=""

    # 已经在 ~/.local 里：原地升级，不动位置
    if is_npm_managed "$real" "$LOCAL_PREFIX"; then
        PLAN_MODE=local
        return 0
    fi

    # 装在别的 npm prefix（Homebrew / 自定义前缀）：记下来，稍后卸载
    prefix="$(npm_global_prefix || true)"
    old_prefix="$(npm_prefix_of_path "$real" || true)"
    PLAN_MODE=migrate
    if [ -n "$old_prefix" ]; then
        PLAN_OLD_PREFIX="$old_prefix"
    elif [ -n "$prefix" ] && is_npm_managed "$real" "$prefix"; then
        PLAN_OLD_PREFIX="$prefix"
    fi
    return 0
}

# 安装后校验：PATH 上实际命中的必须是 ~/.local 里那一份。
# 不走这个校验就会出现「装在 A、跑的是 B」——脚本说升级成功，用户仍是旧版。
verify_tool_in_local() {
    local name="$1" old="$2" hit want
    # dry-run 什么都没装，此时的「命中旧位置」是必然结果，不是问题
    [ "$DRY_RUN" = 1 ] && return 0

    hit="$(command -v "$name" 2>/dev/null || true)"
    want="$LOCAL_BIN/$name"
    if [ -z "$hit" ]; then
        log "!! $name 安装后不在 PATH 上"
        return 0
    fi
    if [ "$(resolve_path "$hit")" = "$(resolve_path "$want")" ]; then
        return 0
    fi

    # 这是硬失败：用户要求「全部装在 ~/.local」，而此刻跑的是别处的副本。
    # 只打日志会被人当噪音忽略，所以计入 failures 让退出码反映真实状态。
    failures=$((failures + 1))
    log "!! $name 未落在 ${LOCAL_PREFIX}：PATH 命中 ${hit}"
    if [ -n "$old" ] && [ "$hit" = "$old" ]; then
        log "   旧位置的副本仍在，可能是 $LOCAL_BIN 没排在 $(dirname "$hit") 之前"
    fi
    log "   请把 $LOCAL_BIN 前置到 PATH，或删除 $hit"
}

# 列出某个命令在 PATH（脚本内的 + 用户进入脚本时的原始 PATH）上的所有副本，
# 解析成真实路径后去重输出。
#
# 为什么要看 ORIGINAL_PATH：脚本会把 $LOCAL_BIN 前置，事后只看当前 PATH 永远
# 「正确」，而用户的交互 shell / cron / daemon 派生进程仍按原顺序找命令。
all_cmd_copies() {
    local name="$1" dir p
    # 管道里的循环是子 shell，变量累加不生效，所以去重交给外层 awk 做
    printf '%s\n' "$PATH:$ORIGINAL_PATH" | tr ':' '\n' \
        | awk 'NF && !seen[$0]++' \
        | while IFS= read -r dir; do
            p="$dir/$name"
            [ -e "$p" ] || [ -L "$p" ] || continue
            resolve_path "$p" 2>/dev/null || printf '%s\n' "$p"
        done | awk 'NF && !seen[$0]++'
}

# 核对「除了 ~/.local 那份，PATH 上还有没有别的副本」。
#
# verify_tool_in_local 只看 PATH 命中的那一份，而脚本自己前置了 $LOCAL_BIN，
# 所以它通过并不代表用户侧也通过。实测 lark-cli 两份并存且版本不同
# （~/.local 1.0.101 / /usr/local 1.0.48，后者 owner 为 nobody 卸不掉）：
# 脚本日志报升级成功，实际用户跑的还是旧版。这类残留只打一行 log 会被当噪音
# 忽略，所以按硬失败记账，并给出逐条可粘贴的清理命令。
# 不在 PATH 上的残留副本检测不到，但也影响不到「谁在跑」，可以不管。
warn_shadow_copies() {
    local name="$1" pkg="${2:-}" want list p
    [ "$DRY_RUN" = 1 ] && return 0

    want="$(resolve_path "$LOCAL_BIN/$name" 2>/dev/null || printf '%s\n' "$LOCAL_BIN/$name")"
    list="$(all_cmd_copies "$name" | while IFS= read -r p; do
        [ "$p" = "$want" ] && continue
        printf '%s\n' "$p"
    done)"
    [ -n "$list" ] || return 0

    failures=$((failures + 1))
    log "!! ${name} 在 PATH 上还有别的副本，实际跑哪份由 PATH 顺序决定："
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        log "     $p"
    done <<EOF
$list
EOF
    log "   逐条清理（无权限的自己加管理员前缀）："
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        log "     rm -f $p"
        case "$p" in
            */lib/node_modules/*)
                [ -n "$pkg" ] && log "     rm -rf ${p%%/lib/node_modules/*}/lib/node_modules/$pkg"
                ;;
        esac
    done <<EOF
$list
EOF
}

# 从旧前缀卸载某个全局包。返回 0 表示「已经不在那里了」（成功或本来就没有）。
uninstall_npm_pkg() {
    local pkg="$1" prefix="$2"
    [ -d "$prefix" ] || return 0
    if [ "$DRY_RUN" = 1 ]; then
        log "[dry-run] npm uninstall -g $pkg --prefix=$prefix"
        return 0
    fi
    # 前缀多半由包管理器（Homebrew）拥有，普通用户写不了：这时不硬来，
    # 交给调用方提示用户手工 sudo npm uninstall，绝不在这里自动提权。
    if ! can_write_dir "$prefix/lib/node_modules" && ! can_write_dir "$prefix/bin"; then
        log "!! 无法写旧前缀 ${prefix}（多由 Homebrew 拥有），跳过自动卸载 ${pkg}"
        log "   请手工执行：sudo npm uninstall -g $pkg --prefix=$prefix"
        return 1
    fi
    npm uninstall -g "$pkg" --prefix="$prefix" >/dev/null 2>&1
}

takeover_cmd() {
    # 注意：bash 3.2 下 `local a="$1" b="$a"` 中 b 引用不到同一行的 a（set -u 会报
    # unbound variable），所以必须分行赋值。
    # 第三个参数是可选的落点（multica 可能装在自定义 MULTICA_BIN_DIR）。
    local name="$1" old="$2" new="${3:-}"
    [ -n "$new" ] || new="$LOCAL_BIN/$name"
    [ -n "$old" ] || return 0
    [ "$(resolve_path "$old")" = "$(resolve_path "$new")" ] && return 0

    local action="接管 $name: $old -> $new"
    if [ "$DRY_RUN" = 1 ]; then
        log "[dry-run] $action"
        return 0
    fi

    if ! can_write_dir "$(dirname "$old")"; then
        log "!! 无法写 $(dirname "$old")，未接管；请确保 $(dirname "$new") 在 PATH 最前"
        return 0
    fi

    if [ -d "$old" ]; then
        log "!! $old 是目录，跳过接管"
        return 0
    fi

    if rm -f "$old" && ln -s "$new" "$old"; then
        log "==> $action"
    else
        log "!! 接管失败 $old"
    fi
}

# 安装前把「与目标落点同路径」的旧命令挪开。
# claude 曾被官方原生安装器装成 ~/.local/bin/claude -> ~/.local/share/claude/versions/x，
# 这种旧安装不是 npm 管理的（old_prefix 为空），但旧命令路径恰好就是 npm 要写的目标
# 路径，npm 会以 EEXIST 拒绝覆盖，形成「装不上 -> takeover_cmd 永不执行」的死锁。
# 所以安装前先挪开，安装失败再还原，避免把用户的命令弄丢。
STASHED_BIN=""
STASHED_BACKUP=""

stash_conflicting_bin() {
    local name="$1" existing="$2" target backup edir tdir
    STASHED_BIN=""
    STASHED_BACKUP=""
    [ -n "$existing" ] || return 0
    target="$LOCAL_BIN/$name"
    edir="$(resolve_path "$(dirname "$existing")" 2>/dev/null || dirname "$existing")"
    tdir="$(resolve_path "$(dirname "$target")" 2>/dev/null || dirname "$target")"
    [ "$edir" = "$tdir" ] && [ "$(basename "$existing")" = "$name" ] || return 0
    backup="${target}.bak.$(date +%Y%m%d%H%M%S)"
    if [ "$DRY_RUN" = 1 ]; then
        log "[dry-run] 将先挪开与目标同路径的旧命令: ${target} -> ${backup}"
        return 0
    fi
    if mv "$target" "$backup" 2>/dev/null; then
        STASHED_BIN="$target"
        STASHED_BACKUP="$backup"
        log "==> 已把旧命令挪开（避免 npm EEXIST）: ${target} -> ${backup}"
    else
        log "!! 无法挪开 ${target}，npm 安装可能因 EEXIST 失败"
    fi
}

restore_stashed_bin() {
    [ -n "$STASHED_BACKUP" ] || return 0
    if [ ! -e "$STASHED_BACKUP" ] && [ ! -L "$STASHED_BACKUP" ]; then
        STASHED_BIN=""
        STASHED_BACKUP=""
        return 0
    fi
    if [ ! -e "$STASHED_BIN" ] && [ ! -L "$STASHED_BIN" ]; then
        mv "$STASHED_BACKUP" "$STASHED_BIN" 2>/dev/null && \
            log "==> 安装失败，已还原旧命令: ${STASHED_BIN}"
    fi
    STASHED_BIN=""
    STASHED_BACKUP=""
}

drop_stashed_bin() {
    [ -n "$STASHED_BACKUP" ] || return 0
    rm -f "$STASHED_BACKUP" 2>/dev/null
    STASHED_BIN=""
    STASHED_BACKUP=""
}

# npm 装好后清理旧的独立安装，避免下一轮又被判成 migrate：
#   claude: ~/.local/share/claude/versions（原生安装器的版本目录）
#   codex : ~/.codex/packages/standalone/releases
# 只在「当前命令已不在旧目录里」时才清理，避免把正在用的二进制删掉。
cleanup_legacy_install() {
    local name="$1" dir="" real=""
    case "$name" in
        claude) dir="$HOME_DIR/.local/share/claude/versions" ;;
        codex) dir="$HOME_DIR/.codex/packages/standalone/releases" ;;
        *) return 0 ;;
    esac
    [ -d "$dir" ] || return 0
    real="$(resolve_path "$(command -v "$name" 2>/dev/null || true)" 2>/dev/null || true)"
    case "$real" in
        "$dir"/*)
            log "    当前 ${name} 仍来自旧目录 ${dir}，跳过清理"
            return 0
            ;;
    esac
    if [ "$DRY_RUN" = 1 ]; then
        log "[dry-run] 清理旧独立安装目录: ${dir}"
        return 0
    fi
    if rm -rf "$dir" 2>/dev/null; then
        log "==> 已清理旧独立安装目录: ${dir}"
    else
        log "!! 无法清理旧独立安装目录: ${dir}"
    fi
}

npm_install() {
    local pkg="$1" prefix="$2" secs="$3" allow="${4:-}"
    if [ -n "$allow" ]; then
        retry_net "$secs" "npm install -g $pkg" \
            npm install -g "$pkg" --registry="$NPM_REGISTRY" --prefix="$prefix" \
            --allow-scripts="$allow"
    else
        retry_net "$secs" "npm install -g $pkg" \
            npm install -g "$pkg" --registry="$NPM_REGISTRY" --prefix="$prefix"
    fi
}

ensure_npm_tool() {
    local name="$1" pkg="$2" secs="$3" allow="${4:-}"

    if ! command -v npm >/dev/null 2>&1; then
        if [ "$npm_missing_reported" != 1 ]; then
            npm_missing_reported=1
            failures=$((failures + 1))
            log "!! 未找到 npm：跳过所有 npm 工具"
        fi
        return 0
    fi

    decide_install_plan "$name"
    local mode="$PLAN_MODE" prefix="$PLAN_PREFIX" existing="$PLAN_EXISTING" real="$PLAN_REAL"
    local old_prefix="$PLAN_OLD_PREFIX"
    local before=""
    [ -n "$existing" ] && before="$(tool_version "$name")"

    log "==> $name 安装方式=${mode}，prefix=$prefix"
    [ -n "$existing" ] && log "    现有命令: $existing -> $real"
    [ "$mode" = migrate ] && log "    需要迁移到 ${LOCAL_PREFIX}（旧位置：${old_prefix:-非 npm 安装}）"

    # migrate：先把旧位置的安装卸掉，避免两份并存导致 PATH 命中旧版。
    # 卸载失败不阻断安装——先把新版装好更重要，旧副本再提示手工清理。
    if [ "$mode" = migrate ] && [ -n "$old_prefix" ]; then
        if uninstall_npm_pkg "$pkg" "$old_prefix"; then
            log "==> 已从 $old_prefix 卸载 $pkg"
        else
            log "!! 旧位置 $old_prefix 未能卸载，安装后可能出现两份并存"
        fi
    fi

    # 非 npm 管理的旧安装恰好占着目标 bin 路径（例如 claude 的原生安装软链）：
    # npm 会以 EEXIST 拒绝覆盖，而 takeover 只在安装成功后执行 -> 死锁。
    # 所以先在安装前把旧命令挪开；装不上再还原。
    if [ "$mode" = migrate ] && [ -z "$old_prefix" ]; then
        stash_conflicting_bin "$name" "$existing"
    fi

    if ! npm_install "$pkg" "$prefix" "$secs" "$allow"; then
        restore_stashed_bin
        failures=$((failures + 1))
        log "!! $name 安装失败"
        return 0
    fi

    # npm 偶发丢失 bin 链接：命令不在 PATH 就重装一次
    if [ "$DRY_RUN" != 1 ] && ! command -v "$name" >/dev/null 2>&1; then
        log "!! $name 命令在安装后丢失，自动重装一次"
        if ! npm_install "$pkg" "$prefix" "$secs" "$allow" || ! command -v "$name" >/dev/null 2>&1; then
            restore_stashed_bin
            failures=$((failures + 1))
            log "!! $name 重装失败"
            return 0
        fi
    fi

    drop_stashed_bin

    # migrate 但旧位置不是 npm 管理的（standalone / brew / 单文件）：
    # 没有 --prefix 可卸载，只能把旧命令路径改指向新装的 bin。
    # 例如 claude 曾被装成 ~/.local/share/claude/versions/x 的软链。
    if [ "$mode" = migrate ] && [ -z "$old_prefix" ]; then
        takeover_cmd "$name" "$existing"
    fi

    local after
    after="$(tool_version "$name")"
    log "==> $name 版本: ${before:-(未安装)} -> ${after:-(未知)}（命令 $(command -v "$name" 2>/dev/null || echo 未找到)）"

    verify_tool_in_local "$name" "$existing"
    warn_shadow_copies "$name" "$pkg"

    # 装成功后清理旧的独立安装目录，否则下一轮仍被判成 migrate 并再次踩坑
    cleanup_legacy_install "$name"
}

# ---------------------------------------------------------------------------
# dsh：直接装 npm latest（2026-12-19 起）
# ---------------------------------------------------------------------------
#
# 旧逻辑按插件 engines.dsh 与 node 版本挑一个「插件认」的版本，导致 latest
# 永远装不上；现在改成直接装 latest，插件由 runtime 段随 dsh 一起适配/升级。
# 保留 DSH_VERSION（钉死）与 DSH_VERSION_TAG（默认 latest）两个应急开关。

dsh_current_version() {
    command -v dsh >/dev/null 2>&1 || { printf '\n'; return 0; }
    dsh --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?' | head -n 1
}

# 安装指定版本到目标 prefix
dsh_install_version() {
    local ver="$1" prefix="$2" secs="$3"
    retry_net "$secs" "npm install -g $DSH_NPM_PACKAGE@$ver" \
        npm install -g "$DSH_NPM_PACKAGE@$ver" \
        --registry="$NPM_REGISTRY" --prefix="$prefix" \
        --allow-scripts="$DSH_ALLOW_SCRIPTS"
}

# 解析要安装的版本：DSH_VERSION 指定优先，否则取 dist-tag（默认 latest）
# 输出：版本号或 dist-tag 本身（如 latest）。npm install 自己会解析 tag。
resolve_dsh_target() {
    # 显式钉死版本优先（应急）
    if [ -n "$DSH_VERSION" ]; then
        log_err "==> dsh 版本由 DSH_VERSION 指定: $DSH_VERSION"
        printf '%s\n' "$DSH_VERSION"
        return 0
    fi

    # 默认 latest；问一下 registry 只为日志里能看到具体版本号
    local tag="${DSH_VERSION_TAG:-latest}" tagged
    tagged="$(npm view "$DSH_NPM_PACKAGE@$tag" version \
        --registry="$NPM_REGISTRY" 2>/dev/null \
        | grep -oE '[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?' | head -n 1)"
    if [ -n "$tagged" ]; then
        log_err "==> dsh 目标版本（${tag}）: ${tagged}"
    else
        log_err "==> dsh 目标标签: ${tag}（registry 查询失败，仍交给 npm install 解析）"
    fi
    printf '%s\n' "$tag"
}

ensure_dsh() {
    local secs=600

    if ! command -v npm >/dev/null 2>&1; then
        if [ "$npm_missing_reported" != 1 ]; then
            npm_missing_reported=1
            failures=$((failures + 1))
            log "!! 未找到 npm：跳过所有 npm 工具"
        fi
        return 0
    fi
    decide_install_plan dsh
    local mode="$PLAN_MODE" prefix="$PLAN_PREFIX" existing="$PLAN_EXISTING" real="$PLAN_REAL"
    local old_prefix="$PLAN_OLD_PREFIX"
    local before
    before="$(dsh_current_version)"

    log "==> dsh 安装方式=${mode}，prefix=$prefix"
    if [ -n "$existing" ]; then
        log "    现有命令: $existing -> ${real}（当前版本 ${before:-未知}）"
    fi
    [ "$mode" = migrate ] && log "    需要迁移到 ${LOCAL_PREFIX}（旧位置：${old_prefix:-非 npm 安装}）"

    local target
    if ! target="$(resolve_dsh_target)"; then
        failures=$((failures + 1))
        log "!! 无法解析可安装的 dsh 版本，保持现有安装不动"
        return 0
    fi
    [ -n "$target" ] || target="latest"

    if [ "$DRY_RUN" = 1 ]; then
        if [ "$mode" = migrate ] && [ -n "$old_prefix" ]; then
            log "[dry-run] 将执行: npm uninstall -g $DSH_NPM_PACKAGE --prefix=$old_prefix"
        fi
        log "[dry-run] 将执行: npm install -g $DSH_NPM_PACKAGE@$target --prefix=$prefix --allow-scripts=$DSH_ALLOW_SCRIPTS"
        return 0
    fi

    # migrate：先卸掉旧位置，避免两份并存时 PATH 仍命中旧版
    if [ "$mode" = migrate ] && [ -n "$old_prefix" ]; then
        if uninstall_npm_pkg "$DSH_NPM_PACKAGE" "$old_prefix"; then
            log "==> 已从 $old_prefix 卸载 $DSH_NPM_PACKAGE"
        else
            log "!! 旧位置 $old_prefix 未能卸载，安装后可能出现两份并存"
        fi
    fi

    local rc=0 attempted="$target"
    dsh_install_version "$target" "$prefix" "$secs" || rc=$?

    # 不再回滚到旧版本：装不上就如实报失败，等人工处理（npm 侧缓存/网络等）
    if [ "$rc" -ne 0 ]; then
        failures=$((failures + 1))
        log "!! dsh $target 安装失败(退出码 $rc)；未做版本回滚，保持现状"
        return 0
    fi

    # npm 偶发丢失 bin 链接：命令不在 PATH 就重装一次
    if [ "$rc" -eq 0 ] && ! command -v dsh >/dev/null 2>&1; then
        log "!! dsh 命令在安装后丢失，自动重装一次"
        if ! dsh_install_version "$attempted" "$prefix" "$secs" || ! command -v dsh >/dev/null 2>&1; then
            failures=$((failures + 1))
            log "!! dsh 重装失败"
            return 0
        fi
    fi

    if [ "$mode" = takeover ]; then
        takeover_cmd dsh "$existing"
    fi

    local after
    after="$(dsh_current_version)"
    log "==> dsh 版本: ${before:-(未安装)} -> ${after:-(未知)}（命令 $(command -v dsh 2>/dev/null || echo 未找到)）"

    verify_tool_in_local dsh "$existing"
    warn_shadow_copies dsh "$DSH_NPM_PACKAGE"

    # 仅提示：dsh 装的是 latest，插件若还停留在旧 engines.dsh 由 runtime 段报错
    local pdir range=""
    pdir="$(runtime_dir 2>/dev/null || true)"
    if [ -n "$pdir" ] && [ -f "$pdir/package.json" ]; then
        range="$(plugin_dsh_range "$pdir" | head -n 1)"
    fi
    if [ -n "$range" ] && [ -n "$after" ] && [ "$(node "$(resolver_path 2>/dev/null)" sat "$after" "$range" 2>/dev/null)" != "yes" ]; then
        log "!! 提示: 已装的 dsh ${after} 超出当前插件声明范围 ${range}，runtime 段需要适配或升级插件"
    fi

    warn_engine_mismatch "$LOCAL_PREFIX/lib/node_modules/@deepseek-ai/dsh"
}

# npm 对 engines 只 warn 不拦（2026-12-24：dsh 0.3.0-rc.4 要求 node ^24.22.3，
# 本机 v24.18.0，安装退出码 0、冒烟也过），但运行时一旦碰到新 API 就会崩——
# 而崩溃时刻不会出现在升级日志里。所以在装完后主动核对一次并明确提示。
node_version() {
    command -v node >/dev/null 2>&1 || return 0
    node -v 2>/dev/null | sed 's/^v//' | head -n 1
}

# <安装目录或包名>：读 package.json 的 engines.node 并与当前 node 比对
warn_engine_mismatch() {
    local target="$1" pkg_json="" wanted="" cur="" rp
    [ -n "$target" ] || return 0
    case "$target" in
        */package.json) pkg_json="$target" ;;
        *) pkg_json="$target/package.json" ;;
    esac
    [ -f "$pkg_json" ] || return 0
    wanted="$(sed -n 's/.*"node"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$pkg_json" | head -n 1)"
    [ -n "$wanted" ] || return 0
    cur="$(node_version)"
    [ -n "$cur" ] || return 0
    rp="$(resolver_path 2>/dev/null)" || rp=""
    [ -n "$rp" ] || return 0
    [ "$(node "$rp" sat "$cur" "$wanted" 2>/dev/null)" = "yes" ] && return 0

    failures=$((failures + 1))
    local sug
    # 取范围里第一个出现的具体版本（^24.22.3 || >=26.13.1 -> 24.22.3）供 nvm 使用：
    # 直接把整段范围塞给 `nvm install` 是无效参数。
    sug="$(printf '%s' "$wanted" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1)"
    log "!! node ${cur} 不满足 ${pkg_json} 声明的 engines.node=${wanted}"
    log "   npm 只 warn 不拦，装上也能跑，但遇到新 API 会崩溃且不会记在升级日志里"
    if [ -n "$sug" ]; then
        log "   处理: nvm install ${sug} && nvm use ${sug}（可用 nvm alias default ${sug} 固定）"
    else
        log "   处理: 升级 node 到满足 ${wanted} 的版本"
    fi
}


# pnpm 10+ 默认不跑依赖的 install/postinstall 脚本，遇到需要构建的原生模块会直接以
# ERR_PNPM_IGNORED_BUILDS 失败（pnpm 11 实测退出码 1）。插件依赖树里目前只有 koffi
# 需要构建（node-pty 在其 0.3 依赖里已改为预编译）。allowBuilds 是 pnpm 认可的写法
# （写进 pnpm-workspace.yaml，该文件在插件仓库里被 .gitignore 忽略，不会污染工作树）。
# 只放行确实需要的包，不用 --dangerously-allow-all-builds。
ensure_runtime_build_allowlist() {
    local dir="$1"
    local ws="$dir/pnpm-workspace.yaml"
    [ -d "$dir" ] || return 0
    if [ -f "$ws" ] && grep -q "allowBuilds" "$ws" 2>/dev/null; then
        log "==> pnpm allowBuilds 已配置，跳过"
        return 0
    fi
    if [ "$DRY_RUN" = 1 ]; then
        log "[dry-run] 将写入 ${ws}（allowBuilds: koffi）"
        return 0
    fi
    if [ -f "$ws" ]; then
        # 已有内容但没写 allowBuilds：追加，不覆盖原有 packages/storeDir 等设置
        printf 'allowBuilds:\n  koffi: true\n' >> "$ws" 2>/dev/null \
            || { log "!! 无法写 ${ws}，pnpm install 可能因忽略构建脚本而失败"; return 0; }
    else
        printf 'packages:\n  - "."\nallowBuilds:\n  koffi: true\n' > "$ws" 2>/dev/null \
            || { log "!! 无法写 ${ws}，pnpm install 可能因忽略构建脚本而失败"; return 0; }
    fi
    log "==> 已写入 pnpm allowBuilds（koffi），放行原生模块构建脚本"
}

# ---------------------------------------------------------------------------
# dsh-multica-runtime
# ---------------------------------------------------------------------------

runtime_dir() {
    if [ -n "${DSH_MULTICA_RUNTIME:-}" ]; then
        expand_home "$DSH_MULTICA_RUNTIME"
        return 0
    fi

    local pkg="$HOME_DIR/.dsh/profiles/$MULTICA_PROFILE/package.json" dep=""
    if [ -f "$pkg" ]; then
        if command -v node >/dev/null 2>&1; then
            dep="$(node -p "const p=require('$pkg'); const d=p.dependencies&&p.dependencies['@multica-ai/dsh-runtime']; (typeof d==='string'&&d.startsWith('link:'))?d.slice(5):''" 2>/dev/null)" || dep=""
        fi
        if [ -z "$dep" ]; then
            dep="$(sed -n 's/.*"@multica-ai\/dsh-runtime"[[:space:]]*:[[:space:]]*"link:\([^"]*\)".*/\1/p' "$pkg" | head -n 1)"
        fi
        if [ -n "$dep" ]; then
            expand_home "$dep"
            return 0
        fi
    fi

    printf '%s\n' "$HOME_DIR/dsh-multica-runtime"
}

ensure_pnpm() {
    command -v pnpm >/dev/null 2>&1 && return 0
    command -v npm >/dev/null 2>&1 || {
        log "!! 未找到 pnpm 且无 npm，无法安装"
        return 1
    }
    log "==> 未找到 pnpm，使用 npm 安装到 $LOCAL_PREFIX"
    npm_install pnpm "$LOCAL_PREFIX" 600 && command -v pnpm >/dev/null 2>&1
}

# pnpm 若是 corepack 托管（node 自带的 shim），首次调用会在后台下载对应版本，
# 而且默认去 registry.npmjs.org、不打印任何日志、没有超时。2026-12-24 实测
# 这一轮就在 `pnpm store path` 处静默卡了 6 分 34 秒，日志里是一段空白。
# 所以：预热一次（走镜像 + 有超时 + 失败可感知），并把之后每次调用都带上
# COREPACK_NPM_REGISTRY，避免再回落到 npmjs.org。
pnpm_is_corepack_shim() {
    local bin real
    bin="$(command -v pnpm 2>/dev/null)" || return 1
    [ -n "$bin" ] || return 1
    real="$(resolve_path "$bin")"
    case "$real" in
        */corepack/*) return 0 ;;
    esac
    return 1
}

ensure_pnpm_ready() {
    command -v pnpm >/dev/null 2>&1 || return 0
    if [ "$DRY_RUN" = 1 ]; then
        log "[dry-run] 将预热 pnpm（corepack shim 会静默下载）"
        return 0
    fi
    if pnpm_is_corepack_shim; then
        log "==> pnpm 由 corepack 托管，先预热一次（走 ${NPM_REGISTRY}，避免静默下载）"
        if run_cmd 180 env COREPACK_ENABLE_DOWNLOAD_PROMPT=0 \
                COREPACK_NPM_REGISTRY="$NPM_REGISTRY" pnpm --version; then
            log "==> pnpm 预热完成"
        else
            failures=$((failures + 1))
            log "!! pnpm 预热失败（corepack 下载失败或超时），后续 pnpm 步骤可能失败"
        fi
        return 0
    fi
    run_cmd 60 pnpm --version || log "!! pnpm --version 失败"
}

# 读 pnpm store 路径：带超时并固定 corepack 的下载源。
capture_pnpm_store() {
    [ "$DRY_RUN" = 1 ] && return 0
    local out=""
    # 注意：run_cmd 是 shell 函数，不能用 env 前缀调用；这里以临时环境变量传值。
    out="$(COREPACK_ENABLE_DOWNLOAD_PROMPT=0 COREPACK_NPM_REGISTRY="$NPM_REGISTRY" \
        run_cmd 120 pnpm store path 2>&1 | tail -n 1)"
    printf '%s\n' "$out"
}

# profile 的 node_modules 绑定创建它时的 pnpm store 大版本；
# 系统 pnpm 升级后直接 add 插件会报 ERR_PNPM_UNEXPECTED_STORE，这里检测并重建。
yaml_value() {
    local file="$1" key="$2" v=""
    v="$(sed -n "s/.*\"$key\"[[:space:]]*:[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p" "$file" | head -n 1)"
    if [ -z "$v" ]; then
        v="$(sed -n "s/^[[:space:]]*$key:[[:space:]]*//p" "$file" | head -n 1 | tr -d '"' | tr -d "'")"
    fi
    printf '%s\n' "$v"
}

normalize_dir() {
    if [ -d "$1" ]; then
        ( cd "$1" && pwd -P )
    else
        printf '%s\n' "$1"
    fi
}

ensure_profile_store() {
    local dir pkg modules old_store cur_store old_pm
    dir="$HOME_DIR/.dsh/profiles/$MULTICA_PROFILE"
    pkg="$dir/package.json"
    modules="$dir/node_modules/.modules.yaml"
    [ -f "$pkg" ] || return 0
    [ -f "$modules" ] || return 0
    command -v pnpm >/dev/null 2>&1 || return 0

    # 依赖已就绪时不会走 install 分支，但这里仍要读 store 路径——若 pnpm 是
    # corepack shim 且未预热，这一步就是那个静默下载点，所以先确保就绪。
    ensure_pnpm_ready

    old_store="$(expand_home "$(yaml_value "$modules" storeDir)")"
    old_pm="$(yaml_value "$modules" packageManager)"
    # 必须带超时：corepack shim 首次调用会静默下载，这里曾卡过 6 分 34 秒
    cur_store="$(expand_home "$(capture_pnpm_store | tail -n 1)")"

    if [ -z "$old_store" ] || [ -z "$cur_store" ]; then
        log "==> 无法判定 profile 的 pnpm store（已用=${old_store:-未知}，当前=${cur_store:-未知}），跳过检测"
        return 0
    fi

    old_store="$(normalize_dir "$old_store")"
    cur_store="$(normalize_dir "$cur_store")"

    if [ "$old_store" = "$cur_store" ]; then
        log "==> profile pnpm store 一致: $cur_store"
        return 0
    fi

    log "!! profile 的 pnpm store 不一致: 已用=${old_store}（${old_pm:-未知}），当前=$cur_store"
    log "==> 重建 profile 依赖链接: cd $dir && CI=true pnpm install --no-lockfile"
    if [ "$DRY_RUN" = 1 ]; then
        log "[dry-run] 将执行: cd $dir && CI=true pnpm install --no-lockfile"
        return 0
    fi

    if ( cd "$dir" && run_cmd 600 env CI=true pnpm install --no-lockfile ); then
        log "==> profile 依赖链接已重建"
    else
        failures=$((failures + 1))
        log "!! profile 依赖重建失败，dsh plugin add 可能失败"
    fi
}

ensure_runtime() {
    if ! command -v dsh >/dev/null 2>&1; then
        failures=$((failures + 1))
        log "!! 未找到 dsh，跳过 dsh-multica-runtime"
        return 0
    fi

    local dir
    dir="$(runtime_dir)"
    log "==> dsh-multica-runtime 目录: $dir"

    if [ ! -d "$dir" ]; then
        if ! command -v git >/dev/null 2>&1; then
            failures=$((failures + 1))
            log "!! 未找到 git，无法克隆 dsh-multica-runtime"
            return 0
        fi
        log "==> 目录不存在，克隆 $RUNTIME_REPO"
        if ! retry_net 900 "git clone dsh-multica-runtime" git clone "$RUNTIME_REPO" "$dir"; then
            failures=$((failures + 1))
            log "!! 克隆失败，跳过插件安装"
            return 0
        fi
    fi

    local has_deps=0 has_dist=0 stale=0
    [ -d "$dir/node_modules" ] && has_deps=1
    if [ -d "$dir/dist" ] && [ -n "$(ls -A "$dir/dist" 2>/dev/null)" ]; then
        has_dist=1
    fi
    if [ "$has_dist" = 1 ]; then
        local src_t dist_t
        src_t="$(dir_newest "$dir/src")"
        dist_t="$(dir_newest "$dir/dist")"
        if [ "${src_t:-0}" -gt "${dist_t:-0}" ] 2>/dev/null; then
            stale=1
        fi
    fi

    local deps_txt="无" dist_txt="无" stale_txt=""
    [ "$has_deps" = 1 ] && deps_txt="有"
    [ "$has_dist" = 1 ] && dist_txt="有"
    [ "$stale" = 1 ] && stale_txt="（src 比 dist 新）"
    log "    状态: node_modules=${deps_txt}，dist=$dist_txt$stale_txt"

    local need=0
    if [ "$has_deps" = 0 ] || [ "$has_dist" = 0 ] || [ "$stale" = 1 ] || [ "$FORCE_REBUILD" = 1 ]; then
        need=1
    fi

    if [ "$need" = 1 ]; then
        if ! ensure_pnpm; then
            failures=$((failures + 1))
            return 0
        fi
        # corepack shim 首次调用会静默下载（无日志、无超时），先预热一次
        ensure_pnpm_ready
        # pnpm 10+ 会拦住依赖的构建脚本；不先放行，install 会以
        # ERR_PNPM_IGNORED_BUILDS 失败（pnpm 11 实测退出码 1）
        ensure_runtime_build_allowlist "$dir"
        log "==> pnpm install --no-lockfile"
        if [ "$DRY_RUN" = 1 ]; then
            # dry-run 下目录可能尚未真实 clone，不能 cd
            run_cmd 900 env CI=true pnpm install --no-lockfile
        elif ! ( cd "$dir" && run_cmd 900 env CI=true pnpm install --no-lockfile ); then
            failures=$((failures + 1))
            log "!! pnpm install 失败"
            return 0
        fi
        log "==> pnpm check（typecheck + test + build）"
        if [ "$DRY_RUN" = 1 ]; then
            run_cmd 900 pnpm check
        elif ! ( cd "$dir" && run_cmd 900 pnpm check ); then
            failures=$((failures + 1))
            log "!! pnpm check 失败"
            return 0
        fi
    else
        log "==> 依赖与 dist 已就绪，跳过 install/check"
    fi

    # 注册：不再因为 engines.dsh 不匹配就提前跳过——dsh 已固定装 latest，
    # 插件必须自己跟上；真不兼容时由下面的 plugin add / 冒烟如实报失败。
    local range="" cur
    range="$(plugin_dsh_range "$dir" | head -n 1)"
    cur="$(dsh_current_version)"
    if [ -n "$range" ] && [ -n "$cur" ] && [ "$(node "$(resolver_path)" sat "$cur" "$range" 2>/dev/null)" != "yes" ]; then
        log "!! 警告: dsh $cur 不在插件声明范围 $range 内，仍继续注册（插件需要适配 latest）"
    fi

    # 插件注册前先确保 profile 的 pnpm store 与当前 pnpm 匹配
    ensure_profile_store

    # run_cmd 已把输出 tee 进总日志，这里只需在失败时回看尾部判断原因
    # 传 link: 前缀而不是裸路径：profile 的 package.json 里记录的是
    # "link:/path"，pnpm 把裸绝对路径当成「另一个来源」，每次都 WARN
    # "Replaced ... with ... from a different source" 并改写依赖条目，
    # 语义会慢慢漂走，下一轮 runtime_dir() 用 startsWith('link:') 就解析不到。
    local plugin_spec="link:$dir"
    log "==> dsh plugin --profile $MULTICA_PROFILE add $plugin_spec"
    local add_rc=0
    run_cmd 300 dsh plugin --profile "$MULTICA_PROFILE" add "$plugin_spec" || add_rc=$?
    if [ "$add_rc" -ne 0 ]; then
        failures=$((failures + 1))
        log "!! dsh plugin add 失败(退出码 $add_rc)"
        # 被 DSH 判定为「插件与运行时版本不兼容」时给出可操作的指引，
        # 这条判定就是之前 0.2 插件跑在 0.3 上失败的原因。
        local tail_txt
        tail_txt="$(tail -n 60 "$LOG_FILE" 2>/dev/null)"
        if printf '%s' "$tail_txt" | grep -qi "incompatible with dsh"; then
            local req
            req="$(printf '%s' "$tail_txt" | grep -oE 'requirements \{[^}]*\}' | tail -n 1)"
            log "    拒装原因: dsh $cur 与插件版本不兼容${req:+（${req}）}"
            log "    处理: 适配并升级插件到 latest；不建议 allow-version 绕过（可能崩溃或丢数据）"
        fi
    fi

    # 冒烟：--list-models 走完整 loader，能捕获 --probe 漏掉的加载失败
    if [ "$DRY_RUN" = 1 ]; then
        log "==> [dry-run] 将执行 dsh --profile $MULTICA_PROFILE --list-models 冒烟"
        return 0
    fi
    if run_cmd 120 dsh --profile "$MULTICA_PROFILE" --list-models >/dev/null 2>&1; then
        log "==> dsh --profile $MULTICA_PROFILE --list-models 通过"
        return 0
    fi

    failures=$((failures + 1))
    log "!! dsh --profile $MULTICA_PROFILE --list-models 失败，插件可能未正确加载"
    local local_agent="未安装"
    local agent_pkg="$dir/node_modules/@deepseek-ai/dsh-agent/package.json"
    if [ -f "$agent_pkg" ]; then
        local_agent="$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$agent_pkg" | head -n 1)"
        [ -n "$local_agent" ] || local_agent="未知"
    fi
    log "   诊断: 全局 dsh=$(dsh --version 2>/dev/null | head -n 1) / 本地 dsh-agent=$local_agent" \
        "（插件 peer 范围 ${range}；两者不在同一频道时需调整 dsh 版本或插件版本）"
}

# ---------------------------------------------------------------------------
# openclaw（固定在 lark-cli 之前；缺失即装到 ~/.local + 自带 update）
# ---------------------------------------------------------------------------
#
# 官方 npm 包 openclaw，装到当前用户 ~/.local（无需 sudo）。
# 更新优先走自带的 `openclaw update --yes --json`：它检测安装类型、准备并切换
# 新版本、执行 doctor 与 gateway 重启，失败可自动回滚。npm 默认作为回退：
# 直接 `npm install -g openclaw@latest` 到 ~/.local。
#
# 两个要点：
#   1. npm 11.16+ / 12 默认拦截 install scripts，而 openclaw 的 postinstall 负责
#      整理内置插件 → 必须显式放行 --allow-scripts=openclaw；
#   2. `openclaw update` 走 npm 时同样需要 npm_config_prefix=~/.local 与
#      PATH 命中 ~/.local/bin/openclaw，否则可能装进别的全局前缀。
OPENCLAW_NPM_PACKAGE="${OPENCLAW_NPM_PACKAGE:-openclaw}"

openclaw_version() {
    local bin
    bin="$(command -v openclaw 2>/dev/null)" || return 0
    "$bin" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?' | head -n 1
}

# npm 安装/重装 openclaw 到 prefix（放行 postinstall）
openclaw_npm_install() {
    local secs="$1" prefix="$2"
    retry_net "$secs" "npm install -g $OPENCLAW_NPM_PACKAGE@latest" \
        npm install -g "$OPENCLAW_NPM_PACKAGE@latest" \
        --registry="$NPM_REGISTRY" --prefix="$prefix" \
        --allow-scripts="$OPENCLAW_NPM_PACKAGE"
}

# 用自带 update 升级（检测安装类型、校验并重启 gateway）。
openclaw_self_update() {
    local secs="$1" prefix="$2"
    retry_net "$secs" "openclaw update" \
        env npm_config_prefix="$prefix" npm_config_registry="$NPM_REGISTRY" \
        openclaw update --yes --json
}

ensure_openclaw() {
    local secs=1200

    if ! command -v npm >/dev/null 2>&1; then
        if [ "$npm_missing_reported" != 1 ]; then
            npm_missing_reported=1
            failures=$((failures + 1))
            log "!! 未找到 npm：跳过 openclaw"
        fi
        return 0
    fi

    decide_install_plan openclaw
    local mode="$PLAN_MODE" prefix="$PLAN_PREFIX" existing="$PLAN_EXISTING" real="$PLAN_REAL"
    local old_prefix="$PLAN_OLD_PREFIX"
    local before=""
    [ -n "$existing" ] && before="$(openclaw_version)"

    log "==> openclaw 安装方式=${mode}，prefix=$prefix"
    if [ -n "$existing" ]; then
        log "    现有命令: $existing -> ${real}（当前版本 ${before:-未知}）"
    fi
    [ "$mode" = migrate ] && log "    需要迁移到 ${LOCAL_PREFIX}（旧位置：${old_prefix:-非 npm 安装}）"

    if [ "$DRY_RUN" = 1 ]; then
        if [ "$mode" != local ]; then
            [ "$mode" = migrate ] && [ -n "$old_prefix" ] && \
                log "[dry-run] 将执行: npm uninstall -g $OPENCLAW_NPM_PACKAGE --prefix=$old_prefix"
            log "[dry-run] 将执行: npm install -g $OPENCLAW_NPM_PACKAGE@latest --registry=$NPM_REGISTRY --prefix=$prefix --allow-scripts=$OPENCLAW_NPM_PACKAGE"
        fi
        log "[dry-run] 将执行: npm_config_prefix=$prefix npm_config_registry=$NPM_REGISTRY openclaw update --yes --json"
        return 0
    fi

    # 缺失或装在别处：先归位到 ~/.local（与其他 agent 一样只保留一份）
    if [ "$mode" != local ]; then
        if [ "$mode" = migrate ] && [ -n "$old_prefix" ]; then
            if uninstall_npm_pkg "$OPENCLAW_NPM_PACKAGE" "$old_prefix"; then
                log "==> 已从 $old_prefix 卸载 $OPENCLAW_NPM_PACKAGE"
            else
                log "!! 旧位置 $old_prefix 未能卸载，安装后可能出现两份并存"
            fi
        fi
        if ! openclaw_npm_install "$secs" "$prefix"; then
            failures=$((failures + 1))
            log "!! openclaw 安装失败"
            return 0
        fi
        # 旧位置不是 npm 管理的（standalone/brew 单文件）：把旧命令路径改指向新装 bin
        if [ "$mode" = migrate ] && [ -z "$old_prefix" ]; then
            takeover_cmd openclaw "$existing"
        fi
    fi

    # 让 shell 内 command -v 命中 ~/.local 里的那份
    case ":$PATH:" in
        "$LOCAL_BIN:"*) ;;
        *) PATH="$LOCAL_BIN:$PATH" ;;
    esac
    export PATH

    if ! command -v openclaw >/dev/null 2>&1; then
        failures=$((failures + 1))
        log "!! openclaw 安装后不在 PATH 上"
        return 0
    fi

    # 自带 update：升级 CLI（并完成插件/gateway 收尾）
    if openclaw update --help >/dev/null 2>&1; then
        if ! openclaw_self_update "$secs" "$prefix"; then
            log "!! openclaw update 失败，改用 npm 重装到 ${prefix}"
            if openclaw_npm_install "$secs" "$prefix"; then
                log "==> npm 已重装 openclaw，再试一次自带 update"
                openclaw_self_update "$secs" "$prefix" || \
                    log "!! openclaw update 仍失败：CLI 可能是新版但后置检查未完成"
            else
                failures=$((failures + 1))
                log "!! openclaw 重装失败"
                return 0
            fi
        fi
    else
        log "==> 当前 openclaw 不支持 update 子命令，改用 npm 安装 latest"
        if openclaw_npm_install "$secs" "$prefix"; then
            openclaw_self_update "$secs" "$prefix" || \
                log "!! openclaw update 仍不可用，跳过 CLI 自带升级"
        else
            failures=$((failures + 1))
            log "!! openclaw 更新失败"
            return 0
        fi
    fi

    local after
    after="$(openclaw_version)"
    log "==> openclaw 版本: ${before:-(未安装)} -> ${after:-(未知)}（命令 $(command -v openclaw 2>/dev/null || echo 未找到)）"

    verify_tool_in_local openclaw "$existing"
}

# ---------------------------------------------------------------------------
# hermes（固定在 lark-cli 之前；官方安装器 / 自带 update，装到当前用户）
# ---------------------------------------------------------------------------
#
# Hermes Agent 的官方分发是源码安装器（install.sh / install.ps1）：默认
# HERMES_HOME=~/.hermes，源码检出在 ~/.hermes/hermes-agent，启动器发布到
# ~/.local/bin/hermes（Windows 为 HERMES_HOME\bin）。更新由自带的
# `hermes update --yes` 完成（stable 通道、可回退）；失败或缺失时重跑官方
# 安装器即可修复/安装（--non-interactive 避免任何交互提示）。
#
# 注意：不要把 Hermes 当成普通 npm 工具；npm 上的 hermes-agent 是社区桥接包，
# 官方文档以 install.sh + `hermes update` 为准。
HERMES_HOME="${HERMES_HOME:-$HOME_DIR/.hermes}"
HERMES_INSTALL_URL="${HERMES_INSTALL_URL:-https://hermesagent.com/install.sh}"

hermes_version() {
    local bin
    bin="$(command -v hermes 2>/dev/null)" || return 0
    "$bin" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?' | head -n 1
}

# 官方安装器：缺失即装，也用于 update 失败后的回退/修复。
hermes_run_installer() {
    local secs="$1"
    retry_net "$secs" "hermes install.sh" \
        env HERMES_HOME="$HERMES_HOME" \
        bash -c "curl -fsSL $HERMES_INSTALL_URL | bash -s -- --non-interactive"
}

# 自带 update：非交互升级源码检出、依赖与启动器。
hermes_self_update() {
    local secs="$1"
    retry_net "$secs" "hermes update" \
        env HERMES_HOME="$HERMES_HOME" \
        hermes update --yes
}

ensure_hermes() {
    local secs=1800
    local existing before=""
    existing="$(command -v hermes 2>/dev/null)" || existing=""
    [ -n "$existing" ] && before="$(hermes_version)"

    if [ -z "$existing" ]; then
        log "==> hermes 未安装，运行官方安装器（HERMES_HOME=${HERMES_HOME}）"
    else
        log "==> hermes 现有命令: ${existing}（当前版本 ${before:-未知}）"
    fi

    if [ "$DRY_RUN" = 1 ]; then
        if [ -n "$existing" ]; then
            log "[dry-run] 将执行: HERMES_HOME=$HERMES_HOME hermes update --yes"
        else
            log "[dry-run] 将执行: HERMES_HOME=$HERMES_HOME curl -fsSL $HERMES_INSTALL_URL | bash -s -- --non-interactive"
        fi
        return 0
    fi

    # 已有安装：优先自带 update；不支持或失败则回退官方安装器修复。
    if [ -n "$existing" ]; then
        if hermes update --help >/dev/null 2>&1; then
            if ! hermes_self_update "$secs"; then
                log "!! hermes update 失败，改用官方安装器修复/更新"
                if ! hermes_run_installer "$secs"; then
                    failures=$((failures + 1))
                    log "!! hermes 官方安装器失败"
                    return 0
                fi
            fi
        else
            log "==> 当前 hermes 不支持 update 子命令，运行官方安装器更新"
            if ! hermes_run_installer "$secs"; then
                failures=$((failures + 1))
                log "!! hermes 官方安装器失败"
                return 0
            fi
        fi
    else
        if ! hermes_run_installer "$secs"; then
            failures=$((failures + 1))
            log "!! hermes 官方安装器失败"
            return 0
        fi
    fi

    # 官方安装器把启动器发布到 ~/.local/bin；确保本脚本命中那一份
    case ":$PATH:" in
        "$LOCAL_BIN:"*) ;;
        *) PATH="$LOCAL_BIN:$PATH" ;;
    esac
    export PATH

    if ! command -v hermes >/dev/null 2>&1; then
        failures=$((failures + 1))
        log "!! hermes 安装/更新后不在 PATH 上"
        return 0
    fi

    # 旧位置不是 ~/.local/bin 的启动器：改指向 ~/.local/bin/hermes（可写才接管）
    if [ -n "$existing" ] && [ -x "$LOCAL_BIN/hermes" ] && \
       [ "$(resolve_path "$existing")" != "$(resolve_path "$LOCAL_BIN/hermes")" ]; then
        takeover_cmd hermes "$existing" "$LOCAL_BIN/hermes"
    fi

    local after
    after="$(hermes_version)"
    log "==> hermes 版本: ${before:-(未安装)} -> ${after:-(未知)}（命令 $(command -v hermes 2>/dev/null || echo 未找到)）"

    verify_tool_in_local hermes "$existing"
}

# ---------------------------------------------------------------------------
# lark-cli（固定在 multica 之前；缺失即装 + 当前用户 ~/.local 内更新）
# ---------------------------------------------------------------------------
#
# npm 包 @larksuite/cli，装到当前用户 ~/.local（无需 sudo）。
# 更新走自带的 `lark-cli update --json`：它会安装新版 CLI 并同步 CLI 管理的
# Skills（~/.agents/skills 等）。
#
# 两个必须满足的条件（2026-12-19 实测）：
#   1. npm 11 默认拦截 install scripts，而该包 postinstall 负责下载原生二进制
#      → npm 安装必须显式放行 --allow-scripts=@larksuite/cli；
#   2. `lark-cli update` 内部执行 `npm install -g @larksuite/cli@<最新>`，随后用
#      PATH 命中的 lark-cli --version 校验。npm 默认装到全局 prefix（如
#      /opt/homebrew）不会动 ~/.local 的那份 → 必须传 npm_config_prefix=<目标>
#      且 PATH 最先命中同一份二进制，否则报 update_error
#      "new binary verification failed"。
LARK_CLI_NPM_PACKAGE="${LARK_CLI_NPM_PACKAGE:-@larksuite/cli}"

lark_cli_version() {
    local bin
    bin="$(command -v lark-cli 2>/dev/null)" || return 0
    "$bin" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?' | head -n 1
}

# npm 安装/重装 lark-cli 到 prefix（放行 postinstall 下载原生二进制）
lark_npm_install() {
    local secs="$1" prefix="$2"
    retry_net "$secs" "npm install -g $LARK_CLI_NPM_PACKAGE@latest" \
        npm install -g "$LARK_CLI_NPM_PACKAGE@latest" \
        --registry="$NPM_REGISTRY" --prefix="$prefix" \
        --allow-scripts="$LARK_CLI_NPM_PACKAGE"
}

# 用自带 update 升级 CLI 并同步 managed Skills。
# npm_config_prefix 必须指向该二进制的 prefix，否则 npm 会装到别处、校验到旧版。
lark_cli_self_update() {
    local secs="$1" prefix="$2"
    retry_net "$secs" "lark-cli update" \
        env npm_config_prefix="$prefix" npm_config_registry="$NPM_REGISTRY" \
        lark-cli update --json
}

ensure_lark() {
    local secs=600

    if ! command -v npm >/dev/null 2>&1; then
        if [ "$npm_missing_reported" != 1 ]; then
            npm_missing_reported=1
            failures=$((failures + 1))
            log "!! 未找到 npm：跳过 lark-cli"
        fi
        return 0
    fi

    decide_install_plan lark-cli
    local mode="$PLAN_MODE" prefix="$PLAN_PREFIX" existing="$PLAN_EXISTING" real="$PLAN_REAL"
    local old_prefix="$PLAN_OLD_PREFIX"
    local before=""
    [ -n "$existing" ] && before="$(lark_cli_version)"

    log "==> lark-cli 安装方式=${mode}，prefix=$prefix"
    if [ -n "$existing" ]; then
        log "    现有命令: $existing -> ${real}（当前版本 ${before:-未知}）"
    fi
    [ "$mode" = migrate ] && log "    需要迁移到 ${LOCAL_PREFIX}（旧位置：${old_prefix:-非 npm 安装}）"

    if [ "$DRY_RUN" = 1 ]; then
        if [ "$mode" != local ]; then
            [ "$mode" = migrate ] && [ -n "$old_prefix" ] && \
                log "[dry-run] 将执行: npm uninstall -g $LARK_CLI_NPM_PACKAGE --prefix=$old_prefix"
            log "[dry-run] 将执行: npm install -g $LARK_CLI_NPM_PACKAGE@latest --registry=$NPM_REGISTRY --prefix=$prefix --allow-scripts=$LARK_CLI_NPM_PACKAGE"
        fi
        log "[dry-run] 将执行: npm_config_prefix=$prefix npm_config_registry=$NPM_REGISTRY lark-cli update --json"
        return 0
    fi

    # 缺失或装在别处：先归位到 ~/.local（与其他 agent 一样只保留一份）
    if [ "$mode" != local ]; then
        if [ "$mode" = migrate ] && [ -n "$old_prefix" ]; then
            if uninstall_npm_pkg "$LARK_CLI_NPM_PACKAGE" "$old_prefix"; then
                log "==> 已从 $old_prefix 卸载 $LARK_CLI_NPM_PACKAGE"
            else
                log "!! 旧位置 $old_prefix 未能卸载，安装后可能出现两份并存"
            fi
        fi
        if ! lark_npm_install "$secs" "$prefix"; then
            failures=$((failures + 1))
            log "!! lark-cli 安装失败"
            return 0
        fi
        # 旧位置不是 npm 管理的（standalone/brew 单文件）：把旧命令路径改指向新装 bin
        if [ "$mode" = migrate ] && [ -z "$old_prefix" ]; then
            takeover_cmd lark-cli "$existing"
        fi
    fi

    # 让 shell 内 command -v 命中 ~/.local 里的那份
    case ":$PATH:" in
        "$LOCAL_BIN:"*) ;;
        *) PATH="$LOCAL_BIN:$PATH" ;;
    esac
    export PATH

    if ! command -v lark-cli >/dev/null 2>&1; then
        failures=$((failures + 1))
        log "!! lark-cli 安装后不在 PATH 上"
        return 0
    fi

    # 自带 update：升级 CLI + 同步 managed Skills
    if lark-cli update --help >/dev/null 2>&1; then
        if ! lark_cli_self_update "$secs" "$prefix"; then
            log "!! lark-cli update 失败，改用 npm 重装到 ${prefix}"
            if lark_npm_install "$secs" "$prefix"; then
                log "==> npm 已重装 lark-cli，再试一次自带 update 同步 skills"
                lark_cli_self_update "$secs" "$prefix" || \
                    log "!! lark-cli update 仍失败：CLI 可能是新版但 skills 未同步"
            else
                failures=$((failures + 1))
                log "!! lark-cli 重装失败"
                return 0
            fi
        fi
    else
        log "==> 当前 lark-cli 不支持 update 子命令，改用 npm 安装 latest"
        if lark_npm_install "$secs" "$prefix"; then
            lark_cli_self_update "$secs" "$prefix" || \
                log "!! lark-cli update 仍不可用，跳过 skills 同步"
        else
            failures=$((failures + 1))
            log "!! lark-cli 更新失败"
            return 0
        fi
    fi

    local after
    after="$(lark_cli_version)"
    log "==> lark-cli 版本: ${before:-(未安装)} -> ${after:-(未知)}（命令 $(command -v lark-cli 2>/dev/null || echo 未找到)）"

    verify_tool_in_local lark-cli "$existing"
    # 实测 /usr/local 那份 owner 为 nobody、自动卸载不了，只靠 verify_tool_in_local
    # （脚本内已把 ~/.local 前置）会误报成功——用户的 shell 仍命中旧版。
    warn_shadow_copies lark-cli "$LARK_CLI_NPM_PACKAGE"
}

# ---------------------------------------------------------------------------
# multica
# ---------------------------------------------------------------------------

multica_version() {
    command -v multica >/dev/null 2>&1 || return 0
    multica version 2>/dev/null | head -n 1
}

# 安装器把二进制放进 $MULTICA_BIN_DIR，并在结尾用 `command -v multica` 自检；
# 目录不在 PATH 上时它会以 exit 1 收尾（“installed but not found on PATH”），
# 明明装好了却被记成失败。所以先把它塞进 PATH。
multica_bin_on_path() {
    [ -d "$MULTICA_BIN_DIR" ] || return 0
    case ":$PATH:" in
        *":$MULTICA_BIN_DIR:"*) return 0 ;;
    esac
    PATH="$MULTICA_BIN_DIR:$PATH"
    export PATH
}

# multica CLI 自带 `update` 子命令，是比官方 install.sh 更适合的升级路径：
#   - 它用 selfexec.Resolve + EvalSymlinks 取「当前真正在跑的二进制」，在同一目录
#     建临时文件再 rename 覆盖（server/internal/cli/update.go），全程不写
#     /usr/local/bin，因此非 root 用户永不触发 sudo；
#   - 原地替换，PATH 与已有安装位置都不变，不需要接管旧路径；
#   - 自带 SHA-256 校验、brew 安装自动走 brew upgrade。
# 唯一前提是二进制所在目录可写：当年用 sudo 装进 /usr/local/bin 的那种，
# 会在 CreateTemp 处报 permission denied（实测 exit 1，非交互、不卡密码）。
# 所以策略是：先试 `multica update`，失败再回退官方 install.sh + MULTICA_BIN_DIR。

# 老版本没有 update 子命令时不能盲试（会以 unknown command 失败并浪费一次网络）。
multica_update_supported() {
    command -v multica >/dev/null 2>&1 || return 1
    multica update --help >/dev/null 2>&1
}

# 原地升级。成功返回 0；失败返回非 0，由调用方决定是否回退安装器。
multica_cli_update() {
    local before after rc=0
    before="$(multica_version)"
    log "==> multica CLI 原地升级: multica update"
    # 直连跑一次，输出直通终端（run_cmd 会 tee 到日志）。
    # 不用 retry_net：它把任何失败都描述成「直连失败」，而这里最常见的失败是
    # 二进制目录不可写（当年 sudo 装进 /usr/local/bin），重试纯属浪费流量。
    # 记录本轮开始前的日志行数，只为区分「本次」的 permission denied——
    # 直接 tail 日志会把上一轮的历史报错也算进来，造成误判。
    local log_start=0
    [ -f "$LOG_FILE" ] && log_start="$(wc -l <"$LOG_FILE" 2>/dev/null | tr -d ' ')"
    run_cmd 900 multica update || rc=$?
    if [ "$rc" -ne 0 ]; then
        # 从本轮新增的日志判断失败类型，给一句比「直连失败」准确的说明
        if [ "$(tail -n +$(( ${log_start:-0} + 1 )) "$LOG_FILE" 2>/dev/null | grep -ci 'permission denied')" -gt 0 ] 2>/dev/null; then
            log "!! multica update 无法写入自身目录（该二进制可能是 sudo 安装的），改走回退安装器"
        elif [ "$proxy_ok" = 1 ]; then
            log "!! multica update 失败，改用代理 $PROXY_HTTP 重试一次"
            rc=0
            run_cmd 900 --proxy multica update || rc=$?
        fi
    fi
    after="$(multica_version)"
    log "==> multica 版本: ${before:-未知} -> ${after:-未知}"
    return "$rc"
}

run_multica_installer() {
    # MULTICA_BIN_DIR 必须导出给安装器：不传时它会先试 /usr/local/bin，
    # 不可写就 `sudo mv`，在非 root 用户（尤其是 cron）下直接卡死等密码。
    # 这里同时保证目录存在且可写，把安装器逼到「直接 mv 到用户目录」这一支。
    if [ "$DRY_RUN" = 1 ]; then
        log "[dry-run] mkdir -p $MULTICA_BIN_DIR && MULTICA_BIN_DIR=$MULTICA_BIN_DIR curl -fsSL $MULTICA_INSTALL_SH | bash"
        return 0
    fi
    if ! mkdir -p "$MULTICA_BIN_DIR" 2>/dev/null || [ ! -w "$MULTICA_BIN_DIR" ]; then
        log "!! multica 安装目录不可写: ${MULTICA_BIN_DIR}（请设置 MULTICA_BIN_DIR 指向可写目录）"
        return 1
    fi
    multica_bin_on_path
    # 管道右侧的 bash 继承父进程环境，因此 MULTICA_BIN_DIR 会一路传到安装器里。
    retry_net 900 "multica install.sh" \
        env MULTICA_BIN_DIR="$MULTICA_BIN_DIR" \
        bash -c "curl -fsSL $MULTICA_INSTALL_SH | bash"
}

daemon_running() {
    local out="$1" rc="$2"
    if printf '%s' "$out" | grep -qiE 'not running|stopped|inactive|no daemon|未运行'; then
        return 1
    fi
    [ "$rc" -eq 0 ]
}

# 安装/接管之后核对：PATH 上实际命中的 multica 必须是 $MULTICA_BIN_DIR 里那个。
# 旧版本常装在 /usr/local/bin（需要 sudo 才能删），若用户 shell 的 PATH 把该目录
# 排在 ~/.local/bin 之前，会一直跑旧二进制——脚本内看着升级成功，用户却是旧版。
#
# 只在「回退安装器」后调用：install.sh 会把新二进制写进 $MULTICA_BIN_DIR，
# 此时与 PATH 命中路径不一致就意味着用户仍在跑旧的。/usr/local/bin 里的
# 旧副本是否还存在，也可以据此提醒手工清理。
# 原地 `multica update` 不走这里：它替换的就是 PATH 上那个文件本身，
# 路径本来就该和 $MULTICA_BIN_DIR 不同，按这里的规则判断只会误报。
verify_multica_resolution() {
    local want hit=""
    local dir
    # dry-run 什么都没装，此时的「命中旧版本」是必然结果，不是问题
    [ "$DRY_RUN" = 1 ] && return 0
    want="$MULTICA_BIN_DIR/multica"
    # 在用户原始 PATH 上找，而不是脚本改过的 PATH
    local IFS=":"
    for dir in $ORIGINAL_PATH; do
        [ -n "$dir" ] || continue
        if [ -f "$dir/multica" ] && [ -x "$dir/multica" ]; then
            hit="$dir/multica"
            break
        fi
    done
    [ -n "$hit" ] || return 0
    [ "$(resolve_path "$hit")" = "$(resolve_path "$want")" ] && return 0
    log "!! 用户 shell 会先命中 ${hit}（不是 ${want}）：那里仍是旧版本 multica"
    log "   请把 $MULTICA_BIN_DIR 排在 $(dirname "$hit") 之前，或删除旧文件：sudo rm -f $hit"
}

ensure_multica() {
    if command -v multica >/dev/null 2>&1; then
        local existing
        existing="$(command -v multica 2>/dev/null || true)"

        # 首选 CLI 自带 update：原地替换、免 root、不动 PATH。
        if multica_update_supported; then
            if [ "$DRY_RUN" = 1 ]; then
                log "[dry-run] multica update（原地升级，免 root）"
                return 0
            fi
            if multica_cli_update; then
                # 原地升级不改安装位置，PATH 命中的仍是同一个文件，无需核对
                return 0
            fi
            log "!! multica update 未能完成，回退官方安装器（会装到 MULTICA_BIN_DIR）"
        else
            log "==> 当前 multica 不支持 update 子命令，直接走官方安装器"
        fi

        # 回退：旧版本没有 update，或 update 因权限/网络失败。
        if ! run_multica_installer; then
            failures=$((failures + 1))
            log "!! multica 升级失败，继续后续步骤"
            return 0
        fi
        multica_bin_on_path
        # 安装器只写 $MULTICA_BIN_DIR。旧版本若还在 /usr/local/bin，PATH 里
        # 可能仍先命中旧路径，于是「升级了但版本没变」，故把旧路径改指向新二进制。
        # 先确认新二进制真的落盘：macOS 走 Homebrew 分支时不写该目录，
        # 此时接管会指向不存在的文件，反而把 multica 弄坏。
        if [ -x "$MULTICA_BIN_DIR/multica" ]; then
            takeover_cmd multica "$existing" "$MULTICA_BIN_DIR/multica"
        fi
        verify_multica_resolution
        return 0
    fi

    log "==> multica 未安装，运行官方安装器"
    if ! run_multica_installer; then
        failures=$((failures + 1))
        log "!! multica 安装失败"
        return 0
    fi
    multica_bin_on_path
    if [ "$DRY_RUN" != 1 ] && ! command -v multica >/dev/null 2>&1; then
        failures=$((failures + 1))
        log "!! 安装器执行完成但未找到 multica 命令，请检查 PATH"
        return 0
    fi
    verify_multica_resolution

    log "==> multica setup self-host --server-url $MULTICA_SERVER_URL --app-url $MULTICA_SERVER_URL"
    if ! run_cmd 600 multica setup self-host \
        --server-url "$MULTICA_SERVER_URL" --app-url "$MULTICA_SERVER_URL"; then
        failures=$((failures + 1))
        log "!! multica setup 失败，请查看上方输出"
    fi
}

# ---------------------------------------------------------------------------
# 收尾：所有 agent 更新完成后统一重启一次 multica daemon
# ---------------------------------------------------------------------------
#
# 之前每轮只在「CLI 版本变了」时才 restart，codex/claude/dsh 换了版本 daemon
# 并不会重新扫描，导致已升级的 agent 仍以旧二进制在跑。现在统一在末尾 restart，
# daemon 重启时会重新扫描 PATH 上的 CLI，顺带校验它们是否都被注册。
restart_multica_daemon() {
    if ! command -v multica >/dev/null 2>&1; then
        log "==> 未找到 multica，跳过 daemon restart"
        return 0
    fi

    local status_out status_rc
    status_out="$(capture_base multica daemon status)"
    status_rc=$?

    # run_cmd 已经用 env -u 清掉了代理变量：daemon 是长驻进程，
    # 继承 http_proxy/all_proxy 会把它传给之后每个 agent 子进程（2026-09-23 教训）。
    if daemon_running "$status_out" "$status_rc"; then
        log "==> multica daemon restart（加载本轮更新的 agent，已清除代理变量）"
        if ! run_cmd 300 multica daemon restart; then
            failures=$((failures + 1))
            log "!! multica daemon restart 失败"
            return 0
        fi
    else
        log "==> multica daemon 未运行，执行 daemon start（已清除代理变量）"
        if ! run_cmd 300 multica daemon start; then
            failures=$((failures + 1))
            log "!! multica daemon start 失败"
            return 0
        fi
    fi

    # 重启后校验：装了的 agent 必须在 daemon 的 Agents 列表里，否则说明 PATH 有缺陷
    [ "$DRY_RUN" = 1 ] && return 0
    sleep 2
    local agents_line want
    agents_line="$(capture_base multica daemon status | sed -n 's/^[[:space:]]*//; /^[Aa]gents:/p' | head -n 1)"
    log "    daemon 已注册 agents: ${agents_line:-（读不到 status）}"
    # status 没给出 Agents 行时只提示，不判失败：不同 multica 版本的表格式可能不同
    [ -n "$agents_line" ] || return 0
    for want in $SELECTED_AGENTS; do
        if command -v "$want" >/dev/null 2>&1 && ! printf '%s' "$agents_line" | grep -qw "$want"; then
            failures=$((failures + 1))
            log "!! daemon 未注册 ${want}（PATH 或扫描问题），该 agent 将离线"
        fi
    done
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------

main() {
    parse_args "$@"
    if [ "$SHOW_HELP" = 1 ]; then
        usage
        return 0
    fi

    mkdir -p "$LOG_DIR" 2>/dev/null || true
    : >>"$LOG_FILE" 2>/dev/null || true

    log "========== agent-weekly-update (bash) 开始 =========="
    local argdesc=""
    [ "$DRY_RUN" = 1 ] && argdesc="dry-run "
    [ "$FORCE_REBUILD" = 1 ] && argdesc="${argdesc}force-rebuild "
    [ "$EXISTS_ONLY" = 1 ] && argdesc="${argdesc}exists "
    log "==> 参数: ${argdesc}（解析 agent 选择）"

    # agent 选择必须在任何安装动作之前定下来：默认只有 dsh
    if ! resolve_selection; then
        log "!! agent 选择无效，请用 --help 查看可选值"
        return 1
    fi
    log "==> 本轮更新 agents: ${SELECTED_AGENTS}${SELECTED_STAGES:+（附加阶段: ${SELECTED_STAGES}）}"

    # 始终把 ~/.local/bin 放到 PATH 最前：即使它已经出现在 PATH 靠后的位置
    # （常见于交互 shell），也要让脚本内命中并更新 ~/.local 里的那一份。
    PATH="$LOCAL_BIN:$PATH"
    export PATH

    if command -v timeout >/dev/null 2>&1; then
        TIMEOUT_BIN=timeout
    elif command -v gtimeout >/dev/null 2>&1; then
        TIMEOUT_BIN=gtimeout
    else
        TIMEOUT_BIN=""
        log "==> 未找到 timeout/gtimeout，超时降级为后台定时 kill"
    fi

    detect_proxy
    diagnose

    # corepack 托管的 pnpm 默认去 registry.npmjs.org 静默下载、且无日志无超时
    # （2026-12-24 实测在 pnpm store path 处卡了 6 分 34 秒）。这里统一改指向镜像，
    # 并关闭下载提示；后续所有 pnpm 调用都继承这两个变量。
    export COREPACK_ENABLE_DOWNLOAD_PROMPT=0
    export COREPACK_NPM_REGISTRY="$NPM_REGISTRY"

    local t
    for t in $NPM_AGENT_TOOLS; do
        tool_selected "$t" || continue
        case "$t" in
            reasonix) ensure_npm_tool reasonix reasonix 600 ;;
            codex) ensure_npm_tool codex @openai/codex 600 ;;
            # claude 的 bin 真身是 bin/claude.exe，靠 postinstall 落地；npm 11 会拦
            # install scripts，不放行会留下 1KB 占位符（--version 报 native binary
            # not installed）。所以必须显式 --allow-scripts。
            claude) ensure_npm_tool claude @anthropic-ai/claude-code 600 @anthropic-ai/claude-code ;;
            # dsh 单独走 ensure_dsh：直接装 latest，并带安装方式迁移与自检
            dsh) ensure_dsh ;;
        esac
    done

    stage_selected runtime && ensure_runtime
    stage_selected openclaw && ensure_openclaw
    stage_selected hermes && ensure_hermes
    stage_selected lark && ensure_lark
    stage_selected multica && ensure_multica

    # 所有 agent 更新完再统一重启一次 daemon（不再在每个阶段里各自 restart）
    restart_multica_daemon

    if [ "$failures" -gt 0 ]; then
        log "==> 本轮完成，有 $failures 个步骤失败"
        return 1
    fi
    log "==> 本轮完成，全部成功"
    return 0
}

# 直接执行时运行 main；被 source 时只暴露函数（便于测试与复用）
if [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
    main "$@"
    exit $?
fi
