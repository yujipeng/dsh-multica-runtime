# agent-weekly-update —— dsh 与 dsh-multica-runtime 的版本适配

本目录的升级脚本（`agent-weekly-update.sh` / `agent-weekly-update.mjs`）负责每天
自动升级本机 agent 工具链。2026-12 这一轮改造的核心，是让 **dsh CLI 的版本选择**
与 **本地插件 dsh-multica-runtime 的能力** 真正对齐。

> 原先的 `linux/agent-weekly-update.sh`（生产机 crontab 专用）已**退役**，整体移到
> `bak/linux-retired/`，不再维护、不参与测试与内嵌生成。所有机器统一使用最外层的
> `agent-weekly-update.sh`（Linux 上同样可用）。

## 升级方式：按工具使用 npm、原地更新或官方安装器

reasonix、codex、claude 和 dsh 由 npm 安装；其他工具按下表更新：

| 工具 | 升级命令 |
|---|---|
| reasonix | `npm install -g reasonix@latest` |
| codex | `npm install -g @openai/codex@latest` |
| claude | `npm install -g @anthropic-ai/claude-code@latest --allow-scripts=@anthropic-ai/claude-code` |
| dsh | `npm install -g @deepseek-ai/dsh@latest`（2026-12-19 起，不再按插件范围选版；见下节） |
| openclaw | `npm install -g openclaw@latest --allow-scripts=openclaw`（缺失/迁移时）+ `openclaw update --yes --json`（日常升级）；固定在 lark-cli 之前 |
| hermes | 官方安装器 `curl …/install.sh \| bash -s -- --non-interactive`（缺失/修复时）+ `hermes update --yes`（日常升级）；固定在 lark-cli 之前 |
| lark-cli | `npm install -g @larksuite/cli@latest`（缺失/迁移时）+ `lark-cli update --json`（日常升级与 skills 同步）；见下 |
| multica | **npm 上没有官方包**，仍走官方 `install.sh`（GitHub Releases 二进制）；见下 |

几点说明：

- **claude 的 postinstall**：该包的 postinstall（`node install.cjs`）负责把原生
  二进制拷进 `bin/claude.exe`。npm 11 会打印 install-scripts 警告，此时脚本仍会
  运行；但用 `--ignore-scripts` 跳过时 `claude --version` 会报
  `claude native binary not installed`（占位文件只有 1KB）。所以 claude 的安装
  建议显式带 `--allow-scripts=@anthropic-ai/claude-code`，把"放行"写清楚
  （实测装完 `claude --version` 输出 2.1.346）。
- **安装位置一律 ~/.local**（2026-12-15 变更，见下节）：不再迁就「原 npm 全局
  prefix 在哪就装哪」。多份并存时「谁在跑」由 PATH 顺序决定，而实测机器上
  `/opt/homebrew/bin` 排在 `~/.local/bin` 之前——装进 `~/.local` 的新版根本不会被
  命中，日志显示升级成功、用户跑的还是旧二进制。
- **保留旧独立安装的版本目录**：脚本不再自动删除
  `~/.codex/packages/standalone/releases` 或 `~/.local/share/claude/versions`。
  `codex-code-mode-host` 等附属命令可能仍引用它们，不应只凭 `codex` 或 `claude`
  已切换到 npm 就删除整个目录。
- **multica 是 Go 二进制，没有官方 npm 包**：npm 上的 `multica` 包已于
  2026-06-09 撤销发布，其余 `@multica-ai/*` 也都不存在。官方渠道是
  `scripts/install.sh`（下载 GitHub Releases 的 `multica-cli-*` 包）或 brew。
  multica 的升级顺序是**先用它自带的 `multica update` 原地升级**，不可用或失败
  时再回退官方 `install.sh`（此时传 `MULTICA_BIN_DIR=$HOME/.local/bin`，
  免 root、用户可写）。详见下节。

### agent 一律装到 ~/.local（2026-12-15 变更）

**要求**：`reasonix` / `codex` / `claude` / `dsh` 必须全部安装在当前用户目录下的
`~/.local`。原来装在别处的，**先装、再用目标命令的绝对路径验证 `--version`，最后处理旧位置**。

**为什么改**：多份安装并存时，「哪份真的在跑」由 PATH 顺序决定。实测机器上
`/opt/homebrew/bin` 排在 `~/.local/bin` 之前，于是 npm 把新版装进 `~/.local` 后
`command -v` 仍命中 `/opt/homebrew` 里的旧版——脚本日志写「升级成功」，用户跑的
却是旧二进制。所以「装到哪」必须唯一，旧位置必须真的清掉。

**三种情形**（`decide_install_plan`）：

| 情形 | 判定 | 动作 |
|---|---|---|
| `fresh` | 没装过 | 直接装到 `~/.local` |
| `local` | 已在 `~/.local` 内 | 原地升级（唯一允许 in-place 的情形） |
| `migrate` | 装在别的 npm prefix 或由非 npm 安装器管理 | 新版安装且目标 `--version` 通过后，才卸载旧 npm 实例或接管可写的旧命令路径 |

几个实现要点：

- **旧前缀的识别不看 `npm prefix -g`**：它只报告「当前」全局前缀，而包可能是用
  `--prefix` 装进另一个前缀的（比如 Homebrew 的 `/opt/homebrew`）。改为从真实
  路径里切出 `.../lib/node_modules/...` 之前的部分。
- **旧前缀多半写不了**：`/opt/homebrew` 由 Homebrew 拥有，普通用户无权限。这时
  不硬来、也绝不自动提权，只提示手工执行
  `sudo npm uninstall -g <pkg> --prefix=<旧>`，安装继续进行。
- **同路径冲突**：如果独立安装已经占用 `~/.local/bin/<name>`，会先暂存旧入口；安装或
  验证失败时恢复它，即使安装器留下了部分文件或悬空链接。不能安全清理的半成品目录只会隔离，
  不做递归删除。已由 npm 管理的 `local` 原地安装仍由 npm 修改包内容，不是整包回滚事务。
- **路径比较必须两侧规范化**：`resolve_path` 用 `pwd -P` 解析过实路径
  （macOS 上 `/tmp` → `/private/tmp`），而 `LOCAL_PREFIX` 来自 `$HOME` 未经解析。
  只做字符串前缀匹配时两侧形式不同会误判——实测把「已装在 `~/.local`」误判成
  `migrate`，进而**去卸载自己**。
- **装完校验落点**：确认 PATH 命中的确实是 `~/.local/bin/<name>`。不成立就计入
  failures，而不是只打一行日志——否则「装在 A、跑的是 B」会被静默忽略。
- **用户 PATH 先命中别处时的计划判定（2026-12-29 修复）**：`decide_install_plan`
  改用进入脚本时的 `ORIGINAL_PATH` 判定「当前安装」（`user_path_hit`），而不是
  `command -v`——脚本已把 `~/.local/bin` 前置，`command -v` 永远命中 `~/.local`
  那份。否则当 `~/.local` 已是最新、但用户 PATH 先命中 `/opt/homebrew/bin/dsh`
  这类旧副本时，会被误判为 `local` + 「已是最新」而跳过安装，随后
  `warn_shadow_copies` 记失败，旧副本永远清不掉。现在这种情形按 `migrate`
  处理：装到 `~/.local`、验证后卸载旧 npm 前缀（不可写则提示手工处理）。
  「已是最新就跳过」也只在 `local` 模式生效；`before` 版本号读的是用户实际
  命中的那份二进制。

### multica 升级：优先 `multica update`，install.sh 仅作回退（2026-12-15）

`multica update` 比官方 install.sh 更适合无人值守升级，因为它就地替换：

- 用 `selfexec.Resolve` + `EvalSymlinks` 取「当前真正在跑的二进制」，在**同一
  目录**建临时文件再 rename 覆盖（`server/internal/cli/update.go`）。全程不写
  `/usr/local/bin`，因此非 root 用户永不触发 sudo。
- 原地替换：安装位置与 PATH 都不变，不需要接管旧路径，也不会留下两份副本。
- 自带 SHA-256 校验；检测到 brew 安装会自动改走 `brew upgrade`。

唯一前提是**二进制所在目录可写**。当年用 sudo 装进 `/usr/local/bin` 的那种会在
`CreateTemp` 处报 `permission denied`（实测 exit 1，非交互、不卡密码），脚本据此
识别并回退到 install.sh + `MULTICA_BIN_DIR`。

老版本没有 `update` 子命令，所以先跑 `multica update --help` 探测，避免盲试浪费
一次网络。升级完成后由收尾阶段统一执行一次 `multica daemon restart`。

### 非 root 用户会卡在 sudo 密码提示（2026-12-15 修复）

**症状**：普通用户（尤其 cron 无人值守）跑脚本，升级 multica CLI 时停在

```
==> Multica CLI 0.15.0 installed, latest is v0.15.1 — upgrading...
[sudo] password for tcxy:
```

**根因**：官方 `install.sh` 的 `install_cli_binary` 把二进制落点定成
`${MULTICA_BIN_DIR:-/usr/local/bin}`，不可写且系统有 sudo 时直接执行
`sudo mv`。这条 sudo 分支在提示词里等密码，无终端时一直挂着。

**修复**：常规路径已改走 `multica update`（见上节），根本不经过 install.sh；
回退路径也显式传 `MULTICA_BIN_DIR`（默认 `$HOME/.local/bin`），安装器因此总是走
「直接 mv 到用户目录」这一支，永不碰 sudo。回退路径另有三处配套：

1. **目录预检**：调用前 `mkdir -p` 并检查可写；不可写就报错跳过，而不是让它
   掉进 sudo 分支。
2. **预先并进 PATH**：安装器结尾用 `command -v multica` 自检，目录不在 PATH
   时会以 exit 1 收尾（`installed but not found on PATH`），明明装好却记一次
   失败。所以先把 `MULTICA_BIN_DIR` 前置到 PATH。
3. **接管旧二进制**：旧版本可能还在 `/usr/local/bin`（当年用 sudo 装的）。
   装完把旧路径改指向新二进制；目录不可写时只提示，并核对**用户原始 PATH**
   命中哪一个，必要时打印 `sudo rm -f <旧文件>` 让人手工清理。

> 只判断「脚本自己当前的 PATH」没有意义：脚本会把新目录前置，事后看永远正确，
> 而用户的交互 shell 仍可能命中旧版。所以核对用的是脚本启动时记下的原 PATH。

## 历史问题：为什么旧脚本会失败（已由「固定装 latest」取代）

> 2026-12-19 起：dsh 直接装 npm 的 `latest`。下面这些「按插件范围选版」的坑
> 仍留在解析器里（只用于插件兼容性自检），但已不再参与 dsh 升级选版。
> 插件跟不上的时候改插件（`engines.dsh`、peers、devDependencies 与代码），
> 而不是让脚本停在旧版本上。

插件从 0.2.2 起改为「一个 build 同时支持 dsh 0.2.2、0.3 与 0.4 三条通道」，其
`engines.dsh` 为：

```
>=0.2.2-rc.1 <0.5.0
```

这一条范围里有两个必须绕开的坑：

1. **npm 与 DSH 对预发布版的解读不同。**
   DSH 判定插件兼容性时用 `semver.satisfies(range, { includePrerelease: true })`，
   所以 `0.3.0-rc.1` 是合格的；但 npm 解析同一个范围时会排除预发布版，只命中
   `0.2.2-rc.x`。旧脚本把插件 peer 范围直接交给 `npm install -g`，结果永远升不到
   0.3，机器被静默钉死在 0.2。
2. **不同 dsh 版本对 node 的要求不同。**
   `0.3.0-rc.1` 要求 node `^24.22.3 || >=26.13.1`，而 `0.2.2-rc.5` 只要 `>=24.9.0`。
   node 不够新的机器不能硬上 0.3，否则 `EBADENGINE` 或运行时崩溃。

另一个在真机验证中暴露的阻塞点：**pnpm 10+ 默认不跑依赖的构建脚本**。插件依赖树里
的 `koffi` 需要构建，干净环境下 `pnpm install --no-lockfile` 会以
`ERR_PNPM_IGNORED_BUILDS` 退出（pnpm 11 实测退出码 1）。插件的
`pnpm-workspace.yaml` 被 `.gitignore` 忽略且从未提交，所以这个问题在每台新机器上都会复现。

## 现在怎么选版本

dsh 固定安装 **npm `latest`**（2026-12-19 起）：

1. 默认 `npm install -g @deepseek-ai/dsh@latest`，用 npmmirror registry、装到 `~/.local`；
2. 不再按插件 `engines.dsh` 筛版本，也不再按本机 node 版本降级到 0.2；
3. 安装失败不会自动选一个更低的 npm 版本重装。跨前缀迁移会保留旧安装；同路径独立入口失败时会恢复。
   安装阶段失败后跳过本轮 runtime；安装成功后由 `pnpm check` / `dsh plugin add` /
   `--list-models` 冒烟检查插件是否可用；
4. 两个应急开关仍在：`DSH_VERSION=0.3.0-rc.4`（钉死确切版本）、
   `DSH_VERSION_TAG=next`（跟随其它 dist-tag；默认即 latest）；
5. 插件若与 latest 不兼容，脚本会在 dsh 阶段只打印提示，不会提前跳过注册——
   让 `dsh plugin add` / 冒烟给出真实结果。

2026-12-19 本机实测：latest 为 `0.3.0-rc.4`（要求 node `^24.22.3 || >=26.13.1`），
插件已随之把 devDependencies 升到 `0.3.0-rc.4`、插件版本号 bump 到 `0.3.0-rc.4`，
`pnpm check` 51 项测试全部通过。2026-12-29 复测：latest 为 `0.4.0-rc.1`
（node 要求不变），插件升到 `0.4.0-rc.1`（Cordis `~4.3.0`、loader `~1.3.0`，
peer/engines 上界放宽到 `<0.5.0` / Cordis `<4.4.0` / loader `<1.4.0`），
`pnpm check` 51 项通过；在真实 DSH 0.4.0-rc.1 与仍保留的 0.3.0-rc.5 launcher 下
`--probe`、`--list-models` 与 `--stdio` 冒烟均正常（`--stdio` 走到模型调用前报
MISSING_CREDENTIAL 属预期，本机未配 key）。

## openclaw / hermes 阶段（2026-12-24 新增，固定在 lark-cli 之前）

需求：把 `openclaw` 与 `hermes` 也纳入自动升级，且两者都必须在 **`lark-cli` 更新之前**
完成。阶段顺序为 `… -> runtime -> openclaw -> hermes -> lark-cli -> multica`；
`openclaw` / `hermes` 视为 agent 名：`--all` 会安装/更新它们，`--exists` 只在
本机已经装了对应命令时才更新；`--agents openclaw,hermes` 可单独指定。

- **openclaw**：官方 npm 包 `openclaw`，装到当前用户 `~/.local`（可执行文件
  `~/.local/bin/openclaw`）。
  - 缺失/迁移：`npm install -g openclaw@latest --prefix=~/.local
    --allow-scripts=openclaw`；postinstall 需要放行（npm 11.16+/12 默认拦截）。
    本地新入口验证通过后才处理旧位置；非 npm 管理的可写旧命令用接管方式改指向新装 bin。
  - 日常升级：优先 `npm_config_prefix=~/.local npm_config_registry=… openclaw
    update --yes --json`（自带安装类型检测、校验与 gateway 收尾）；失败时用
    `npm install -g openclaw@latest` 重装再试一次。旧版没有 `update` 时先 npm
    安装 latest。
- **hermes**：官方分发是源码安装器，不是 npm 包（npm 上的 `hermes-agent`
  只是社区桥接包）。默认 `HERMES_HOME=~/.hermes`（Windows 为
  `%LOCALAPPDATA%\hermes`），源码检出 `~/.hermes/hermes-agent`，启动器发布到
  `~/.local/bin/hermes`。
  - 缺失/修复：`curl -fsSL https://hermesagent.com/install.sh | bash -s --
    --non-interactive`（Windows 用 `install.ps1` 的 `-NonInteractive`）。
  - 日常升级：优先 `hermes update --yes`（stable 通道，可回退）；不支持
    `update` 或执行失败时重跑官方安装器修复。升级后如启动器落在别处，接管到
    `~/.local/bin/hermes`。
- **可用环境变量**：`OPENCLAW_NPM_PACKAGE`（默认 `openclaw`）、`HERMES_HOME`
  （默认 `~/.hermes`）、`HERMES_INSTALL_URL` / `HERMES_INSTALL_PS1_URL`
  （默认 `https://hermesagent.com/install.sh` / `install.ps1`）。

## lark-cli 阶段（2026-12-19 新增，固定在 multica 之前）

需求：`lark-cli` 缺失时主动安装；已装时能在**当前用户**下更新；整体放在
`multica update` 之前执行。

- **阶段位置**：`… -> runtime -> openclaw -> hermes -> lark-cli -> multica -> daemon restart`。
  `--all` 包含 openclaw / hermes / lark 阶段，`--agents openclaw,hermes` 只跑对应阶段；
  默认（不带参数）只有 `dsh + runtime`，不包含 lark / openclaw / hermes；也可用
  `--agents lark` / `--only lark` 只做 lark-cli，`lark-cli` 是 `lark` 的别名。
- **当前用户安装**：装到 `~/.local`（`npm --prefix ~/.local`），与其他 agent
  一致：不在 `~/.local` 的旧安装（如 Homebrew 下的 npm 包）在新入口验证通过后才卸载；
  旧位置不可写时只提示手工处理，脚本内不执行 sudo。
- **缺失即装**：`lark-cli` 不存在时直接 `npm install -g @larksuite/cli@latest
  --prefix=~/.local --allow-scripts=@larksuite/cli`。
  必须放行 postinstall：该包用它下载原生二进制（实测 npm 11 默认拦截）。
- **更新方式**：优先用自带的 `lark-cli update --json`（升级 CLI + 同步 managed
  Skills，如 `~/.agents/skills`）；它内部执行 `npm install -g @larksuite/cli@<最新>`。
  因此必须同时满足两件事：
  1. 传入 `npm_config_prefix=~/.local`（否则 npm 会装到全局 prefix，校验的仍是旧
     二进制，报 `update_error: new binary verification failed`）；
  2. PATH 最先命中 `~/.local/bin/lark-cli`（脚本内已把 `~/.local/bin` 真正前置）。
- **失败回退**：`lark-cli update` 失败时用 `npm install -g @larksuite/cli@latest`
  重装到 `~/.local`，再跑一次自带 update 同步 skills；旧版没有 `update` 子命令时
  先 npm 装 latest 再试。
- **可用环境变量**：`LARK_CLI_NPM_PACKAGE`（默认 `@larksuite/cli`）。

## 文件结构

```
agent-weekly-update.sh          Bash 版（macOS / Linux）
agent-weekly-update.mjs         Node 版（含 Windows）
tools/dsh-version-resolver.cjs  版本解析器（唯一源文件）
tools/embed-resolver.mjs        把解析器内嵌进两个脚本
bak/linux-retired/              已退役的 Linux 专用脚本（仅存档，不参与构建/测试）
tests/resolver.test.sh          解析器契约测试
tests/scripts.test.sh           双入口静态检查；在临时副本中验证内嵌代码
tests/{migration,operations,runtime,timeout,optimization}.test.mjs  隔离行为测试
tests/run-all.sh                一键跑全部
```

解析器是**唯一源文件**，两个脚本里的副本由 `node tools/embed-resolver.mjs` 机械生成，
测试会校验它们同步。之所以内嵌：脚本常被拷到 `~/.local/bin` 后由 crontab 单独拉起，
旁边不会有 `tools/` 目录。

解析器优先借用 npm 自带的 `semver`，借不到时用内置实现；两者在 2500+ 组真实
版本/范围上做过差分，结果一致。

## 使用

```bash
# 全部验证
bash tests/run-all.sh

# 默认只更新 dsh + runtime（会自动重建/注册本地插件），之后重启 multica
bash agent-weekly-update.sh

# 更新全部（reasonix / codex / claude / dsh / openclaw / hermes + 插件 + lark-cli + multica CLI）
bash agent-weekly-update.sh --all

# 只更新指定 agent（逗号分隔）
bash agent-weekly-update.sh --agents codex,claude

# 只更新指定 openclaw / hermes
bash agent-weekly-update.sh --agents openclaw,hermes

# 检查本机已安装的 agent，只更新其中存在的那些
bash agent-weekly-update.sh --exists

# 预览安装标签、目标位置和步骤（不联网查询 tag，也不写日志或创建安装目录）
bash agent-weekly-update.sh --dry-run

# 强制重建插件并重新注册
bash agent-weekly-update.sh --only runtime --force-rebuild

# 只更新 lark-cli（缺失即装、更新 CLI 与 managed Skills）
bash agent-weekly-update.sh --only lark

# 钉死版本（应急）
DSH_VERSION=0.3.0-rc.4 bash agent-weekly-update.sh --only dsh
```

### 选择要更新的 agent

| 用法 | 效果 |
|---|---|
| `agent-weekly-update.sh`（不带参数） | **默认只更新 dsh + runtime**，之后重启 multica |
| `--agents dsh` | 同上，显式写法 |
| `--agents all` / `--all` | reasonix + codex + claude + dsh + 插件 + openclaw + hermes + lark-cli + multica CLI |
| `--agents codex,claude` | 只更新这两个；不重建插件 |
| `--agents openclaw` / `--only openclaw` | 只更新 openclaw（缺失即装） |
| `--agents hermes` / `--only hermes` | 只更新 hermes（缺失即装 / 官方安装器修复） |
| `--agents openclaw,hermes` | 只更新 openclaw 和 hermes |
| `--exists` | 只选择已安装的 agent；一个都没有时不更新、不重启 |
| `--agents lark` / `--only lark-cli` | 只更新 lark-cli（缺失即装） |
| `--agents multica` | 只升级 multica CLI |
| `--only ...` | 旧参数名，语义与 `--agents` 相同（保留兼容） |

运行约定：

- **选了 dsh 就自动带 runtime 阶段**。需要时按源码、依赖和构建配置重建，并验证 `dist/index.js`
  与 `dist/index.d.ts`。已有工作树不会被自动 `git pull`，请先更新源码，再运行升级脚本。
- **profile 的 pnpm store 检查是只读探测**：只有在 profile 目录内得到成功且有效的绝对路径、并确认
  与既有 store 不同，才重建 profile 的依赖；重建失败后本轮不注册插件。
- **默认（不带参数）只有 `dsh + runtime`**：不再包含 openclaw / hermes / lark；
  `--all` 才包含全部 agent 和 lark-cli / multica CLI。
- **预览不运行第三方探针、不写文件**。未知 agent 名或只含分隔符的列表直接报错（退出码 1）。
- **实际更新互斥**：两入口共享 `~/.local/state/weekly-update.lock`。锁存在时，不安装、不抢锁。
  异常中断导致锁残留时，先确认脚本及其安装子进程都已停止，再手动移除此空锁目录。
  超时不会触发可能重叠写入的代理重试。

### 统一 daemon restart

有更新任务且所选阶段均成功时，若 multica 已安装，脚本在末尾**统一执行一次**
`multica daemon restart`（daemon 没在跑时改为 `daemon start`）。任一更新阶段失败则跳过收尾，
避免干扰仍在运行的进程。
之前只在「multica CLI 版本变了」时才 restart，导致 codex/claude/dsh 升级后
daemon 里跑的仍是旧二进制。重启命令本身通过 `env -u` 清除代理变量，避免长驻
daemon 继承 `http_proxy`（2026-09-23 教训）。启动或重启后有限次检查 `daemon status`，
未运行即判失败，即使 `restart` 退出码为 0。确认 daemon 运行后才核对 `Agents:`；
当前版本若没输出该行，只提示无法核对注册列表。

可用环境变量：`DSH_VERSION`（钉死版本）、`DSH_VERSION_TAG`（`latest`/`next`/`alpha`）、
`DSH_MULTICA_RUNTIME`（插件目录）、`MULTICA_PROFILE`（默认 `multica`）、
`LARK_CLI_NPM_PACKAGE`（lark-cli 的 npm 包名，默认 `@larksuite/cli`）、
`MULTICA_BIN_DIR`（仅 POSIX：multica CLI 落点，默认 `$HOME/.local/bin`；Windows 安装器使用
`%USERPROFILE%\.multica\bin`）、`AWU_RESOLVER`（解析器路径）。

## 验证记录

### 免 root 升级（2026-12-15）

- 用假 `curl`（吐本地 install.sh）+ 假 `sudo`（被调用就写标记并失败）复现：
  不传 `MULTICA_BIN_DIR` 时，安装器确实执行
  `sudo mv ... /usr/local/bin/multica`，与实际报障一致；传入后 sudo 零调用，
  二进制落在 `~/.local/bin`，退出码 0。
- 端到端跑 `ensure_multica`：旧版在只读目录（模拟 `/usr/local/bin`）时，
  无 sudo 完成 0.15.0 → 0.15.1，`failures=0`，并明确告警
  「用户 shell 会先命中旧 multica」。
- `tests/run-all.sh`：解析器 16 项 + 脚本静态 28 项，共 44 项全通过。
  对新增的两处传参做变异测试（分别删掉 bash 的 `env MULTICA_BIN_DIR=` 与
  mjs 的 `{ ...env, MULTICA_BIN_DIR }`），断言均能 FAIL，确认不是空转。

**改用 `multica update` 后的追加验证**

- 源码核对：`server/internal/cli/update.go` 的 `UpdateViaDownloadWithTimeout`
  在 `filepath.Dir(exePath)` 建临时文件后 rename，不引用 `/usr/local/bin`；
  `IsBrewInstall` 命中时改走 `brew upgrade`。
- 实测 1（可写目录）：把 0.12.1 二进制放进可写目录，`multica update` 直接把它
  替换成 0.15.1，`exit=0`。
- 实测 2（只读目录）：同目录 `chmod 555` 后再跑，报
  `create temp file: ... permission denied`，`exit=1`，**不进入 sudo、不挂起**。
  脚本据此识别并回退 install.sh。
- 端到端四种情形（新装有/无、可写/只读、update 支持/不支持）均实现
  「update 优先、失败回退、sudo 零调用」，`failures=0`。
- `tests/run-all.sh` 现为 50 项。新增断言做变异测试：把
  `if (await multicaUpdateSupported())` / `if multica_update_supported; then`
  改成 `if false`、或改回先调安装器，断言均能 FAIL。
- sudo 检测本身也做了反向验证：往 bash 塞 `{ sudo rm -f ...; }`、往 mjs 塞
  `run('sudo', [...])`，测试分别报 1 处命中。

### agent 统一到 ~/.local（2026-12-15）

- 用伪造 npm 做端到端，覆盖三种情形：
  - `migrate`：当时使用旧协议「已从 /old 卸载 → 装到 ~/.local」；已改为新入口验证后才卸载。
  - `local`：已在 `~/.local` 时只 `npm install`，**不调用 uninstall**
    （假 npm 里埋了 `SHOULD_NOT_BE_CALLED` 哨兵，确认未触发）。
  - 旧前缀不可写：跳过自动卸载、提示手工 `sudo npm uninstall`，
    并把「PATH 仍命中旧副本」计为 failures=1。
- 真实 npm 验证：在临时前缀里 `install → uninstall → install` 到另一个前缀，
  包与 bin 链接均按预期清除与重装。
- 修掉一个危险 bug：`is_npm_managed` 只做字符串前缀匹配，而 `resolve_path`
  已把 `/tmp` 解析成 `/private/tmp`，导致「已装在 ~/.local」被误判为 `migrate`
  并**尝试卸载自己**。两侧规范化后修正。
- `tests/run-all.sh` 58 项全通过。新增 4×2 条断言，并对 migrate 分支、in-place
  回退、验证调用点做变异测试，均能 FAIL。

### dsh 版本适配改造（2026-12-14）

- 真机端到端：从 `dsh 0.2.2-rc.1` 自动选版并安装到 `0.3.0-rc.1`，插件
  `pnpm install` + `pnpm check` 通过，`dsh plugin add` 成功，
  `dsh --profile multica --list-models` 输出 `{"v":1,"type":"models","models":[]}`。
- 插件在 0.2.2-rc.5 与 0.3.0-rc.1 两种 launcher 下都能通过 `--probe` 与 `--list-models`。
- 负向用例：旧插件（`engines.dsh: ^0.2.0-rc.1`）在 dsh 0.3 下被注册前自检拦下，
  提示明确，未污染 profile。
- `tests/run-all.sh`：解析器 16 项 + 脚本静态 19 项全部通过。
- 升级方式改造后：`tests/run-all.sh` 为解析器 16 项 + 脚本静态 27 项全部通过；
  在伪造 npm/curl/timeout 的 PATH 下跑脚本，确认它执行的是
  `npm install -g reasonix@latest`、`@openai/codex@latest`、
  `@anthropic-ai/claude-code@latest --allow-scripts=@anthropic-ai/claude-code`、dsh 安装器
  和官方 install.sh（`MULTICA_BIN_DIR` 传给脚本），日志里没有 update 子命令；
  codex 安装失败时旧 releases 目录原样保留。
- 真机 npm 实测：`@openai/codex@latest` 0.177.4、`@anthropic-ai/claude-code@latest`
  2.1.346 可安装并输出版本；claude 不带 `--allow-scripts` 时报
  `claude native binary not installed`。

## 本轮优化（2026-12-25）

六个可靠性改进，两个入口（`.sh` / `.mjs`）保持一致：

1. **已是最新就不装**：`ensure_npm_tool` / `ensure_dsh` 先读本机 `--version`，
   用解析器与 registry 的 `latest` 比对；相同就跳过安装（避免无谓的网络与重装）。
2. **update 优先、失败回退 npm**：这是既有策略（openclaw / hermes / lark-cli /
   multica 自带 update），本轮不改动。
3. **安装前/失败后清理 npm staging**：`cleanup_npm_staging`（mjs 同名）删除
   `$prefix/lib/node_modules/<scope>/.<name>-<8位hash>` 残留目录和断链，只在
   安装前与安装失败后执行，根除 ENOTEMPTY 死循环。
4. **区分 124 与 137**：`run()`（bash `run_cmd`）超时返回 **124**，进程被
   SIGKILL 杀掉返回 **137** 并提示 `dmesg` /「疑似 OOM」，不再把 137 误报成
   「超时(600s)」。`withProxyRetry` 对 124 与 137 均不换代理重试。
5. **`ensure_dsh` 版本预检**：当前 dsh 已与 `latest`（或 `DSH_VERSION`）一致时
   直接跳过重装，避免把刚装好的 dsh 再拆一次。
6. **升级前可用内存预检**：可用内存低于 `MEM_MIN_MB`（默认 512MB）警告，
   低于 `MEM_SKIP_MB`（默认 128MB）跳过本轮；阈值可用 `AWU_MEM_MIN_MB` /
   `AWU_MEM_SKIP_MB` 覆盖。macOS 用 `vm_stat`、Linux 用 `/proc/meminfo`。

### 被旧副本遮蔽的 local 安装（2026-12-29）

真机复现：`~/.local/bin/dsh` 已升到 `0.4.0-rc.1`，但用户 PATH 中
`/opt/homebrew/bin` 排在 `~/.local/bin` 之前，`/opt/homebrew` 里仍是
`0.3.0-rc.5`。旧脚本按脚本内 PATH 判成 `local`，又因版本已是最新跳过安装，
最后 `warn_shadow_copies` 判失败、runtime 阶段被跳过。修复后：

- `decide_install_plan` 用 `user_path_hit`（`ORIGINAL_PATH`）取当前安装；
  此时判为 `migrate /opt/homebrew`，`before` 版本号从该副本读取（0.3.0-rc.5）。
- `local` 模式才允许「已是最新跳过」；`migrate` 一律先装到 `~/.local`、验证
  `--version`，再卸载旧前缀（可写时自动 `npm uninstall -g --prefix=...`）。
- 回归测试：`migration.test.mjs` 新增「already-latest local copy still migrates
  away an earlier-PATH shadow」（`.sh` / `.mjs` 各一条）。
- 真机结果：`/opt/homebrew/bin/dsh` 已卸载，`which -a dsh` 只剩
  `~/.local/bin/dsh`（0.4.0-rc.1）；`dsh plugin add` 与 `--list-models` 通过。
  该轮唯一失败是 `multica daemon start`：`mica.os-uat.tcredit.com` 当时的 TLS
  握手超时（本机网络问题，与 agent 更新无关）。

### node 版本过低会把 dsh 0.4 装坏（2026-12-29）

真机复现：cron（PATH 不含 nvm，`/usr/bin/npm` 9.2.0 + node v18.19.1）重装了
dsh 0.4.0-rc.1。该版本要求 node `^24.22.3`，npm 在 node v18 下把 77 个
`optionalDependencies` 当作「安装失败的可选依赖」删掉，其中包括平台原生绑定
`node-addon-require-builtin-linux-x64-gnu`。于是装出一个缺失原生绑定的坏 dsh：

- `npm install -g` 退出码 0，日志全是 `EBADENGINE` 警告；
- `dsh --version` 在 node v18 下退出码 0 但**没有输出**（node 18 无
  `import.meta.main`，`bin.js` 的入口分支不执行），`verify_npm_target` 只判
  「stdout 非空」，于是安装被判失败；但坏安装已经写进 `~/.local`，没有回滚。
- 交互 shell（node v24）里版本号一致 → 「已是最新，跳过重装」→ 坏安装一直留着；
  `dsh --profile multica --list-models` 每次都在 host preparation 崩（缺原生绑定）。

修复（`.sh` / `.mjs` 同步）：

1. **安装前 node 预检**：node `>=20` 不满足直接跳过本轮 dsh 安装并说明原因——
   这是原生绑定平台包声明的下限；低于它 npm 会把 optional 包静默丢掉。
   刻意不用 dsh 自己的 `engines.node`（如 `^24.22.3`）来拦：npm 只 warn，实测
   node 24.14.1 一直能正常跑 dsh 0.4。
2. **安装后原生绑定校验**：`dsh_native_binding_ok` / `dshNativeBindingOk`
   检查 `node-addon-require-builtin-<platform>` 平台包是否在；缺失就报失败。
3. **「已是最新」也要健康才跳过**：版本一致但原生绑定缺失时强制重装修复，
   不再让坏安装永久留存。
4. 诊断里新增 `node` 一行（路径 + 版本），下次这类问题一眼可见。

## 仍需人工决定的点

- 生产机需要满足目标 DSH 包的 `engines.node`；脚本按 npm `latest` 安装，不会自动降级到 0.2。
  如需临时固定版本，用 `DSH_VERSION` 显式指定。
- `dsh plugin allow-version ... --accept-risk` 仍然不写入自动脚本：官方警告可能崩溃或
  丢数据，且 0.2 插件跑在 0.3 运行时上 API 已变，风险高。
