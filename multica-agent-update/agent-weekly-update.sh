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
#   - 所选阶段全部通过后，统一校验并启动或重启 multica daemon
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

// 比较两个版本号，输出 -1/0/1（与 compareVersions 一致）。
function cmdCmp(a, b) {
  let out = 0
  try {
    out = compareVersions(a, b)
  } catch {
    process.stderr.write(`resolver: invalid version: ${a} / ${b}\n`)
    process.exitCode = 3
    return
  }
  process.stdout.write(String(out < 0 ? -1 : out > 0 ? 1 : 0))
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
    else if (cmd === 'cmp') cmdCmp(rest[0], rest[1] || '')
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
PROXY_SOCKS="${PROXY_SOCKS:-socks5://127.0.0.1:7891}"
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
PARSE_ERROR=0      # 参数解析出错时置 1，main 直接失败退出

# 内存预检阈值（MB）。可用内存低于 MEM_MIN_MB 时警告，低于 MEM_SKIP_MB 时直接跳过
# 本轮升级，避免升级过程被 OOM killer 杀掉。可用环境变量覆盖（测试用）。
MEM_MIN_MB="${AWU_MEM_MIN_MB:-512}"
MEM_SKIP_MB="${AWU_MEM_SKIP_MB:-128}"

failures=0
log_writes=0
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
    if [ "$log_writes" = 1 ]; then
        printf '%s\n' "$line" >>"$LOG_FILE" 2>/dev/null || true
    fi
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
所选阶段全部通过后，才启动或重启 multica daemon 并检查运行状态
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
                if [ $# -lt 2 ] || [ -z "${2:-}" ] || [ "${2#-}" != "$2" ]; then
                    log "!! --agents 需要一个非空的 agent 列表（逗号分隔）"
                    PARSE_ERROR=1
                    # 空字符串值（--agents ""）直接吞掉，避免再被当成未知参数；
                    # 缺值或以 - 开头的下一个参数不吞，留给循环继续解析。
                    [ $# -ge 2 ] && [ -z "${2:-}" ] && shift
                else
                    AGENTS="$2"
                    AGENTS_GIVEN=1
                    shift
                fi
                ;;
            --agents=*)
                AGENTS="${1#--agents=}"
                AGENTS_GIVEN=1
                if [ -z "$AGENTS" ]; then
                    log "!! --agents= 需要非空的 agent 列表（逗号分隔）"
                    PARSE_ERROR=1
                fi
                ;;
            --all) AGENTS="all"; AGENTS_GIVEN=1 ;;
            --exists) EXISTS_ONLY=1 ;;
            # --only 是旧参数名，保留兼容：同样可选 agent 名，另支持 runtime/multica/npm
            --only)
                if [ $# -lt 2 ] || [ -z "${2:-}" ] || [ "${2#-}" != "$2" ]; then
                    log "!! --only 需要一个非空的 agent/阶段名"
                    PARSE_ERROR=1
                    [ $# -ge 2 ] && [ -z "${2:-}" ] && shift
                else
                    AGENTS="$2"
                    AGENTS_GIVEN=1
                    shift
                fi
                ;;
            --only=*)
                AGENTS="${1#--only=}"
                AGENTS_GIVEN=1
                if [ -z "$AGENTS" ]; then
                    log "!! --only= 需要非空的 agent/阶段名"
                    PARSE_ERROR=1
                fi
                ;;
            --help|-h) SHOW_HELP=1 ;;
            *)
                log "!! 未知参数: $1（使用 --help 查看用法）"
                PARSE_ERROR=1
                ;;
        esac
        shift
    done
    # --exists 是独立模式，与显式选择混用会让 ``--all`` 被静默忽略，必须报错
    if [ "$EXISTS_ONLY" = 1 ] && [ "$AGENTS_GIVEN" = 1 ]; then
        log "!! --exists 不能与 --agents/--only/--all 同时使用"
        PARSE_ERROR=1
    fi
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
    local tokens

    if [ "$EXISTS_ONLY" = 1 ]; then
        if [ "$AGENTS_GIVEN" = 1 ]; then
            log "!! --exists 不能与 --agents/--only/--all 同时使用" >&2
            return 1
        fi
        # --exists：沿 ALL_AGENTS 逐个探测可执行文件；本地 ~/.local/bin 也算
        # （resolve_selection 在 PATH 前置之前执行，必须显式检查该目录）。
        # --exists 只选已安装的 agent；如果选中 dsh，则带上依赖它的 runtime。
        for tok in $ALL_AGENTS; do
            if command -v "$tok" >/dev/null 2>&1 || [ -x "$LOCAL_BIN/$tok" ]; then
                names="$names $tok"
            fi
        done
        names="${names# }"
        if [ -n "$names" ]; then
            log "==> --exists 检测到已安装的 agent: $names"
        else
            log "==> --exists 未检测到任何已安装的 agent"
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
        raw="$(printf '%s' "$AGENTS" | tr ',[:space:]' ' ')"
        case "$raw" in
            *[![:space:]]*) ;;
            *) log "!! --agents/--only 需要非空的 agent 列表" >&2; return 1 ;;
        esac
        read -r -a tokens <<< "$raw"
        for tok in "${tokens[@]}"; do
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
    local value
    if value="$(stat -c %Y "$1" 2>/dev/null)" || value="$(stat -f %m "$1" 2>/dev/null)"; then
        printf '%s\n' "$value"
    else
        printf '0\n'
    fi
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

# macOS 无 GNU timeout 时，用 Bash 作业控制为命令和 watchdog 分配独立组。
timed_exec() (
    local secs="$1" flag pid wd rc
    shift
    if [ -n "$TIMEOUT_BIN" ]; then
        exec "$TIMEOUT_BIN" --kill-after=2 "$secs" "$@"
    fi
    flag="$(mktemp "${TMPDIR:-/tmp}/awu-deadline.XXXXXX")" || return 125
    set -m
    "$@" & pid=$!
    (
        set +m
        sleep "$secs"
        printf 'timeout\n' >"$flag"
        kill -TERM -- "-$pid" 2>/dev/null
        sleep 2
        kill -KILL -- "-$pid" 2>/dev/null
    ) </dev/null >/dev/null 2>&1 & wd=$!
    trap 'kill -TERM -- "-$wd" "-$pid" 2>/dev/null; rm -f "$flag"; exit 130' INT TERM
    wait "$pid" 2>/dev/null
    rc=$?
    if [ -s "$flag" ]; then
        # 首进程退出并不表示忽略 TERM 的子进程已退出；等 watchdog 完成 KILL。
        wait "$wd" 2>/dev/null
        rc=124
    else
        kill -TERM -- "-$wd" 2>/dev/null
        wait "$wd" 2>/dev/null
    fi
    rm -f "$flag"
    return "$rc"
)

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

    local rc=0 out
    out="$(mktemp "${TMPDIR:-/tmp}/awu-out.XXXXXX")" || return 125
    if [ "$envmode" = proxy ]; then
        timed_exec "$secs" env https_proxy="$PROXY_HTTP" http_proxy="$PROXY_HTTP" all_proxy="$PROXY_SOCKS" \
            HTTPS_PROXY="$PROXY_HTTP" HTTP_PROXY="$PROXY_HTTP" ALL_PROXY="$PROXY_SOCKS" \
            "$@" >"$out" 2>&1 || rc=$?
    else
        timed_exec "$secs" env -u https_proxy -u http_proxy -u all_proxy \
            -u HTTPS_PROXY -u HTTP_PROXY -u ALL_PROXY -u no_proxy -u NO_PROXY \
            "$@" >"$out" 2>&1 || rc=$?
    fi
    tee -a "$LOG_FILE" <"$out"
    rm -f "$out"
    if [ "$rc" -eq 124 ]; then
        log "!! 命令超时(${secs}s): $*"
        return 124
    fi
    if [ "$rc" -eq 137 ]; then
        # 137 = SIGKILL（128+9），最可能是内核 OOM killer 杀掉进程；超时路径已被
        # 上面的 124 单独处理，走到这里说明不是脚本主动超时。
        log "!! 命令被 SIGKILL 杀掉（疑似 OOM），请检查系统日志：dmesg | grep -i 'out of memory' 或 grep -i kprocess $*"
        return 137
    fi
    return "$rc"
}

# 只读探针也有期限；保留退出状态供调用方判断。
capture_base() {
    capture_base_for 20 "$@"
}

capture_base_for() {
    local secs="$1" out rc=0
    shift
    out="$(mktemp "${TMPDIR:-/tmp}/awu-capture.XXXXXX")" || return 125
    timed_exec "$secs" env -u https_proxy -u http_proxy -u all_proxy \
        -u HTTPS_PROXY -u HTTP_PROXY -u ALL_PROXY \
        -u no_proxy -u NO_PROXY "$@" >"$out" 2>&1 || rc=$?
    # 通用状态/版本读取需要 stderr 诊断；pnpm store 单独分离两个流。
    cat "$out"
    rm -f "$out"
    return "$rc"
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
        'ETIMEDOUT|ECONNREFUSED|ECONNRESET|ECONNABORTED|EPROTO|ENOTFOUND|EAI_AGAIN|EHOSTUNREACH|ENETUNREACH|ERR_SOCKET|ERR_SSL|getaddrinfo|socket hang up|connection refused|connection timed out|timed out|timeout was reached|operation timed out|could not resolve host|couldn.t resolve host|temporary failure in name resolution|name or service not known|no such host|failed to connect|connect to .* failed|network error|network timeout|request to .* failed|certificate|TLS handshake|SSL_ERROR|SSL_connect|LibreSSL|(^|[^0-9])(429|502|503|504)([^0-9]|$)'
}

# 网络步骤：直连失败且失败原因确实与网络有关时，才带代理重试一次
retry_net() {
    local secs="$1" label="$2"; shift 2
    local rc=0 log_start="" net=0
    # 记录本轮开始前的日志行数，只看「这次」的输出，别被历史报错带偏
    [ -f "$LOG_FILE" ] && log_start="$(wc -l <"$LOG_FILE" 2>/dev/null | tr -d ' ')"

    run_cmd "$secs" "$@" || rc=$?
    [ "$rc" -eq 0 ] && return 0

    # 超时（124）后不重跑有副作用的命令：脱离进程组的第三方子进程可能仍在写入。
    # SIGKILL（137，疑似 OOM）重试只会再触发一次 OOM，不换代理。
    [ "$rc" -ne 124 ] || return "$rc"
    [ "$rc" -ne 137 ] || return "$rc"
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
    local name="$1" bin out
    case "$name" in
        */*) bin="$name" ;;
        *) bin="$(command -v "$name" 2>/dev/null)" || bin="" ;;
    esac
    [ -n "$bin" ] || return 0
    out="$(capture_base "$bin" --version)" || return 0
    printf '%s\n' "$out" | head -n 1
}

# 从 --version 输出里抽出三段式 semver（含预发布后缀）
semver_of() {
    printf '%s\n' "$1" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?' | head -n 1
}

# 用内置解析器比较两个版本，输出 -1/0/1；读不到时退回逐段数值比较。
cmp_versions() {
    local a="$1" b="$2" rp out
    [ -n "$a" ] && [ -n "$b" ] || return 2
    rp="$(resolver_path 2>/dev/null)" || rp=""
    if [ -n "$rp" ] && command -v node >/dev/null 2>&1; then
        out="$(node "$rp" cmp "$a" "$b" 2>/dev/null)" || out=""
        case "$out" in -1|0|1) printf '%s\n' "$out"; return 0 ;; esac
    fi
    # 退化比较：切掉预发布与 build，逐段数值比较。
    local ai bi a1 a2 a3 b1 b2 b3
    ai="$(printf '%s\n' "$a" | cut -d- -f1 | cut -d+ -f1)"
    bi="$(printf '%s\n' "$b" | cut -d- -f1 | cut -d+ -f1)"
    a1="$(printf '%s\n' "$ai" | cut -d. -f1)"; a2="$(printf '%s\n' "$ai" | cut -d. -f2)"; a3="$(printf '%s\n' "$ai" | cut -d. -f3)"
    b1="$(printf '%s\n' "$bi" | cut -d. -f1)"; b2="$(printf '%s\n' "$bi" | cut -d. -f2)"; b3="$(printf '%s\n' "$bi" | cut -d. -f3)"
    [ -n "$a1" ] && [ -n "$b1" ] || return 2
    local i x y
    for i in 1 2 3; do
        eval "x=\$a$i"; eval "y=\$b$i"
        x="${x:-0}"; y="${y:-0}"
        if [ "$x" -lt "$y" ] 2>/dev/null; then printf '%s\n' -1; return 0; fi
        if [ "$x" -gt "$y" ] 2>/dev/null; then printf '%s\n' 1; return 0; fi
    done
    printf '%s\n' 0
}

# 查询 npm dist-tag 指向的具体版本号（读不到输出空串）
npm_latest_version() {
    local pkg="$1" tag="${2:-latest}" npm out
    npm="$(command -v npm 2>/dev/null)" || return 1
    [ -n "$npm" ] || return 1
    out="$(capture_base_for 60 "$npm" view "$pkg@$tag" version --registry="$NPM_REGISTRY" 2>/dev/null)" || return 1
    semver_of "$out"
}

# 读取系统可用内存（MB）。读不到输出空串。
available_memory_mb() {
    case "$(uname -s)" in
        Darwin)
            command -v vm_stat >/dev/null 2>&1 || { printf '\n'; return 0; }
            local out free inactive speculative pages
            out="$(vm_stat 2>/dev/null)" || { printf '\n'; return 0; }
            free="$(printf '%s\n' "$out" | awk '/^Pages free:/{print $3}' | tr -d '.')"
            inactive="$(printf '%s\n' "$out" | awk '/^Pages inactive:/{print $3}' | tr -d '.')"
            speculative="$(printf '%s\n' "$out" | awk '/^Pages speculative:/{print $3}' | tr -d '.')"
            free="${free:-0}"; inactive="${inactive:-0}"; speculative="${speculative:-0}"
            pages=$(( free + inactive + speculative ))
            [ "$pages" -gt 0 ] 2>/dev/null || { printf '\n'; return 0; }
            printf '%s\n' $(( pages * 4096 / 1024 / 1024 ))
            ;;
        Linux)
            [ -r /proc/meminfo ] || { printf '\n'; return 0; }
            local kb
            kb="$(awk '/^MemAvailable:/{print $2}' /proc/meminfo 2>/dev/null)"
            [ -n "$kb" ] || { printf '\n'; return 0; }
            printf '%s\n' $(( kb / 1024 ))
            ;;
        *) printf '\n' ;;
    esac
}

# 升级前可用内存预检。输出 0（继续）/1（警告后继续）/2（跳过）。
memory_precheck() {
    [ "$DRY_RUN" = 1 ] && { printf '0\n'; return 0; }
    local avail
    avail="$(available_memory_mb)"
    [ -n "$avail" ] || { printf '0\n'; return 0; }
    if [ "$avail" -lt "$MEM_SKIP_MB" ] 2>/dev/null; then
        log "!! 可用内存仅 ${avail}MB（< ${MEM_SKIP_MB}MB），本轮升级跳过以避免 OOM"
        printf '2\n'
    elif [ "$avail" -lt "$MEM_MIN_MB" ] 2>/dev/null; then
        log "!! 可用内存仅 ${avail}MB（< ${MEM_MIN_MB}MB），升级可能被 OOM 杀掉，继续但请留意"
        printf '1\n'
    else
        log "==> 可用内存 ${avail}MB，满足预检阈值（>= ${MEM_MIN_MB}MB）"
        printf '0\n'
    fi
}

npm_global_prefix() {
    local npm out
    npm="$(command -v npm 2>/dev/null)" || return 1
    [ -n "$npm" ] || return 1
    out="$(capture_base "$npm" prefix -g)" || return 1
    printf '%s\n' "$out" | tail -n 1
}

diagnose() {
    log "==> 环境诊断"
    log "    平台: $(uname -s)/$(uname -m) | bash ${BASH_VERSION}"
    local node_bin node_ver
    node_bin="$(command -v node 2>/dev/null)" || node_bin=""
    node_ver="$(node_version)"
    if [ -n "$node_bin" ]; then
        log "    node: ${node_bin}${node_ver:+ (v${node_ver})}"
    else
        log "    node: 未找到"
    fi
    log "    npm: $(command -v npm 2>/dev/null || echo 未找到)"
    local npm
    npm="$(command -v npm 2>/dev/null)" || npm=""
    if [ -n "$npm" ]; then
        log "    npm 版本: $(capture_base "$npm" -v | head -n 1)"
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
#   migrate 装在别处          -> 先安装并校验 ~/.local，再处理旧位置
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
    local name="$1" existing real prefix old_prefix user_hit
    existing="$(command -v "$name" 2>/dev/null)" || existing=""
    # 脚本已把 $LOCAL_BIN 前置，command -v 总是命中 ~/.local 那份；但用户 shell
    # 仍按进入脚本时的 ORIGINAL_PATH 查找。若两份并存且用户 PATH 先命中别处
    # （如 /opt/homebrew/bin 排在 ~/.local/bin 之前），必须把那份当作「当前安装」
    # 并按 migrate 处理，否则只更新 ~/.local 会被旧副本遮蔽、永远清不掉。
    user_hit="$(user_path_hit "$name" 2>/dev/null || true)"
    [ -n "$user_hit" ] && existing="$user_hit"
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
    prefix=""
    [ "$DRY_RUN" = 1 ] || prefix="$(npm_global_prefix || true)"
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
        failures=$((failures + 1))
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

# 用户 shell 实际会命中的命令路径：按进入脚本时的 ORIGINAL_PATH 顺序，
# 取第一个可执行文件（不含脚本自己前置的 $LOCAL_BIN）。
user_path_hit() {
    local name="$1" dir p
    local IFS=":"
    for dir in $ORIGINAL_PATH; do
        [ -n "$dir" ] || continue
        p="$dir/$name"
        [ -f "$p" ] && [ -x "$p" ] || continue
        printf '%s\n' "$p"
        return 0
    done
    return 1
}

# 核对「除了 ~/.local 那份，PATH 上还有没有别的副本」。
#
# verify_tool_in_local 只看 PATH 命中的那一份，而脚本自己前置了 $LOCAL_BIN，
# 所以它通过并不代表用户侧也通过。实测 lark-cli 两份并存且版本不同
# （~/.local 1.0.101 / /usr/local 1.0.48，后者 owner 为 nobody 卸不掉）：
# 脚本日志报升级成功，实际用户跑的还是旧版。这类残留只打一行 log 会被当噪音
# 忽略，所以按硬失败记账，并给出逐条可粘贴的清理命令。
# 判定只看用户 shell 实际会命中哪份：ORIGINAL_PATH 上排在前面的才算真遮蔽，
# 排在 ~/.local 后面的副本用户根本不会跑到，只提示不判失败（避免误报）。
warn_shadow_copies() {
    local name="$1" want list hit hit_real p
    [ "$DRY_RUN" = 1 ] && return 0

    want="$(resolve_path "$LOCAL_BIN/$name" 2>/dev/null || printf '%s\n' "$LOCAL_BIN/$name")"
    list="$(all_cmd_copies "$name" | while IFS= read -r p; do
        [ "$p" = "$want" ] && continue
        printf '%s\n' "$p"
    done)"
    hit="$(user_path_hit "$name" || true)"
    if [ -z "$hit" ]; then
        log "!! ${name}: 进入脚本时的 PATH 没有此命令，请核对调用环境是否包含 $LOCAL_BIN"
        return 0
    fi
    hit_real="$(resolve_path "$hit")"
    if [ "$hit_real" = "$want" ]; then
        [ -n "$list" ] || return 0
        log "==> ${name}: 原始 PATH 先命中 ${hit}（~/.local 那份），其余副本不影响执行"
        while IFS= read -r p; do
            [ -n "$p" ] && log "     ($p)"
        done <<EOF
$list
EOF
        return 0
    fi

    failures=$((failures + 1))
    log "!! ${name}: 原始 PATH 先命中 ${hit}，而升级后的命令在 ${LOCAL_BIN}/${name}"
    log "   请调整 PATH 优先级，或确认归属后通过原安装器处理旧副本："
    while IFS= read -r p; do
        [ -n "$p" ] && log "     $p"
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
    run_cmd 120 npm uninstall -g "$pkg" --prefix="$prefix" >/dev/null 2>&1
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

    [ -f "$new" ] && [ -x "$new" ] || { log "!! 新命令不可执行，保留 $old"; return 1; }
    local tmp
    tmp="$(mktemp -d "$(dirname "$old")/.awu-link.XXXXXX")" || return 1
    # 先在同一文件系统准备链接。只有最后一步替换旧路径，失败时旧命令仍可用。
    if ln -s "$new" "$tmp/link" && mv -f "$tmp/link" "$old"; then
        log "==> $action"
    else
        [ ! -L "$tmp/link" ] || rm -f "$tmp/link"
        rmdir "$tmp" 2>/dev/null || true
        log "!! 接管失败 $old"
        return 1
    fi
    rmdir "$tmp" 2>/dev/null || true
}

# 安装前把「与目标落点同路径」的旧命令挪开。
# claude 曾被官方原生安装器装成 ~/.local/bin/claude -> ~/.local/share/claude/versions/x，
# 这种旧安装不是 npm 管理的（old_prefix 为空），但旧命令路径恰好就是 npm 要写的目标
# 路径，npm 会以 EEXIST 拒绝覆盖，形成「装不上 -> takeover_cmd 永不执行」的死锁。
# 所以安装前先挪开，安装失败再还原，避免把用户的命令弄丢。
STASHED_BIN=""
STASHED_BACKUP=""

stash_conflicting_bin() {
    local target="$1" backup
    STASHED_BIN=""
    STASHED_BACKUP=""
    [ -e "$target" ] || [ -L "$target" ] || return 0
    [ ! -d "$target" ] || [ -L "$target" ] || return 1
    backup="$(mktemp "${target}.awu-backup.XXXXXX")" || return 1
    if mv "$target" "$backup" 2>/dev/null; then
        STASHED_BIN="$target"
        STASHED_BACKUP="$backup"
        log "==> 已把旧命令挪开（避免 npm EEXIST）: ${target} -> ${backup}"
    else
        rm -f "$backup"
        log "!! 无法暂存 ${target}，跳过安装以保留旧命令"
        return 1
    fi
}

restore_stashed_bin() {
    [ -n "$STASHED_BACKUP" ] || return 0
    if [ ! -e "$STASHED_BACKUP" ] && [ ! -L "$STASHED_BACKUP" ]; then
        STASHED_BIN=""
        STASHED_BACKUP=""
        return 0
    fi
    # 不递归删除未知目录，先把半成品目录隔离到同一文件系统。
    local quarantine="" ready=0
    if [ -d "$STASHED_BIN" ] && [ ! -L "$STASHED_BIN" ]; then
        if quarantine="$(mktemp -d "${STASHED_BIN}.awu-partial.XXXXXX")" &&
            mv "$STASHED_BIN" "$quarantine/partial"; then
            ready=1
            log "!! 安装留下的目录已隔离在 ${quarantine}/partial"
        fi
    elif rm -f "$STASHED_BIN"; then
        ready=1
    fi
    if [ "$ready" = 1 ] && mv "$STASHED_BACKUP" "$STASHED_BIN"; then
        log "==> 安装失败，已还原旧命令: ${STASHED_BIN}"
    else
        log "!! 无法恢复 ${STASHED_BIN}；旧命令保存在 ${STASHED_BACKUP}"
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

# 安装与切换集中管理。先验证目标 bin，不能用 PATH 上仍可运行的旧命令代替。
# 独立版 Codex / Claude 的版本目录可能仍有其它命令引用，不自动清理。
install_npm_target() {
    local name="$1" pkg="$2" mode="$3" old_prefix="$4" existing="$5"
    shift 5
    local target="$LOCAL_BIN/$name" old_real="" new_real
    if [ "$DRY_RUN" = 1 ]; then
        "$@"
        return $?
    fi
    if [ "$mode" = migrate ] && [ -n "$existing" ] &&
        { [ "$(resolve_path "$(dirname "$existing")")" != "$(resolve_path "$LOCAL_BIN")" ] ||
          [ "$(basename "$existing")" != "$name" ]; }; then
        old_real="$(resolve_path "$existing")"
    fi
    if [ "$mode" != local ] && ! stash_conflicting_bin "$target"; then
        log "!! ${name} 目标路径无法安全暂存，保留旧安装"
        return 1
    fi
    if ! "$@"; then
        restore_stashed_bin
        return 1
    fi
    if [ ! -x "$target" ]; then
        log "!! $target 缺少可执行文件，重装一次"
        if ! "$@"; then
            restore_stashed_bin
            return 1
        fi
    fi
    new_real="$(resolve_path "$target")"
    if { [ -n "$old_real" ] && [ "$new_real" = "$old_real" ]; } || is_npm_managed "$new_real" "$old_prefix"; then
        log "!! ${target} 仍引用旧安装，不接管或卸载旧命令"
        restore_stashed_bin
        return 1
    fi
    if ! verify_npm_target "$name"; then
        restore_stashed_bin
        return 1
    fi
    drop_stashed_bin
    if [ "$mode" = migrate ]; then
        if [ -n "$old_prefix" ]; then
            if uninstall_npm_pkg "$pkg" "$old_prefix"; then
                log "==> 已从 $old_prefix 卸载 $pkg"
            else
                log "!! 旧位置 $old_prefix 未能卸载，新版仍保留在 ${LOCAL_PREFIX}"
            fi
        elif ! takeover_cmd "$name" "$existing"; then
            log "!! 未能接管 ${existing}，请核对原始 PATH"
        fi
    fi
}

verify_npm_target() {
    local target="$LOCAL_BIN/$1" version
    if [ -f "$target" ] && [ -x "$target" ] && version="$(capture_base_for 30 "$target" --version)" && [ -n "$version" ]; then
        log "==> 目标命令已验证: $target ($version)"
        return 0
    fi
    log "!! 目标命令 $target 未通过版本检查"
    return 1
}

# 清理 npm 安装中途残留的 staging 目录/断链，消除 ENOTEMPTY 死循环。
#
# 根因：npm 全局安装时先在 `$prefix/lib/node_modules/<scope>/` 下建 `.name-<8位随机>`
# 临时目录，装完再 rename 成正式目录。中途失败/被杀会留下这些 `.name-*`；下一次
# `npm install` 复用同名目录时目录非空 → ENOTEMPTY，重试又产生新残留，形成死循环。
# 断掉的 `.name-*` 符号链接也会让 npm 的 rename 失败。这里只清理本包名的 staging。
cleanup_npm_staging() {
    local prefix="$1" pkg="$2" scope="" name="" base="" entry="" full="" cleaned=0
    [ -n "$prefix" ] && [ -n "$pkg" ] || return 0
    [ "$DRY_RUN" = 1 ] && return 0

    # 拆 scope：@scope/name -> scope=@scope, name=name；无 scope -> name=pkg
    case "$pkg" in
        @*/*) scope="${pkg%%/*}"; name="${pkg#*/}" ;;
        *) scope=""; name="$pkg" ;;
    esac
    if [ -n "$scope" ]; then
        base="$prefix/lib/node_modules/$scope"
    else
        base="$prefix/lib/node_modules"
    fi
    [ -d "$base" ] || return 0

    for entry in "$base"/."$name"-*; do
        [ -e "$entry" ] || [ -L "$entry" ] || continue
        # 只删 .name-* 残留目录与断链；指向真实目标的符号链接（可能是用户手工链接）跳过。
        if [ -L "$entry" ] && [ -e "$entry" ]; then
            continue
        fi
        if rm -rf -- "$entry" 2>/dev/null; then
            cleaned=$((cleaned + 1))
            log "==> 清理 npm staging 残留: $entry"
        fi
    done
}

npm_install() {
    local pkg="$1" prefix="$2" secs="$3" allow="${4:-}"
    local rc=0
    cleanup_npm_staging "$prefix" "$pkg"
    if [ -n "$allow" ]; then
        retry_net "$secs" "npm install -g $pkg" \
            npm install -g "$pkg" --registry="$NPM_REGISTRY" --prefix="$prefix" \
            --allow-scripts="$allow" || rc=$?
    else
        retry_net "$secs" "npm install -g $pkg" \
            npm install -g "$pkg" --registry="$NPM_REGISTRY" --prefix="$prefix" || rc=$?
    fi
    if [ "$rc" -ne 0 ]; then
        cleanup_npm_staging "$prefix" "$pkg"
        return "$rc"
    fi
    return 0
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
    [ -n "$existing" ] && before="$(tool_version "$existing")"

    log "==> $name 安装方式=${mode}，prefix=$prefix"
    [ -n "$existing" ] && log "    现有命令: $existing -> $real"
    [ "$mode" = migrate ] && log "    需要迁移到 ${LOCAL_PREFIX}（旧位置：${old_prefix:-非 npm 安装}）"

    # 已装且已是最新：跳过安装（需求 1）。仅对已经装在 ~/.local 的 local 模式：
    # migrate（用户 PATH 命中别处旧副本）必须安装到 ~/.local 后再清掉旧位置。
    if [ -n "$existing" ] && [ -n "$before" ] && [ "$DRY_RUN" != 1 ] && [ "$mode" = local ]; then
        local before_ver latest_ver
        before_ver="$(semver_of "$before")"
        latest_ver="$(npm_latest_version "$pkg" latest)"
        if [ -n "$before_ver" ] && [ -n "$latest_ver" ] && [ "$(cmp_versions "$before_ver" "$latest_ver")" = 0 ]; then
            log "==> $name 已是最新（${before_ver}），跳过安装"
            verify_tool_in_local "$name" "$existing"
            warn_shadow_copies "$name"
            return 0
        fi
    fi

    if ! install_npm_target "$name" "$pkg" "$mode" "$old_prefix" "$existing" \
        npm_install "$pkg" "$prefix" "$secs" "$allow"; then
        failures=$((failures + 1))
        log "!! $name 安装失败"
        return 0
    fi
    [ "$DRY_RUN" != 1 ] || return 0

    local after
    after="$(tool_version "$name")"
    log "==> $name 版本: ${before:-(未安装)} -> ${after:-(未知)}（命令 $(command -v "$name" 2>/dev/null || echo 未找到)）"

    verify_tool_in_local "$name" "$existing"
    warn_shadow_copies "$name"
}

# ---------------------------------------------------------------------------
# dsh：直接装 npm latest（2026-12-19 起）
# ---------------------------------------------------------------------------
#
# 旧逻辑按插件 engines.dsh 与 node 版本挑一个「插件认」的版本，导致 latest
# 永远装不上；现在改成直接装 latest，插件由 runtime 段随 dsh 一起适配/升级。
# 保留 DSH_VERSION（钉死）与 DSH_VERSION_TAG（默认 latest）两个应急开关。

dsh_current_version() {
    local name="${1:-dsh}"
    tool_version "$name" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?' | head -n 1
}

# 安装指定版本到目标 prefix
dsh_install_version() {
    local ver="$1" prefix="$2" secs="$3"
    retry_net "$secs" "npm install -g $DSH_NPM_PACKAGE@$ver" \
        npm install -g "$DSH_NPM_PACKAGE@$ver" \
        --registry="$NPM_REGISTRY" --prefix="$prefix" \
        --allow-scripts="$DSH_ALLOW_SCRIPTS"
}

# 当前 node 是否满足某个 semver 范围。满足返回 0；否则把当前版本打到 stdout 并返回 1。
node_satisfies_range() {
    local range="$1" ver rp
    [ -n "$range" ] || return 0
    ver="$(node_version)"
    [ -n "$ver" ] || return 0
    rp="$(resolver_path 2>/dev/null)" || rp=""
    [ -n "$rp" ] || return 0
    if [ "$(node "$rp" sat "$ver" "$range" 2>/dev/null)" = "yes" ]; then
        return 0
    fi
    printf '%s\n' "$ver"
    return 1
}

# 安装后核对 dsh 的原生绑定平台包是否在。
# node v18 装出来的 dsh 缺 node-addon-require-builtin-<platform>，直到
# `--list-models` 才炸；这里提前把它暴露出来。
dsh_native_binding_ok() {
    local pkgdir="$1" plat=""
    case "$(uname -s 2>/dev/null)" in
        Linux)
            # 架构映射；libc 不确定时（glibc/musl 都可能）接受任意一个
            case "$(uname -m 2>/dev/null)" in
                x86_64|amd64) plat="linux-x64" ;;
                aarch64|arm64) plat="linux-arm64" ;;
                *) return 0 ;;
            esac
            if [ -f "$pkgdir/node_modules/node-addon-require-builtin-${plat}-gnu/index.js" ] || \
               [ -f "$pkgdir/node_modules/node-addon-require-builtin-${plat}-musl/index.js" ]; then
                return 0
            fi
            return 1
            ;;
        Darwin)
            case "$(uname -m 2>/dev/null)" in
                x86_64) plat="darwin-x64" ;;
                arm64) plat="darwin-arm64" ;;
                *) return 0 ;;
            esac
            [ -f "$pkgdir/node_modules/node-addon-require-builtin-${plat}/index.js" ] || return 1
            return 0
            ;;
        *) return 0 ;;
    esac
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
    tagged="$(capture_base_for 30 npm view "$DSH_NPM_PACKAGE@$tag" version \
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
    before="$(dsh_current_version "$existing")"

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

    # 已装且已与目标版本一致：跳过重装（需求 5，避免把刚装好的 dsh 再拆一次）。
    # 但仅当安装本身是健康的（原生绑定在）才跳过——2026-12-29 实测：cron 用
    # node v18 把 dsh 0.4 装坏后，交互 shell 版本号一致便一直跳过重装，坏安装
    # 一直留着，直到 --list-models 才反复失败。
    # 仅对 local 模式；migrate 需要先装到 ~/.local，再处理旧的遮蔽副本。
    if [ -n "$before" ] && [ "$DRY_RUN" != 1 ] && [ "$mode" = local ]; then
        local before_ver target_ver
        before_ver="$(semver_of "$before")"
        target_ver="$(semver_of "$target")"
        if [ -z "$target_ver" ] && [ "$target" != "$DSH_VERSION" ]; then
            # target 是 dist-tag（latest），用 registry 查询结果比对
            target_ver="$(npm_latest_version "$DSH_NPM_PACKAGE" "$DSH_VERSION_TAG")"
        fi
        if [ -n "$before_ver" ] && [ -n "$target_ver" ] && [ "$(cmp_versions "$before_ver" "$target_ver")" = 0 ]; then
            if ! dsh_native_binding_ok "$LOCAL_PREFIX/lib/node_modules/$DSH_NPM_PACKAGE"; then
                log "==> dsh 已是 ${before_ver} 但缺少原生绑定，强制重装修复"
            else
                log "==> dsh 已是最新（${before_ver}），跳过重装"
                verify_tool_in_local dsh "$existing"
                warn_shadow_copies dsh
                return 0
            fi
        fi
    fi

    if [ "$DRY_RUN" = 1 ]; then
        if [ "$mode" = migrate ] && [ -n "$old_prefix" ]; then
            log "[dry-run] 将执行: npm uninstall -g $DSH_NPM_PACKAGE --prefix=$old_prefix"
        fi
        log "[dry-run] 将执行: npm install -g $DSH_NPM_PACKAGE@$target --prefix=$prefix --allow-scripts=$DSH_ALLOW_SCRIPTS"
        return 0
    fi

    # 安装前预检：当前 node 至少要能装上 dsh 的原生绑定平台包。
    # npm 对 engines 只 warn 不拦，在 node v18 + npm 9 下还会把装不上的
    # optionalDependencies（dsh 0.4 的原生绑定，声明 node >=20）静默丢掉——
    # 安装退出码 0，`dsh --version` 甚至退出码 0 但无输出（verify_npm_target
    # 只看非空 stdout，这里会漏判），直到 `--list-models` 才崩在 host preparation。
    # 所以 node < 20 直接拒绝安装，避免把坏安装写进 ~/.local。
    #
    # 注意不要用 dsh 自己的 engines.node（如 ^24.22.3）来拦：npm 只 warn，
    # 实测 node 24.14.1 一直能正常跑 dsh 0.4，卡它只会让人装不上。
    local dsh_node_cur=""
    if ! dsh_node_cur="$(node_satisfies_range ">=20")"; then
        failures=$((failures + 1))
        log "!! node ${dsh_node_cur:-未知} 低于 >=20，无法安装 dsh 0.4 的原生绑定，跳过本轮 dsh 安装"
        log "   npm 在这种 node 下会把 optionalDependencies（原生绑定）静默丢掉，"
        log "   装出来的 dsh 直到 --list-models 才会崩。请用 node >= 20 运行本脚本（如 nvm use 24）。"
        return 0
    fi

    if ! install_npm_target dsh "$DSH_NPM_PACKAGE" "$mode" "$old_prefix" "$existing" \
        dsh_install_version "$target" "$prefix" "$secs"; then
        failures=$((failures + 1))
        log "!! dsh $target 安装或校验失败；未尝试安装其它版本"
        return 0
    fi

    local after
    after="$(dsh_current_version)"
    log "==> dsh 版本: ${before:-(未安装)} -> ${after:-(未知)}（命令 $(command -v dsh 2>/dev/null || echo 未找到)）"

    verify_tool_in_local dsh "$existing"
    warn_shadow_copies dsh

    if ! dsh_native_binding_ok "$LOCAL_PREFIX/lib/node_modules/$DSH_NPM_PACKAGE"; then
        failures=$((failures + 1))
        log "!! dsh 安装缺少原生绑定（node-addon-require-builtin 平台包），--list-models 会崩"
        log "   多半是 npm 用的 node 版本过低（npm 把 optionalDependencies 静默丢了）；"
        log "   请用 node >= 20 重装 dsh：npm install -g $DSH_NPM_PACKAGE@latest --prefix=$prefix"
        return 0
    fi

    # 仅提示：dsh 装的是 latest，插件若还停留在旧 engines.dsh 由 runtime 段报错
    local pdir range=""
    pdir="$(runtime_dir 2>/dev/null || true)"
    if [ -n "$pdir" ] && [ -f "$pdir/package.json" ]; then
        range="$(plugin_dsh_range "$pdir" | head -n 1)"
    fi
    if [ -n "$range" ] && [ -n "$after" ] && [ "$(node "$(resolver_path 2>/dev/null)" sat "$after" "$range" 2>/dev/null)" != "yes" ]; then
        log "!! 提示: 已装的 dsh ${after} 超出当前插件声明范围 ${range}，runtime 段需要适配或升级插件"
    fi

    warn_engine_mismatch "$LOCAL_PREFIX/lib/node_modules/$DSH_NPM_PACKAGE"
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
        local override
        override="$(expand_home "$DSH_MULTICA_RUNTIME")"
        case "$override" in /*) printf '%s\n' "$override" ;; *) printf '%s/%s\n' "$PWD" "$override" ;; esac
        return 0
    fi

    local pkg="$HOME_DIR/.dsh/profiles/$MULTICA_PROFILE/package.json" dep=""
    if [ -f "$pkg" ]; then
        if command -v node >/dev/null 2>&1; then
            dep="$(capture_base node -e 'const p=JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); const d=p.dependencies?.["@multica-ai/dsh-runtime"]; if(typeof d==="string"&&d.startsWith("link:"))process.stdout.write(d.slice(5))' "$pkg" 2>/dev/null)" || dep=""
        fi
        if [ -z "$dep" ]; then
            dep="$(sed -n 's/.*"@multica-ai\/dsh-runtime"[[:space:]]*:[[:space:]]*"link:\([^"]*\)".*/\1/p' "$pkg" | head -n 1)"
        fi
        if [ -n "$dep" ]; then
            dep="$(expand_home "$dep")"
            case "$dep" in /*) printf '%s\n' "$dep" ;; *) printf '%s/%s\n' "$(dirname "$pkg")" "$dep" ;; esac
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
            log "!! pnpm 预热失败（corepack 下载失败或超时）"
            return 1
        fi
        return 0
    fi
    run_cmd 60 pnpm --version || { log "!! pnpm --version 失败"; return 1; }
}

# 读 pnpm store 路径：带超时并固定 corepack 的下载源。
capture_pnpm_store() {
    [ "$DRY_RUN" = 1 ] && return 0
    local out result rc=0
    out="$(mktemp "${TMPDIR:-/tmp}/awu-store.XXXXXX")" || return 1
    timed_exec 120 env COREPACK_ENABLE_DOWNLOAD_PROMPT=0 \
        COREPACK_NPM_REGISTRY="$NPM_REGISTRY" pnpm store path >"$out" 2>/dev/null || rc=$?
    result="$(<"$out")"
    rm -f "$out"
    [ "$rc" -eq 0 ] || return 1
    # stdout 必须只包含一个绝对路径，不能把警告、stderr 或失败当作路径。
    case "$result" in *$'\n'*) return 1 ;; /*) printf '%s\n' "$result" ;; *) return 1 ;; esac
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

    old_store="$(expand_home "$(yaml_value "$modules" storeDir)")"
    old_pm="$(yaml_value "$modules" packageManager)"
    # 在同一个 profile cwd 探测和修复，使用相同的 Corepack 项目配置。
    if [ -z "$old_store" ] || ! cur_store="$(cd "$dir" && capture_pnpm_store)"; then
        log "!! 无法可靠判定 profile 的 pnpm store，跳过自动重建"
        return 0
    fi
    case "$old_store" in /*) ;; *) old_store="$dir/$old_store" ;; esac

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
        log "!! profile 依赖重建失败，跳过本轮 dsh plugin add"
        return 1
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

    local has_deps=0 has_dist=0 stale=0 input build_t type_t
    [ -d "$dir/node_modules" ] && has_deps=1
    if [ -s "$dir/dist/index.js" ] && [ -s "$dir/dist/index.d.ts" ]; then
        has_dist=1
    fi
    if [ "$has_dist" = 1 ]; then
        build_t="$(file_mtime "$dir/dist/index.js")"
        type_t="$(file_mtime "$dir/dist/index.d.ts")"
        [ "$type_t" -ge "$build_t" ] || build_t="$type_t"
        [ "$(dir_newest "$dir/src")" -le "$build_t" ] || stale=1
        for input in package.json pnpm-lock.yaml pnpm-workspace.yaml .npmrc tsconfig.json tsconfig.build.json cordis.patch.yml; do
            if [ "$dir/$input" -nt "$dir/dist/index.js" ] || [ "$dir/$input" -nt "$dir/dist/index.d.ts" ]; then
                stale=1
                break
            fi
        done
    fi

    local deps_txt="无" dist_txt="无" stale_txt=""
    [ "$has_deps" = 1 ] && deps_txt="有"
    [ "$has_dist" = 1 ] && dist_txt="有"
    [ "$stale" = 1 ] && stale_txt="（源码或构建配置有更新）"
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
        ( cd "$dir" && ensure_pnpm_ready ) || { failures=$((failures + 1)); return 0; }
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
        if [ ! -s "$dir/dist/index.js" ] || [ ! -s "$dir/dist/index.d.ts" ]; then
            failures=$((failures + 1))
            log "!! pnpm check 后仍缺少 runtime 入口产物，跳过注册"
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
    if ! ensure_profile_store; then
        failures=$((failures + 1))
        return 0
    fi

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
        return 0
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
    log "   诊断: 全局 dsh=$(tool_version dsh) / 本地 dsh-agent=$local_agent" \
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
    tool_version "${1:-openclaw}" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?' | head -n 1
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
        "$LOCAL_BIN/openclaw" update --yes --json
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
    [ -n "$existing" ] && before="$(openclaw_version "$existing")"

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

    # 缺失或装在别处：先安装并验证本地目标，再处理原位置。
    if [ "$mode" != local ]; then
        if ! install_npm_target openclaw "$OPENCLAW_NPM_PACKAGE" "$mode" "$old_prefix" "$existing" \
            openclaw_npm_install "$secs" "$prefix"; then
            failures=$((failures + 1))
            log "!! openclaw 安装失败"
            return 0
        fi
    fi

    if [ ! -x "$LOCAL_BIN/openclaw" ]; then
        failures=$((failures + 1))
        log "!! openclaw 安装后不在 PATH 上"
        return 0
    fi

    # 自带 update：升级 CLI（并完成插件/gateway 收尾）
    if run_cmd 30 "$LOCAL_BIN/openclaw" update --help >/dev/null 2>&1; then
        if ! openclaw_self_update "$secs" "$prefix"; then
            log "!! openclaw update 失败，改用 npm 重装到 ${prefix}"
            if openclaw_npm_install "$secs" "$prefix"; then
                log "==> npm 已重装 openclaw，再试一次自带 update"
                if ! openclaw_self_update "$secs" "$prefix"; then
                    failures=$((failures + 1))
                    log "!! openclaw update 仍失败：CLI 可能是新版但后置检查未完成"
                fi
            else
                failures=$((failures + 1))
                log "!! openclaw 重装失败"
                return 0
            fi
        fi
    else
        log "==> 当前 openclaw 不支持 update 子命令，改用 npm 安装 latest"
        if openclaw_npm_install "$secs" "$prefix"; then
            if ! openclaw_self_update "$secs" "$prefix"; then
                failures=$((failures + 1))
                log "!! openclaw update 仍不可用，跳过 CLI 自带升级"
            fi
        else
            failures=$((failures + 1))
            log "!! openclaw 更新失败"
            return 0
        fi
    fi

    verify_npm_target openclaw || { failures=$((failures + 1)); return 0; }
    local after
    after="$(openclaw_version)"
    log "==> openclaw 版本: ${before:-(未安装)} -> ${after:-(未知)}（命令 $(command -v openclaw 2>/dev/null || echo 未找到)）"

    verify_tool_in_local openclaw "$existing"
    warn_shadow_copies openclaw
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
    tool_version "${1:-hermes}" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?' | head -n 1
}

# 官方安装器：缺失即装，也用于 update 失败后的回退/修复。
hermes_run_installer() {
    local secs="$1"
    # 必须开 pipefail：管道退出码默认取最后一个命令（bash），curl 失败时
    # 右侧 bash 读到空脚本仍退出 0，会把「下载失败」误记成安装成功。
    retry_net "$secs" "hermes install.sh" \
        env HERMES_HOME="$HERMES_HOME" \
        bash -c 'set -o pipefail; curl -fsSL -- "$1" | bash -s -- --non-interactive' bash "$HERMES_INSTALL_URL"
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
    existing="$(user_path_hit hermes 2>/dev/null || true)"
    [ -n "$existing" ] || existing="$(command -v hermes 2>/dev/null || true)"
    [ -n "$existing" ] && before="$(hermes_version "$existing")"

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
        if capture_base hermes update --help >/dev/null; then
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
    case "$PATH:" in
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
    warn_shadow_copies hermes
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
    tool_version "${1:-lark-cli}" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?' | head -n 1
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
        "$LOCAL_BIN/lark-cli" update --json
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
    [ -n "$existing" ] && before="$(lark_cli_version "$existing")"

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

    # 缺失或装在别处：先安装并验证本地目标，再处理原位置。
    if [ "$mode" != local ]; then
        if ! install_npm_target lark-cli "$LARK_CLI_NPM_PACKAGE" "$mode" "$old_prefix" "$existing" \
            lark_npm_install "$secs" "$prefix"; then
            failures=$((failures + 1))
            log "!! lark-cli 安装失败"
            return 0
        fi
    fi

    if [ ! -x "$LOCAL_BIN/lark-cli" ]; then
        failures=$((failures + 1))
        log "!! lark-cli 安装后不在 PATH 上"
        return 0
    fi

    # 自带 update：升级 CLI + 同步 managed Skills
    if run_cmd 30 "$LOCAL_BIN/lark-cli" update --help >/dev/null 2>&1; then
        if ! lark_cli_self_update "$secs" "$prefix"; then
            log "!! lark-cli update 失败，改用 npm 重装到 ${prefix}"
            if lark_npm_install "$secs" "$prefix"; then
                log "==> npm 已重装 lark-cli，再试一次自带 update 同步 skills"
                if ! lark_cli_self_update "$secs" "$prefix"; then
                    failures=$((failures + 1))
                    log "!! lark-cli update 仍失败：CLI 可能是新版但 skills 未同步"
                fi
            else
                failures=$((failures + 1))
                log "!! lark-cli 重装失败"
                return 0
            fi
        fi
    else
        log "==> 当前 lark-cli 不支持 update 子命令，改用 npm 安装 latest"
        if lark_npm_install "$secs" "$prefix"; then
            if ! lark_cli_self_update "$secs" "$prefix"; then
                failures=$((failures + 1))
                log "!! lark-cli update 仍不可用，跳过 skills 同步"
            fi
        else
            failures=$((failures + 1))
            log "!! lark-cli 更新失败"
            return 0
        fi
    fi

    verify_npm_target lark-cli || { failures=$((failures + 1)); return 0; }
    local after
    after="$(lark_cli_version)"
    log "==> lark-cli 版本: ${before:-(未安装)} -> ${after:-(未知)}（命令 $(command -v lark-cli 2>/dev/null || echo 未找到)）"

    verify_tool_in_local lark-cli "$existing"
    # 实测 /usr/local 那份 owner 为 nobody、自动卸载不了，只靠 verify_tool_in_local
    # （脚本内已把 ~/.local 前置）会误报成功——用户的 shell 仍命中旧版。
    warn_shadow_copies lark-cli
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
    capture_base multica update --help >/dev/null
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
        elif [ "$rc" -ne 124 ] && [ "$rc" -ne 137 ] && [ "$proxy_ok" = 1 ]; then
            # 超时（124）与 SIGKILL（137，疑似 OOM）都不换代理：重试只会再失败一次。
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
    # 开 pipefail，避免 curl 下载失败被管道右侧的 bash 退出码掩盖。
    retry_net 900 "multica install.sh" \
        env MULTICA_BIN_DIR="$MULTICA_BIN_DIR" \
        bash -c "set -o pipefail; curl -fsSL $MULTICA_INSTALL_SH | bash"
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
    status_out="$(capture_base_for 5 multica daemon status 2>&1)"
    status_rc=$?
    if [ "$status_rc" -eq 124 ]; then
        failures=$((failures + 1))
        log "!! 无法确定 daemon 状态（探测超时），不执行启动或重启"
        return 0
    fi
    if [ "$status_rc" -eq 137 ]; then
        failures=$((failures + 1))
        log "!! daemon status 探测被 SIGKILL 杀掉（疑似 OOM），不执行启动或重启；请检查 dmesg"
        return 0
    fi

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

    [ "$DRY_RUN" = 1 ] && return 0
    local attempts=0 agents_line want
    while [ "$attempts" -lt 4 ]; do
        [ "$attempts" -eq 0 ] || sleep 1
        status_out="$(capture_base_for 5 multica daemon status 2>&1)"
        status_rc=$?
        if daemon_running "$status_out" "$status_rc"; then
            break
        fi
        attempts=$((attempts + 1))
    done
    if [ "$attempts" -ge 4 ]; then
        failures=$((failures + 1))
        log "!! daemon 收尾后未通过健康检查（status=${status_rc}）：${status_out:-无输出}"
        return 0
    fi
    agents_line="$(printf '%s\n' "$status_out" | sed -n 's/^[[:space:]]*//; /^[Aa]gents:/p' | head -n 1)"
    log "    daemon 已运行；注册列表: ${agents_line:-（当前版本未输出 Agents 行）}"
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

preview_npm_tool() {
    local name="$1" spec="$2" workflow="${3:-}"
    decide_install_plan "$name"
    if [ "$PLAN_MODE" != local ] || [ -z "$workflow" ]; then
        log "[dry-run] $name ($PLAN_MODE): npm install -g $spec --registry=$NPM_REGISTRY --prefix=${PLAN_PREFIX}；校验 $LOCAL_BIN/$name --version"
        if [ "$PLAN_MODE" = migrate ]; then
            log "[dry-run] 校验通过后处理旧路径: $PLAN_EXISTING${PLAN_OLD_PREFIX:+（npm prefix: ${PLAN_OLD_PREFIX}）}"
        fi
    fi
    [ -z "$workflow" ] || log "[dry-run] ${workflow}；需要时用 npm 安装 $spec 到 $PLAN_PREFIX"
}

preview_updates() {
    local t
    for t in $NPM_AGENT_TOOLS; do
        tool_selected "$t" || continue
        case "$t" in
            reasonix) preview_npm_tool reasonix reasonix ;;
            codex) preview_npm_tool codex @openai/codex ;;
            claude) preview_npm_tool claude @anthropic-ai/claude-code ;;
            dsh) preview_npm_tool dsh "$DSH_NPM_PACKAGE@${DSH_VERSION:-$DSH_VERSION_TAG}" ;;
        esac
    done
    if stage_selected runtime; then
        log "[dry-run] runtime: 检查本地源码及依赖，按需 clone/安装/构建；注册 $MULTICA_PROFILE 并冒烟"
    fi
    if stage_selected openclaw; then
        preview_npm_tool openclaw "$OPENCLAW_NPM_PACKAGE@latest" "$LOCAL_BIN/openclaw update --yes --json"
    fi
    if stage_selected hermes; then
        log "[dry-run] hermes: 优先 hermes update --yes，缺失或失败时用官方安装器（HERMES_HOME=${HERMES_HOME}）"
    fi
    if stage_selected lark; then
        preview_npm_tool lark-cli "$LARK_CLI_NPM_PACKAGE@latest" "$LOCAL_BIN/lark-cli update --json"
    fi
    if stage_selected multica; then
        log "[dry-run] multica: 优先原地 update，缺失或失败时用官方安装器（落点 ${MULTICA_BIN_DIR}）"
    fi
    if stage_selected multica || command -v multica >/dev/null 2>&1; then
        log "[dry-run] 更新全部通过后，才检查并启动或重启 multica daemon"
    fi
    log "==> 预览完成；未运行安装、查询 registry 或写入文件"
}

main() (
    parse_args "$@"
    if [ "$SHOW_HELP" = 1 ]; then
        usage
        return 0
    fi
    if [ "$PARSE_ERROR" = 1 ]; then
        log "!! 参数无效，已中止（使用 --help 查看用法）"
        return 1
    fi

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
    if [ -z "$SELECTED_AGENTS$SELECTED_STAGES" ]; then
        log "==> 没有可更新的工具，跳过所有操作"
        return 0
    fi
    # 预览不进入 apply：不创建安装目录、日志或锁，也不运行第三方探针。
    if [ "$DRY_RUN" = 1 ]; then
        PATH="$LOCAL_BIN:$PATH" preview_updates
        return 0
    fi
    local lock="$LOG_DIR/weekly-update.lock"
    if ! mkdir -p "$LOG_DIR" || ! mkdir "$lock" 2>/dev/null; then
        log "!! 无法获取运行锁 ${lock}；如有其它更新正在执行，请等待它结束"
        return 1
    fi
    trap 'rmdir "$lock" 2>/dev/null || true' EXIT
    log_writes=1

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

    # 更新前可用内存预检：过低时跳过本轮（返回 2），避免升级过程被 OOM 杀掉。
    local mem_rc
    mem_rc="$(memory_precheck)"
    if [ "$mem_rc" = 2 ]; then
        failures=$((failures + 1))
        log "==> 本轮完成，可用内存不足，已跳过全部更新"
        return 1
    fi

    # corepack 托管的 pnpm 默认去 registry.npmjs.org 静默下载、且无日志无超时
    # （2026-12-24 实测在 pnpm store path 处卡了 6 分 34 秒）。这里统一改指向镜像，
    # 并关闭下载提示；后续所有 pnpm 调用都继承这两个变量。
    export COREPACK_ENABLE_DOWNLOAD_PROMPT=0
    export COREPACK_NPM_REGISTRY="$NPM_REGISTRY"

    local t prior dsh_failed=0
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
            dsh)
                prior="$failures"
                ensure_dsh
                if [ "$failures" -ne "$prior" ] || ! command -v npm >/dev/null 2>&1; then
                    dsh_failed=1
                fi
                ;;
        esac
    done

    if stage_selected runtime; then
        if [ "$dsh_failed" = 1 ]; then
            log "!! dsh 阶段失败，跳过依赖它的 runtime 阶段"
        else
            ensure_runtime
        fi
    fi
    stage_selected openclaw && ensure_openclaw
    stage_selected hermes && ensure_hermes
    stage_selected lark && ensure_lark
    stage_selected multica && ensure_multica

    # 所有 agent 更新完再统一重启一次 daemon（不再在每个阶段里各自 restart）
    if [ "$failures" -eq 0 ]; then
        restart_multica_daemon
    else
        log "!! 更新阶段失败，不启动或重启 daemon"
    fi

    if [ "$failures" -gt 0 ]; then
        log "==> 本轮完成，有 $failures 个步骤失败"
        return 1
    fi
    log "==> 本轮完成，全部成功"
    return 0
)

# 直接执行时运行 main；被 source 时只暴露函数（便于测试与复用）
if [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
    main "$@"
    exit $?
fi
