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
