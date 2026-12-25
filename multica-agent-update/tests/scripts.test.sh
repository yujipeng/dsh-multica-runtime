#!/usr/bin/env bash
# 两个升级脚本的静态契约测试（linux/ 版已退役，移到 bak/linux-retired/）。
#
# 解析器的两份副本是机械生成的（tools/embed-resolver.mjs），本测试会核对它们与
# tools/dsh-version-resolver.cjs 一致，防止有人只改了其中一个。
#
# 用法: bash tests/scripts.test.sh
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
cd "$ROOT" || exit 1

pass=0
fail=0
ok()  { pass=$((pass + 1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  FAIL %s\n' "$1"; }

echo "== 语法检查 =="
f=agent-weekly-update.sh
if bash -n "$f" 2>/dev/null; then ok "$f 语法"; else bad "$f 语法"; fi
if node --check agent-weekly-update.mjs 2>/dev/null; then
    ok "agent-weekly-update.mjs 语法"
else
    bad "agent-weekly-update.mjs 语法"
fi

# bash 3.2（macOS 自带）的两个已知陷阱：这两类写法在本项目里必须为零。
echo "== bash 3.2 兼容性 =="
# 注意：macOS 的 BSD grep 2.6 不认 [[:ascii:]]（grep -cE 会报 invalid character class，
# 被 2>/dev/null 吞掉后 awk 得到 0，形成假通过）。改用 Python 逐行扫描，跳过注释。
adj="$(python3 - agent-weekly-update.sh <<'PY'
import re, sys
n = 0
for f in sys.argv[1:]:
    for line in open(f, encoding='utf-8'):
        if line.lstrip().startswith('#'):
            continue
        n += len(re.findall(r'\$[A-Za-z_][A-Za-z0-9_]*[^\x00-\x7f]', line))
print(n)
PY
)"
if [ "${adj:-0}" -eq 0 ]; then
    ok "\$VAR 未紧邻多字节字符（否则 \\\${VAR} 会被解析成变量名的一部分）"
else
    bad "\$VAR 紧邻中文的位置有 $adj 处，需改成 \${VAR}"
fi

selfref=0
for f in agent-weekly-update.sh; do
    n="$(python3 - "$f" <<'PY'
import re,sys
s=open(sys.argv[1]).read()
cnt=0
for line in s.split('\n'):
    m=re.match(r'\s*local\s+(.*)$', line)
    if not m: continue
    d=m.group(1)
    names=set(re.findall(r'(?:^|\s)([A-Za-z_][A-Za-z0-9_]*)=', d))
    refs=set(re.findall(r'\$\{?([A-Za-z_][A-Za-z0-9_]*)', d))
    if names & refs: cnt+=1
print(cnt)
PY
)"
    selfref=$((selfref + n))
done
if [ "$selfref" -eq 0 ]; then
    ok "无 local 同行自引用"
else
    bad "有 $selfref 处 local 同行自引用（bash 3.2 下会 unbound variable）"
fi

echo "== 无函数自递归 =="
if python3 tools/check-recursion.py agent-weekly-update.sh; then
    ok "无函数体自调用"
else
    bad "发现函数体自调用（语法合法但会无限递归）"
fi

echo "== 内嵌解析器与源文件一致 =="
check_embedded_resolver() (
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/awu-embed.XXXXXX")" || exit 1
    trap 'rm -rf "$tmp"' EXIT
    mkdir -p "$tmp/before" "$tmp/generated/tools" || exit 1
    cp agent-weekly-update.sh agent-weekly-update.mjs "$tmp/before/" || exit 1
    cp "$tmp/before/"* "$tmp/generated/" || exit 1
    cp tools/embed-resolver.mjs tools/dsh-version-resolver.cjs "$tmp/generated/tools/" || exit 1
    node "$tmp/generated/tools/embed-resolver.mjs" >/dev/null || exit 1
    cmp -s "$tmp/before/agent-weekly-update.sh" "$tmp/generated/agent-weekly-update.sh" &&
        cmp -s "$tmp/before/agent-weekly-update.mjs" "$tmp/generated/agent-weekly-update.mjs"
)
if check_embedded_resolver; then
    ok "内嵌区与 tools/dsh-version-resolver.cjs 同步"
else
    bad "内嵌区与 tools/dsh-version-resolver.cjs 不同步，请跑 node tools/embed-resolver.mjs"
fi

echo "== 关键能力存在 =="
check_has() { # <文件> <标记> <说明>
    if grep -q "$2" "$1" 2>/dev/null; then ok "$3"; else bad "$3"; fi
}
check_has agent-weekly-update.sh 'ensure_dsh' 'root: 有独立 ensure_dsh'
check_has agent-weekly-update.sh 'plugin_dsh_range' 'root: 读插件 engines.dsh'
check_has agent-weekly-update.sh 'allowBuilds' 'root: 放行 pnpm 构建脚本'
check_has agent-weekly-update.sh 'incompatible with dsh' 'root: 识别 DSH 拒装原因'
check_has agent-weekly-update.mjs 'ensureDsh' 'mjs: 有 ensureDsh'
check_has agent-weekly-update.mjs 'ensureRuntimeBuildAllowlist' 'mjs: 放行 pnpm 构建脚本'

echo "== 工具升级一律走 npm install，不再调用工具自带 update 子命令 =="
# 2026-12-14 起 reasonix / codex / claude / dsh 全部通过 npm install -g 升级。
# 用正则匹配「调用某工具的 update 子命令」（行首/管道/&&/||/; 之后是 codex|claude|... update），
# 已注释掉的旧说明不算；日志里出现 "codex update 失败" 这类文案也不是调用。
for f in agent-weekly-update.sh agent-weekly-update.mjs; do
    if grep -nE '(^|[;&|] |^[[:space:]]*timeout [0-9]+ )(codex|claude|reasonix|dsh|multica)[[:space:]]+update([[:space:]]|$)' "$f" >/dev/null 2>&1; then
        bad "$f 仍调用工具自带 update 子命令"
    else
        ok "$f 不再调用工具自带 update 子命令"
    fi
done
check_has agent-weekly-update.sh 'ensure_npm_tool codex @openai/codex' 'bash: codex 用 npm install -g'
check_has agent-weekly-update.sh 'ensure_npm_tool claude @anthropic-ai/claude-code' 'bash: claude 用 npm install -g'
check_has agent-weekly-update.sh 'ensure_npm_tool reasonix reasonix' 'bash: reasonix 用 npm install -g'
check_has agent-weekly-update.sh 'npm install -g "$DSH_NPM_PACKAGE@$ver"' 'bash: dsh 用 npm install -g'
check_has agent-weekly-update.mjs "'install', '-g'" 'mjs: 有 npm install -g'
echo "== 按 agent 选择升级 + 统一重启 daemon =="
# 需求：默认只更新 dsh，--agents/--all 可选其它 agent；更新完统一重启一次 daemon。
for pair in "agent-weekly-update.sh:bash" "agent-weekly-update.mjs:mjs"; do
    f="${pair%%:*}"
    label="${pair##*:}"
    check_has "$f" 'DEFAULT_AGENTS' "$label: 有默认 agent 定义"
    check_has "$f" 'agents' "$label: 支持 --agents 参数"
    # bash 写 DEFAULT_AGENTS="dsh"，mjs 写 DEFAULT_AGENTS = ['dsh']
    if grep -qE "^(const )?DEFAULT_AGENTS ?= ?(\"dsh\"|'dsh'|\[.dsh.\])" "$f" 2>/dev/null; then
        ok "$label: 默认 agent 是 dsh"
    else
        bad "$label: 默认 agent 不是 dsh"
    fi
    if grep -qE 'restart_multica_daemon|restartMulticaDaemon' "$f" 2>/dev/null; then
        ok "$label: 有统一 daemon 重启步骤"
    else
        bad "$label: 缺少统一 daemon 重启步骤"
    fi
done

# daemon restart 的「实际调用」必须只有一处（收尾统一），日志文案与注释不算
nb="$(grep -cE '^[[:space:]]*(if ! )?run_cmd 300 multica daemon restart' agent-weekly-update.sh 2>/dev/null)"
nb="${nb:-0}"
if [ "$nb" -eq 1 ]; then
    ok "bash: daemon restart 只在收尾调用一次"
else
    bad "bash: daemon restart 调用了 $nb 次（应只在收尾 1 次）"
fi
nm="$(grep -cE "run\('multica', \['daemon', 'restart'\]" agent-weekly-update.mjs 2>/dev/null)"
nm="${nm:-0}"
if [ "$nm" -eq 1 ]; then
    ok "mjs: daemon restart 只在收尾调用一次"
else
    bad "mjs: daemon restart 调用了 $nm 次（应只在收尾 1 次）"
fi
# 各 agent 安装函数里不能再自己 restart daemon
if grep -qE 'ensure_(npm_tool|dsh)\b' agent-weekly-update.sh && \
   sed -n '/^ensure_npm_tool()/,/^}/p;/^ensure_dsh()/,/^}/p' agent-weekly-update.sh | grep -q 'daemon restart'; then
    bad "bash: agent 安装函数内部仍在 restart daemon"
else
    ok "bash: agent 安装函数不再自行 restart daemon"
fi

# 选择逻辑必须真的被执行：main 里要调用解析函数
check_has agent-weekly-update.sh 'resolve_selection' 'bash: main 调用选择解析'
check_has agent-weekly-update.mjs 'resolveSelection()' 'mjs: main 调用选择解析'

echo "== 不再硬编码旧频道 =="
# 旧实现把 @latest / @next 写死在安装命令里，或把插件 caret 范围直接交给 npm。
# 这些写法是本轮要根治的问题，必须消失。
for f in agent-weekly-update.sh agent-weekly-update.mjs; do
    if grep -qE 'npm install -g "?\$?\{?DSH_RANGE' "$f" 2>/dev/null; then
        bad "$f 仍把插件范围直接交给 npm（永远装不到 0.3）"
    else
        ok "$f 未把插件范围直接交给 npm"
    fi
done

echo "== 2026-12-19：dsh 直接装 latest =="
# 用户要求 dsh 直接装最新版 latest，不再按插件 engines.dsh / node 版本挑旧版；
# 插件跟不上就改插件。旧的选版函数与回滚逻辑不应再出现在脚本里。
for pair in "agent-weekly-update.sh:bash" "agent-weekly-update.mjs:mjs"; do
    f="${pair%%:*}"
    label="${pair##*:}"
    if grep -qE "DSH_VERSION_TAG.*[=:].*['\"]?latest" "$f" 2>/dev/null; then
        ok "$label: dist-tag 默认 latest"
    else
        bad "$label: dist-tag 默认不是 latest"
    fi
    if grep -qE 'pick_dsh_version|pickDshVersion|fetch_packument|fetchPackument|dsh_node_requirement' "$f" 2>/dev/null; then
        bad "$label: 仍保留旧的按范围选版逻辑（应已删除）"
    else
        ok "$label: 已删除按插件范围选版本的逻辑"
    fi
done
check_has agent-weekly-update.sh 'DSH_NPM_PACKAGE@$target' 'bash: 安装命令使用目标 tag/版本'
check_has agent-weekly-update.mjs '`${DSH_PKG}@${version}`' 'mjs: 安装命令使用目标 tag/版本'

echo "== multica 升级不得依赖 root =="
# 2026-12-15：非 root 用户跑脚本时卡在 `[sudo] password for ...`。
# 根因是官方 install.sh 的 install_cli_binary 先试 /usr/local/bin，不可写就
# `sudo mv`。脚本必须显式传 MULTICA_BIN_DIR（用户可写目录），否则该分支必现。
for pair in "agent-weekly-update.sh:bash" "agent-weekly-update.mjs:mjs"; do
    f="${pair%%:*}"
    label="${pair##*:}"
    check_has "$f" 'MULTICA_BIN_DIR' "$label: 显式指定 multica 安装目录"
    # 必须在「安装器调用处」传参，而不只是定义了这个变量：只看定义会放过
    # 「定义了却没传」的回归（那正是 2026-12-15 的 bug）。
    # bash 走 `env MULTICA_BIN_DIR=...`，mjs 走子进程 env 合并
    # （简写 `{ ...env, MULTICA_BIN_DIR }` 也算）。
    if python3 - "$f" <<'PY'
import re, sys
src = open(sys.argv[1], encoding='utf-8').read()
# 截出安装器函数体：从函数头到第一个顶格的 }
m = re.search(r'^(?:run_multica_installer\(\)|async function runMulticaInstaller\()', src, re.M)
body = ''
if m:
    rest = src[m.end():]
    end = re.search(r'^}', rest, re.M)
    body = rest[:end.start()] if end else rest
# 只认两种真正的传参写法：
#   bash: env MULTICA_BIN_DIR=...
#   mjs : env: { ...env, MULTICA_BIN_DIR }（配置对象里带该键）
# 只剥掉整行注释（行内剥 `//` 会把 https:// 也吃掉，吞掉后面的代码行）；
# 再剥 ${VAR} 展开，避免可写性检查里的 ${MULTICA_BIN_DIR} 假阳性。
body = '\n'.join('' if re.match(r'\s*(#|//)', ln) else ln for ln in body.split('\n'))
body = re.sub(r'\$\{[A-Za-z_][A-Za-z0-9_]*\}', '', body)
passed = bool(re.search(r'env\s+MULTICA_BIN_DIR=', body)
              or re.search(r'env\s*:\s*\{[^}]*\bMULTICA_BIN_DIR\b', body))
sys.exit(0 if passed else 1)
PY
    then
        ok "$label: MULTICA_BIN_DIR 传给安装器"
    else
        bad "$label: MULTICA_BIN_DIR 未传给安装器（会退回 /usr/local/bin 并 sudo）"
    fi
    # 只判「真的执行 sudo」：注释里解释成因、以及打印给用户的 `sudo rm -f ...`
    # 提示都不算（后者是让人手工清旧文件，脚本自己不执行）。
    # 用输出而不是退出码：heredoc 里 print 的 0 会混进测试输出，也永远为成功。
    sudo_calls="$(python3 - "$f" <<'PY'
import re, sys
bad = 0
# 只认「sudo 处于命令位置」的写法，两类都算执行：
#   bash: sudo mv ... / cmd && sudo ... / $(sudo ...)
#   mjs : run('sudo', [...]) 这类把命令名写成字符串的调用
bash_exec = re.compile(r'(?:^|[;|&{(]|\bthen\b|\bdo\b|\$\(|`)\s*sudo\s+\S')
js_exec = re.compile(r"\b(?:run|spawn|spawnSync|execFile|exec)\s*\(\s*[\x27\x22]sudo[\x27\x22]")
for line in open(sys.argv[1], encoding='utf-8'):
    if line.lstrip().startswith('#') or line.lstrip().startswith('//'):
        continue
    if bash_exec.search(line) or js_exec.search(line):
        bad += 1
print(bad)
PY
    )"
    if [ "${sudo_calls:-0}" -eq 0 ]; then
        ok "$label: 脚本内不执行 sudo"
    else
        bad "$label: 脚本内执行了 sudo（无人值守场景会卡密码，命中 ${sudo_calls} 处）"
    fi
    # 旧 multica 装在 /usr/local/bin 时，必须把它改指向新二进制，否则跑的还是旧版
    if grep -qE 'takeover_cmd multica|takeoverCommand\(.multica' "$f" 2>/dev/null; then
        ok "$label: 升级后接管旧 multica 路径"
    else
        bad "$label: 未接管旧 multica 路径（PATH 可能仍命中旧版）"
    fi
    if grep -qE 'verify_multica_resolution|verifyMulticaResolution' "$f" 2>/dev/null; then
        ok "$label: 核对用户 PATH 命中的 multica"
    else
        bad "$label: 缺少用户 PATH 命中核对"
    fi
done

echo "== multica 优先原地 update，install.sh 仅作回退 =="
# 2026-12-15 用户要求：用 `multica update` 在原有 CLI 上升级，再 daemon restart。
# update 找 selfexec.Resolve + 同目录 rename，免 root 且不动 PATH；install.sh 只
# 在 update 不可用（老版本）或失败（目录不可写）时才该登场。
for pair in "agent-weekly-update.sh:bash" "agent-weekly-update.mjs:mjs"; do
    f="${pair%%:*}"
    label="${pair##*:}"
    check_has "$f" 'multica update' "$label: 调用 multica update"
    if grep -qE 'multica_update_supported|multicaUpdateSupported' "$f" 2>/dev/null; then
        ok "$label: 探测 update 子命令是否存在"
    else
        bad "$label: 未探测 update 支持（老版本会盲试失败）"
    fi
    # 优先级：update 必须在「受 update 支持探测保护的 if 分支」里调用，
    # 且该分支出现在 run_multica_installer 之前。
    # 只比出现位置不够：把条件改成 if(false)/if false 时，分支体里的调用字样
    # 仍在前，会被误判为「优先」（变异测试实测漏网）。
    if python3 - "$f" <<'PY'
import re, sys
src = open(sys.argv[1], encoding='utf-8').read()
m = re.search(r'^(?:ensure_multica\(\)|async function ensureMultica\(\))\s*\{?', src, re.M)
if not m:
    sys.exit(1)
rest = src[m.end():]
end = re.search(r'^}', rest, re.M)
body = rest[:end.start()] if end else rest
# 守卫条件：bash 用 multica_update_supported，mjs 用 await multicaUpdateSupported()
# bash 是 `if cond; then`，js 是 `if (cond) {`，两种都要认
guard = re.search(
    r'if\s*\(?\s*(?:await\s+)?(multica_update_supported|multicaUpdateSupported)\s*\(?\s*\)*\s*;?\s*(?:then|\{)',
    body)
if not guard:
    sys.exit(1)
# 守卫分支体内必须真的调用 update
inner = body[guard.end():]
inner_end = re.search(r'\n(?:    |  )\}', inner)
inner = inner[:inner_end.start()] if inner_end else inner
if not re.search(r'multica_cli_update|multicaCliUpdate', inner):
    sys.exit(1)
# 且该守卫要出现在安装器调用之前
i_guard = guard.start()
i_install = min([body.find(x) for x in ('run_multica_installer', 'runMulticaInstaller')
                 if body.find(x) >= 0] or [-1])
sys.exit(0 if (i_install >= 0 and i_guard < i_install) else 1)
PY
    then
        ok "$label: update 优先于 install.sh"
    else
        bad "$label: update 未排在 install.sh 之前"
    fi
done

# 安装位置、同路径冲突、迁移顺序和旧命令保留由 migration.test.mjs 通过两个入口验证。

echo "== 2026-12-24 排查回填：本地错误不重试代理 / 副本并存 / engines / corepack =="
# 这一轮排查的五个坑，每个都必须有对应实装，否则会悄悄退回去：
#   1 claude 原生安装占着目标 bin -> npm EEXIST 死锁，重试代理只会误导排查方向
#   2 lark-cli 两份并存、脚本自前置 PATH -> 日志报成功但用户跑的是旧版
#   3 dsh 要求 node ^24.22.3，npm 只 warn 不拦 -> 运行时崩且不记日志
#   4 pnpm 由 corepack 托管时首次调用静默下载 -> 曾在 store path 卡 6 分 34 秒
#   5 plugin add 传裸路径 -> pnpm 改写 link: 依赖条目，下一轮解析不到
for pair in "agent-weekly-update.sh:bash" "agent-weekly-update.mjs:mjs"; do
    f="${pair%%:*}"
    label="${pair##*:}"
    check_has "$f" 'net_failure_since\|isNetworkFailure' \
        "$label: 区分网络错误与本地错误"
    if grep -qE 'EEXIST' "$f" 2>/dev/null; then
        ok "$label: 注释/日志点明 EEXIST 这类本地问题"
    else
        bad "$label: 未说明 EEXIST 属于本地问题"
    fi
    check_has "$f" 'warn_shadow_copies\|warnShadowCopies' \
        "$label: 检测 PATH 上的并存副本"
    check_has "$f" 'warn_engine_mismatch\|warnEngineMismatch' \
        "$label: 核对 engines.node"
    check_has "$f" 'COREPACK_NPM_REGISTRY' \
        "$label: corepack 走镜像（避免回落 npmjs.org）"
    check_has "$f" 'corepack' \
        "$label: 识别 corepack shim"
    if grep -qE 'plugin_spec="link:\$dir"|pluginSpec = `link:\$\{dir\}`' "$f" 2>/dev/null; then
        ok "$label: plugin add 传 link: 前缀"
    else
        bad "$label: plugin add 仍传裸路径（pnpm 会改写 link: 条目）"
    fi
done

# 非网络错误必须提前 return，不能走进代理重试
if python3 - agent-weekly-update.sh agent-weekly-update.mjs <<'PY'
import re, sys
for path in sys.argv[1:]:
    src = open(path, encoding='utf-8').read()
    m = re.search(r'(?:^retry_net\(\)|^async function withProxyRetry\()', src, re.M)
    if not m:
        sys.exit(1)
    rest = src[m.end():]
    end = re.search(r'^}', rest, re.M)
    body = rest[:end.start()] if end else rest
    # 必须有「不是网络错误 -> 不重试」的守卫，且守卫里要 return
    guard = re.search(r'net_failure_since|isNetworkFailure', body)
    if not guard:
        sys.exit(1)
    seg = body[guard.end():]
    if not re.search(r'return', seg[:400]):
        sys.exit(1)
sys.exit(0)
PY
then
    ok "非网络错误不换代理重试"
else
    bad "retry_net/withProxyRetry 仍对本地错误换代理重试"
fi

echo "== lark-cli 阶段：缺失即装 + 当前用户更新 + 位于 multica 之前 =="
for pair in "agent-weekly-update.sh:bash" "agent-weekly-update.mjs:mjs"; do
    f="${pair%%:*}"
    label="${pair##*:}"
    if grep -qE 'ensure_lark\(\)|async function ensureLark\(' "$f" 2>/dev/null; then
        ok "$label: 有 lark-cli 更新函数"
    else
        bad "$label: 缺少 lark-cli 更新函数"
    fi
    # 自带 update（升级 CLI + 同步 managed Skills），不是只跑 npm install
    if grep -qE "lark-cli.*update.*--json|'lark-cli', \['update', '--json'\]" "$f" 2>/dev/null; then
        ok "$label: 调用 lark-cli update --json"
    else
        bad "$label: 未调用 lark-cli update --json"
    fi
    # 同一次 npm 安装必须放行 postinstall（否则原生二进制下载被 npm 11 拦掉）
    if grep -qE 'allow-scripts.*LARK_CLI_NPM_PACKAGE|allow-scripts=\$LARK_CLI_NPM_PACKAGE' "$f" 2>/dev/null; then
        ok "$label: 放行 @larksuite/cli 的 postinstall"
    else
        bad "$label: 安装 lark-cli 时未放行 postinstall"
    fi
    # 自带 update 内部用 npm 全局安装，必须显式指定用户前缀
    if grep -qE 'npm_config_prefix.*prefix|npm_config_prefix: plan.prefix' "$f" 2>/dev/null; then
        ok "$label: 更新 lark-cli 时指定 npm_config_prefix"
    else
        bad "$label: 更新 lark-cli 时未指定 npm_config_prefix（会装到全局 prefix 并校验失败）"
    fi
    # 阶段顺序：lark 必须在 multica 之前被调用
    if python3 - "$f" "$label" <<'PY'
import re, sys
src = open(sys.argv[1], encoding='utf-8').read()
m = re.search(r'^(?:main\(\)\s*\{|async function main\(\))', src, re.M)
body = src[m.end():] if m else src
lark_pos = body.find('selectedStage(\'lark\')') if 'selectedStage(' in body else body.find('stage_selected lark')
multi_pos = body.find('selectedStage(\'multica\')') if 'selectedStage(' in body else body.find('stage_selected multica')
sys.exit(0 if (lark_pos >= 0 and multi_pos >= 0 and lark_pos < multi_pos) else 1)
PY
    then
        ok "$label: lark-cli 阶段在 multica 之前"
    else
        bad "$label: lark-cli 阶段顺序不在 multica 之前"
    fi
    # 默认选择（不带参数）只包含 runtime，不包含 lark（2026-12-24 起）
    if [ "$label" = bash ]; then
        grep -qE 'SELECTED_STAGES="runtime"' "$f" && ok "$label: 默认不包含 lark 阶段" || bad "$label: 默认阶段不是仅 runtime"
    else
        grep -qE "new Set\(\['runtime'\]\)" "$f" && ok "$label: 默认不包含 lark 阶段" || bad "$label: 默认阶段不是仅 runtime"
    fi
    # --all 仍应包含 lark 阶段
    if [ "$label" = bash ]; then
        grep -qE 'stages="\$stages runtime lark multica"' "$f" && ok "$label: --all 包含 lark 阶段" || bad "$label: --all 未包含 lark 阶段"
    else
        grep -qE "stages.add\('lark'\)" "$f" && ok "$label: --all 包含 lark 阶段" || bad "$label: --all 未包含 lark 阶段"
    fi
done

echo "== openclaw / hermes 阶段：位于 lark-cli 之前 =="
for pair in "agent-weekly-update.sh:bash" "agent-weekly-update.mjs:mjs"; do
    f="${pair%%:*}"
    label="${pair##*:}"
    if grep -qE 'ensure_openclaw\(\)|async function ensureOpenclaw\(' "$f" 2>/dev/null; then
        ok "$label: 有 openclaw 更新函数"
    else
        bad "$label: 缺少 openclaw 更新函数"
    fi
    if grep -qE 'ensure_hermes\(\)|async function ensureHermes\(' "$f" 2>/dev/null; then
        ok "$label: 有 hermes 更新函数"
    else
        bad "$label: 缺少 hermes 更新函数"
    fi
    # openclaw：npm 安装必须放行 postinstall
    if grep -qE 'allow-scripts.*OPENCLAW_NPM_PACKAGE|allow-scripts=\$OPENCLAW_NPM_PACKAGE' "$f" 2>/dev/null; then
        ok "$label: 放行 openclaw 的 postinstall"
    else
        bad "$label: 安装 openclaw 时未放行 postinstall"
    fi
    # openclaw：优先自带 update
    if grep -qE "openclaw.*update.*--json|'openclaw', \['update', '--yes', '--json'\]" "$f" 2>/dev/null; then
        ok "$label: 调用 openclaw update"
    else
        bad "$label: 未调用 openclaw update"
    fi
    # hermes：自带 update + 官方安装器回退
    if grep -qE "hermes update --yes|'hermes', \['update', '--yes'\]" "$f" 2>/dev/null; then
        ok "$label: 调用 hermes update"
    else
        bad "$label: 未调用 hermes update"
    fi
    if grep -qE 'HERMES_INSTALL_URL|--non-interactive' "$f" 2>/dev/null; then
        ok "$label: 有 hermes 官方安装器（非交互）"
    else
        bad "$label: 缺少 hermes 官方安装器"
    fi
    # 阶段顺序：openclaw / hermes 必须在 lark 之前被调用
    if python3 - "$f" <<'PY'
import sys
src = open(sys.argv[1], encoding='utf-8').read()
marker = "function main(" if "function main(" in src else "main() {"
body = src[src.find(marker):] if marker in src else src
oc_pos = body.find("selectedStage('openclaw')") if "selectedStage('openclaw')" in body else body.find("stage_selected openclaw")
hm_pos = body.find("selectedStage('hermes')") if "selectedStage('hermes')" in body else body.find("stage_selected hermes")
lark_pos = body.find("selectedStage('lark')") if "selectedStage('lark')" in body else body.find("stage_selected lark")
sys.exit(0 if (0 <= oc_pos < lark_pos and 0 <= hm_pos < lark_pos) else 1)
PY
    then
        ok "$label: openclaw / hermes 阶段在 lark-cli 之前"
    else
        bad "$label: openclaw / hermes 阶段顺序不在 lark-cli 之前"
    fi
    # openclaw / hermes 已纳入 ALL_AGENTS（--all / --agents 均可选择），但不在默认选择里
    if grep -qE 'ALL_AGENTS="reasonix codex claude dsh openclaw hermes"|ALL_AGENTS = \[.reasonix., .codex., .claude., .dsh., .openclaw., .hermes.\]' "$f" 2>/dev/null; then
        ok "$label: openclaw / hermes 已纳入 --all 的 agent 列表"
    else
        bad "$label: openclaw / hermes 未纳入 --all 的 agent 列表"
    fi
done

echo "== 2026-12-24：默认只更新 dsh + runtime；--exists 只更新已安装的 agent =="
for pair in "agent-weekly-update.sh:bash" "agent-weekly-update.mjs:mjs"; do
    f="${pair%%:*}"
    label="${pair##*:}"
    # 默认（无参数）选择：dsh + runtime，不包含 lark/openclaw/hermes/multica
    if [ "$label" = bash ]; then
        grep -qE 'SELECTED_STAGES="runtime"' "$f" && ok "$label: 默认只含 dsh + runtime" || bad "$label: 默认不是仅 dsh + runtime"
    else
        grep -qE "new Set\(\['runtime'\]\)" "$f" && ok "$label: 默认只含 dsh + runtime" || bad "$label: 默认不是仅 dsh + runtime"
    fi
    # --all 包含全部 agent + runtime + lark + multica
    if [ "$label" = bash ]; then
        grep -qE 'ALL_AGENTS="reasonix codex claude dsh openclaw hermes"' "$f" && ok "$label: --all 覆盖全部 agent" || bad "$label: --all 未覆盖全部 agent"
        grep -qE 'stages="\$stages runtime lark multica"' "$f" && ok "$label: --all 带 runtime/lark/multica" || bad "$label: --all 缺 runtime/lark/multica"
    else
        grep -qE "ALL_AGENTS = \['reasonix', 'codex', 'claude', 'dsh', 'openclaw', 'hermes'\]" "$f" && ok "$label: --all 覆盖全部 agent" || bad "$label: --all 未覆盖全部 agent"
    fi
    # --exists 支持
    if grep -qE "EXISTS_ONLY|--exists" "$f" 2>/dev/null; then
        ok "$label: 支持 --exists"
    else
        bad "$label: 缺少 --exists"
    fi
done

# 参数边界和正常选择由 operations.test.mjs 在隔离环境中验证。

echo "== 安装器管道：curl 失败不能被管道右侧 bash 掩盖（pipefail） =="
for pair in "agent-weekly-update.sh:bash" "agent-weekly-update.mjs:mjs"; do
    f="${pair%%:*}"
    label="${pair##*:}"
    if grep -qE 'set -o pipefail; curl -fsSL .*\| bash' "$f"; then
        ok "$label: hermes/multica 安装器管道开启 pipefail"
    else
        bad "$label: 安装器管道未开 pipefail，curl 失败会被吞掉"
    fi
done

echo "== 网络错误特征：覆盖 DNS / TLS / 连接失败等真实报错 =="
for pair in "agent-weekly-update.sh:bash" "agent-weekly-update.mjs:mjs"; do
    f="${pair%%:*}"
    label="${pair##*:}"
if python3 - "$f" <<'PY'
import re, sys
src = open(sys.argv[1], encoding='utf-8').read()
# 找到真正的特征正则：含 ETIMEDOUT 的那一行，bash 是 '...'，mjs 是 /.../i
pieces = []
for line in src.splitlines():
    if 'ETIMEDOUT' not in line:
        continue
    m = re.search(r"'([^']*ETIMEDOUT[^']*)'", line)
    if m:
        pieces.append(m.group(1)); continue
    m = re.search(r"/([^\n]*ETIMEDOUT[^\n]*)/i", line)
    if m:
        pieces.append(m.group(1))
if not pieces:
    sys.exit(1)
pat = pieces[0]
samples = [
    "curl: (6) Could not resolve host: github.com",
    "curl: (7) Failed to connect to example.com port 443",
    "fatal: unable to access 'https://x/': Could not resolve host: x",
    "LibreSSL SSL_connect: SSL_ERROR_SYSCALL in connection to x:443",
    "Temporary failure in name resolution",
    "connect ETIMEDOUT 1.2.3.4:443",
]
bad = []
for s in samples:
    if not re.search(pat, s, re.I):
        bad.append(s)
sys.exit(1 if bad else 0)
PY
    then
        ok "$label: 网络错误特征匹配 DNS/TLS/连接失败"
    else
        bad "$label: 网络错误特征匹配漏掉常见 DNS/TLS/连接失败报错"
    fi
    # 本地错误仍不能被误判成网络问题
if python3 - "$f" <<'PY'
import re, sys
src = open(sys.argv[1], encoding='utf-8').read()
pieces = []
for line in src.splitlines():
    if 'ETIMEDOUT' not in line:
        continue
    m = re.search(r"'([^']*ETIMEDOUT[^']*)'", line)
    if m:
        pieces.append(m.group(1)); continue
    m = re.search(r"/([^\n]*ETIMEDOUT[^\n]*)/i", line)
    if m:
        pieces.append(m.group(1))
if not pieces:
    sys.exit(1)
pat = pieces[0]
for s in ["npm error code EEXIST", "npm error code EACCES", "npm error code EBADENGINE"]:
    if re.search(pat, s, re.I):
        sys.exit(1)
sys.exit(0)
PY
    then
        ok "$label: 本地错误（EEXIST/EACCES/EBADENGINE）不判成网络问题"
    else
        bad "$label: 本地错误被误判成网络问题"
    fi
done

echo "== 失败记账：openclaw / lark-cli 二次 update 失败必须计入 failures =="
if python3 - agent-weekly-update.sh agent-weekly-update.mjs <<'PY'
import sys
for path in sys.argv[1:]:
    src = open(path, encoding='utf-8').read()
    # 不允许再出现「update || log ...」这种把失败吞掉、不计 failures 的写法
    if 'openclaw_self_update "$secs" "$prefix" ||' in src:
        sys.exit(1)
    if 'lark_cli_self_update "$secs" "$prefix" ||' in src:
        sys.exit(1)
    if "if (upd.code !== 0) log('!! openclaw update" in src:
        sys.exit(1)
    if "if (upd.code !== 0) log('!! lark-cli update" in src:
        sys.exit(1)
sys.exit(0)
PY
then
    ok "二次 update 失败均计入 failures"
else
    bad "仍有二次 update 失败只打日志不记账"
fi

echo "== 代理默认值：bash 与 mjs 的 PROXY_SOCKS 一致（socks5） =="
if grep -qE 'PROXY_SOCKS="\$\{PROXY_SOCKS:-socks5://127\.0\.0\.1:7891\}"' agent-weekly-update.sh && \
   grep -qE "process\.env\.PROXY_SOCKS \|\| 'socks5://127\.0\.0\.1:7891'" agent-weekly-update.mjs; then
    ok "两脚本 PROXY_SOCKS 默认值一致为 socks5://127.0.0.1:7891"
else
    bad "PROXY_SOCKS 默认值不一致"
fi

echo "== 版本预检 / staging 清理 / 124-vs-137 / 内存预检 =="
for pair in "agent-weekly-update.sh:bash" "agent-weekly-update.mjs:mjs"; do
    f="${pair%%:*}"
    label="${pair##*:}"
    # 需求 1/5：已是最新则跳过安装（含 ensure_dsh 的 dsh 比较）
    check_has "$f" '已是最新' "$label: 已是最新则跳过安装"
    # 需求 3：清理 .name-* staging 残留
    if grep -qE 'cleanup_npm_staging|cleanupNpmStaging' "$f" 2>/dev/null; then
        ok "$label: 有 staging 残留清理函数"
    else
        bad "$label: 缺少 staging 残留清理函数"
    fi
    # 需求 4：区分 124 与 137
    check_has "$f" 'SIGKILL' "$label: 区分 124 超时与 137 SIGKILL"
    # 需求 6：内存预检
    if grep -qE 'memory_precheck|memoryPrecheck' "$f" 2>/dev/null; then
        ok "$label: 有内存预检"
    else
        bad "$label: 缺少内存预检"
    fi
done

printf '\n== 结果: %d 通过, %d 失败 ==\n' "$pass" "$fail"
[ "$fail" -eq 0 ] || exit 1
