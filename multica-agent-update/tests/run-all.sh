#!/usr/bin/env bash
# 跑全部测试：解析器契约 + 静态检查 + 安装迁移与运行回归。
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
echo "########## 安装迁移回归测试 ##########"
node "$HERE/migration.test.mjs" || rc=1

echo
echo "########## 入口运行回归测试 ##########"
node "$HERE/operations.test.mjs" || rc=1

echo
echo "########## runtime / pnpm 回归测试 ##########"
node "$HERE/runtime.test.mjs" || rc=1

echo
echo "########## 进程超时回归测试 ##########"
node "$HERE/timeout.test.mjs" || rc=1

echo
echo "########## 优化行为回归测试 ##########"
node "$HERE/optimization.test.mjs" || rc=1

echo
if [ "$rc" -eq 0 ]; then
    echo "########## 全部通过 ##########"
else
    echo "########## 有失败项 ##########"
fi
exit "$rc"
