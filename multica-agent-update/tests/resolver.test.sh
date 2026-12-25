#!/usr/bin/env bash
# 版本解析器契约测试：验证 tools/dsh-version-resolver.cjs 的核心行为。
#
# 重点覆盖「为什么不能把插件范围直接交给 npm」这条教训：
# 同一范围 >=0.2.2-rc.1 <0.4.0，npm 只解析出 0.2.2-rc.x，而 DSH 判定 0.3.0-rc.1
# 是合格的。解析器必须按 DSH 语义（includePrerelease）筛选，否则永远升不上去。
#
# 用法: bash tests/resolver.test.sh
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
RP="$ROOT/tools/dsh-version-resolver.cjs"

pass=0
fail=0

ok()   { pass=$((pass + 1)); printf '  ok   %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf '  FAIL %s\n' "$1"; }
check_eq() { # <标签> <期望> <实际>
    if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（期望 $2，实得 $3）"; fi
}

TMPD="$(mktemp -d "${TMPDIR:-/tmp}/awu-test.XXXXXX")"
trap 'rm -rf "$TMPD"' EXIT

# 用真实 registry 数据的精简快照：覆盖 rc / alpha / 各 node 门槛
cat >"$TMPD/versions.json" <<'JSON'
["0.1.7-rc.2","0.2.0-rc.2","0.2.1-rc.5","0.2.2-rc.1","0.2.2-rc.5","0.2.3-alpha.1",
 "0.2.3-alpha.4","0.3.0-alpha.1","0.3.0-rc.1"]
JSON
cat >"$TMPD/engines.json" <<'JSON'
{"0.2.2-rc.1":{"node":">=24.9.0"},
 "0.2.2-rc.5":{"node":">=24.9.0"},
 "0.2.3-alpha.1":{"node":">=24.9.0"},
 "0.2.3-alpha.4":{"node":"^24.22.3 || >=26.13.1"},
 "0.3.0-alpha.1":{"node":"^24.22.3 || >=26.13.1"},
 "0.3.0-rc.1":{"node":"^24.22.3 || >=26.13.1"}}
JSON

pick() { # <node版本> <插件范围> <latest> [排除]
    node "$RP" pick "$TMPD/versions.json" "$TMPD/engines.json" "$1" "$2" "$3" "${4:-}" 2>/dev/null
}

echo "== 预发布语义（与 DSH 一致） =="
check_eq "0.3.0-rc.1 在插件双通道范围内" "yes" \
    "$(node "$RP" sat 0.3.0-rc.1 '>=0.2.2-rc.1 <0.4.0' 2>/dev/null)"
check_eq "0.4.0 超出上界" "no" \
    "$(node "$RP" sat 0.4.0 '>=0.2.2-rc.1 <0.4.0' 2>/dev/null)"
check_eq "0.1.7-rc.2 低于下界" "no" \
    "$(node "$RP" sat 0.1.7-rc.2 '>=0.2.2-rc.1 <0.4.0' 2>/dev/null)"

echo "== 版本选择：插件双通道 =="
check_eq "node 26.13.1 -> 0.3.0-rc.1" "PICK 0.3.0-rc.1" \
    "$(pick 26.13.1 '>=0.2.2-rc.1 <0.4.0' 0.3.0-rc.1)"
check_eq "node 24.22.3（0.3 门槛）-> 0.3.0-rc.1" "PICK 0.3.0-rc.1" \
    "$(pick 24.22.3 '>=0.2.2-rc.1 <0.4.0' 0.3.0-rc.1)"
# 关键回退：node 不够新时不能硬上 0.3，且不能掉进 alpha
check_eq "node 24.22.1 -> 0.2.2-rc.5（不选 alpha）" "PICK 0.2.2-rc.5" \
    "$(pick 24.22.1 '>=0.2.2-rc.1 <0.4.0' 0.3.0-rc.1)"
check_eq "node 22.0.0 -> NONE" "NONE" \
    "$(pick 22.0.0 '>=0.2.2-rc.1 <0.4.0' 0.3.0-rc.1)"

echo "== 版本选择：旧插件只认 0.2 =="
check_eq "旧插件 ^0.2.0-rc.1 -> 0.2.2-rc.5" "PICK 0.2.2-rc.5" \
    "$(pick 26.13.1 '^0.2.0-rc.1' 0.3.0-rc.1)"

echo "== 版本选择：无插件声明时跟随 latest =="
check_eq "无范围 -> 0.3.0-rc.1" "PICK 0.3.0-rc.1" \
    "$(pick 26.13.1 '' 0.3.0-rc.1)"

echo "== 回滚（排除已失败版本） =="
check_eq "排除 0.3.0-rc.1 -> 0.2.2-rc.5" "PICK 0.2.2-rc.5" \
    "$(pick 26.13.1 '>=0.2.2-rc.1 <0.4.0' 0.3.0-rc.1 '0.3.0-rc.1')"
check_eq "再排除 0.3 全部 -> 0.2.2-rc.5" "PICK 0.2.2-rc.5" \
    "$(pick 26.13.1 '>=0.2.2-rc.1 <0.4.0' 0.3.0-rc.1 '0.3.0-rc.1,0.3.0-alpha.1')"

echo "== 回滚只往低处走 =="
# 装 0.3.0-rc.1 失败时，0.3.0-rc.2 虽然更新、也在范围内，但它是未经验证的前瞻版本，
# 不能作为「回滚」目标。
cat >"$TMPD/v-next.json" <<'JSON'
["0.2.2-rc.5","0.3.0-rc.1","0.3.0-rc.2"]
JSON
cat >"$TMPD/e-next.json" <<'JSON'
{"0.2.2-rc.5":{"node":">=24.9.0"},
 "0.3.0-rc.1":{"node":"^24.22.3 || >=26.13.1"},
 "0.3.0-rc.2":{"node":"^24.22.3 || >=26.13.1"}}
JSON
check_eq "有更新的 0.3.0-rc.2 时不选它，回落到 0.2.2-rc.5" "PICK 0.2.2-rc.5" \
    "$(node "$RP" pick "$TMPD/v-next.json" "$TMPD/e-next.json" 26.13.1 '>=0.2.2-rc.1 <0.4.0' 0.3.0-rc.1 '0.3.0-rc.1' '0.3.0-rc.1' 2>/dev/null)"
check_eq "正常选版仍取 latest 标签 0.3.0-rc.1" "PICK 0.3.0-rc.1" \
    "$(node "$RP" pick "$TMPD/v-next.json" "$TMPD/e-next.json" 26.13.1 '>=0.2.2-rc.1 <0.4.0' 0.3.0-rc.1 '' '' 2>/dev/null)"

echo "== 插件范围提取 =="
cat >"$TMPD/engines-plugin.json" <<'JSON'
{"name":"@multica-ai/dsh-runtime","version":"0.3.0-rc.1",
 "engines":{"dsh":">=0.2.2-rc.1 <0.4.0"},
 "peerDependencies":{"@deepseek-ai/dsh-agent":">=0.2.2-rc.1 <0.4.0"}}
JSON
cat >"$TMPD/peer-plugin.json" <<'JSON'
{"name":"x","version":"0.1.0",
 "peerDependencies":{"@deepseek-ai/dsh-agent":"^0.2.0-rc.1","@deepseek-ai/cordis":"^4.0.0"}}
JSON
check_eq "engines.dsh 优先" ">=0.2.2-rc.1 <0.4.0" \
    "$(node "$RP" range "$TMPD/engines-plugin.json" 2>/dev/null)"
check_eq "无 engines 时取 dsh-* peer" "^0.2.0-rc.1" \
    "$(node "$RP" range "$TMPD/peer-plugin.json" 2>/dev/null)"

echo "== 内置兜底实现与 semver 结果一致 =="
if node -e "require('/opt/homebrew/lib/node_modules/npm/node_modules/semver')" 2>/dev/null; then
    fb="$(AWU_FORCE_FALLBACK=1 node "$RP" pick "$TMPD/versions.json" "$TMPD/engines.json" \
        26.13.1 '>=0.2.2-rc.1 <0.4.0' 0.3.0-rc.1 '' 2>/dev/null)"
    check_eq "fallback 也选 0.3.0-rc.1" "PICK 0.3.0-rc.1" "$fb"
else
    ok "跳过（本机无 npm semver 可对比）"
fi

echo "== cmp 版本比较（版本预检用） =="
check_eq "1.2.3 == 1.2.3" "0" "$(node "$RP" cmp 1.2.3 1.2.3 2>/dev/null)"
check_eq "0.3.0-rc.1 < 0.3.0-rc.2" "-1" "$(node "$RP" cmp 0.3.0-rc.1 0.3.0-rc.2 2>/dev/null)"
check_eq "0.3.0 > 0.2.9" "1" "$(node "$RP" cmp 0.3.0 0.2.9 2>/dev/null)"
check_eq "rc 版本与正式版比较（预发布更小）" "-1" "$(node "$RP" cmp 0.3.0-rc.4 0.3.0 2>/dev/null)"

printf '\n== 结果: %d 通过, %d 失败 ==\n' "$pass" "$fail"
[ "$fail" -eq 0 ] || exit 1
