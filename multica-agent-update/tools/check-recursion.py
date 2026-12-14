#!/usr/bin/env python3
"""扫描 bash 脚本里「函数体首行直接调用自身」的写法。

这个检查是有来由的：一次批量替换把 dsh_current_version 的函数体也替换成了
dsh_current_version，脚本语法仍然合法，但一调用就无限递归。
只在测试里检查太晚，所以单独做成可复用的检查器。

用法: python3 tools/check-recursion.py <file.sh> [...]
退出码: 0 无自递归, 1 发现自递归
"""
import re
import sys


def find_recursive(path: str) -> list[tuple[str, int]]:
    text = open(path, encoding="utf-8").read()
    hits = []
    for m in re.finditer(r"^(\w+)\(\) \{\n(.*?)^\}", text, re.S | re.M):
        name, body = m.group(1), m.group(2)
        if re.search(r"^\s*" + re.escape(name) + r"\b", body, re.M):
            line = text[: m.start()].count("\n") + 1
            hits.append((name, line))
    return hits


def main() -> int:
    failed = False
    for path in sys.argv[1:]:
        for name, line in find_recursive(path):
            print(f"{path}:{line}: 函数 {name} 的函数体调用了自身")
            failed = True
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
