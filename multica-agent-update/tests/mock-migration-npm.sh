#!/bin/sh
# Only exercises the fixture's global Codex paths; never invokes real npm.
set -eu
case "${1:-}" in
    -v|--version) echo 11.0.0; exit 0 ;;
    prefix) printf '%s\n' "$TEST_OLD_PREFIX"; exit 0 ;;
    install|uninstall) action=$1; shift ;;
    *) echo "unexpected npm command: $*" >&2; exit 2 ;;
esac
prefix= pkg= global=no
while [ "$#" -gt 0 ]; do
    case "$1" in
        --prefix=*) prefix=${1#*=} ;;
        --prefix) shift; prefix=$1 ;;
        -g|--global) global=yes ;;
        @openai/codex|@openai/codex@*) pkg=@openai/codex ;;
    esac
    shift
done
[ "$global:$pkg" = 'yes:@openai/codex' ] || exit 2
printf '%s\n' "$action" >>"$TEST_EVENTS"

if [ "$action" = uninstall ]; then
    [ "$prefix" = "$TEST_OLD_PREFIX" ] || exit 2
    rm -f "$TEST_OLD_PREFIX/bin/codex" "$TEST_OLD_PREFIX/lib/node_modules/@openai/codex/bin/codex.js"
    exit 0
fi
[ "$prefix" = "$HOME/.local" ] || exit 2
target="$prefix/bin/codex"
package="$prefix/lib/node_modules/@openai/codex"
# npm 可以覆盖自己管理的旧入口；只有别的东西（独立安装/悬空链接）占着才 EEXIST。
if [ -e "$target" ] || [ -L "$target" ]; then
    case "$(readlink "$target" 2>/dev/null || true)" in
        ../lib/node_modules/@openai/codex/*) rm -f "$target" ;;
        *)
            echo 'npm ERR! EEXIST (test fixture)' >&2
            exit 17
            ;;
    esac
fi
case "$TEST_INSTALL" in
    fail) echo 'npm ERR! EACCES (test fixture)' >&2; exit 13 ;;
    missing) exit 0 ;;  # npm can exit zero without creating a usable bin link.
    partial|broken|ok) ;;
    *) exit 2 ;;
esac
mkdir -p "$package/bin"
printf '%s\n' '{"name":"@openai/codex","version":"2.0.0","bin":{"codex":"bin/codex.js"}}' >"$package/package.json"
if [ "$TEST_INSTALL" = ok ]; then
    printf '%s\n' '#!/bin/sh' '[ "${1:-}" = --version ] || exit 2' \
        'printf "candidate-version\n" >>"$TEST_EVENTS"' 'echo "codex-cli 2.0.0"' >"$package/bin/codex.js"
else
    printf '%s\n' '#!/bin/sh' 'exit 126' >"$package/bin/codex.js"
fi
chmod +x "$package/bin/codex.js"
ln -s ../lib/node_modules/@openai/codex/bin/codex.js "$target"
if [ "$TEST_INSTALL" = partial ]; then
    printf '%s\n' 'partial-write' >>"$TEST_EVENTS"
    echo 'npm ERR! EACCES after writing bin link (test fixture)' >&2
    exit 13
fi
