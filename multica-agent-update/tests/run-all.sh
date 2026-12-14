#!/usr/bin/env bash
# 跑全部测试：解析器契约 + 三脚本静态检查。
#
# 用法: bash tests/run-all.sh
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
rc=0

echo "########## 解析器契约测试 ##########"
bash "$HERE/resolver.test.sh" || rc=1

echo
echo "########## 脚本静态检查 ##########"
bash "$HERE/scripts.test.sh" || rc=1

echo
if [ "$rc" -eq 0 ]; then
    echo "########## 全部通过 ##########"
else
    echo "########## 有失败项 ##########"
fi
exit "$rc"
