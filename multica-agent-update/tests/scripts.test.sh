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
node tools/embed-resolver.mjs >/dev/null 2>&1
if git diff --quiet -- agent-weekly-update.sh agent-weekly-update.mjs 2>/dev/null; then
    ok "内嵌区与 tools/dsh-version-resolver.cjs 同步"
else
    # 仓库不是 git 时退化：直接再跑一次生成，看是否有变化
    before="$(cksum agent-weekly-update.sh agent-weekly-update.mjs | awk '{print $1}' | tr '\n' ' ')"
    node tools/embed-resolver.mjs >/dev/null 2>&1
    after="$(cksum agent-weekly-update.sh agent-weekly-update.mjs | awk '{print $1}' | tr '\n' ' ')"
    if [ "$before" = "$after" ]; then
        ok "内嵌区与源文件同步（幂等）"
    else
        bad "内嵌区与 tools/dsh-version-resolver.cjs 不同步，请跑 node tools/embed-resolver.mjs"
    fi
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

printf '\n== 结果: %d 通过, %d 失败 ==\n' "$pass" "$fail"
[ "$fail" -eq 0 ] || exit 1
