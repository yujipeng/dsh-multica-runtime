# agent-weekly-update —— dsh 与 dsh-multica-runtime 的版本适配

本目录的升级脚本（`agent-weekly-update.sh` / `agent-weekly-update.mjs`）负责每天
自动升级本机 agent 工具链。2026-12 这一轮改造的核心，是让 **dsh CLI 的版本选择**
与 **本地插件 dsh-multica-runtime 的能力** 真正对齐。

> 原先的 `linux/agent-weekly-update.sh`（生产机 crontab 专用）已**退役**，整体移到
> `bak/linux-retired/`，不再维护、不参与测试与内嵌生成。所有机器统一使用最外层的
> `agent-weekly-update.sh`（Linux 上同样可用）。

## 升级方式：不再调用 update 子命令，统一 npm install

**不再调用任何工具自带的 `update` 子命令**（`codex update` / `claude update` /
`reasonix update` / `multica update` 均已移除）。两个脚本里：

| 工具 | 升级命令 |
|---|---|
| reasonix | `npm install -g reasonix@latest` |
| codex | `npm install -g @openai/codex@latest` |
| claude | `npm install -g @anthropic-ai/claude-code@latest --allow-scripts=@anthropic-ai/claude-code` |
| dsh | `npm install -g @deepseek-ai/dsh@<按插件范围选出的版本>`（见下节） |
| multica | **npm 上没有官方包**，仍走官方 `install.sh`（GitHub Releases 二进制）；见下 |

几点说明：

- **claude 的 postinstall**：该包的 postinstall（`node install.cjs`）负责把原生
  二进制拷进 `bin/claude.exe`。npm 11 会打印 install-scripts 警告，此时脚本仍会
  运行；但用 `--ignore-scripts` 跳过时 `claude --version` 会报
  `claude native binary not installed`（占位文件只有 1KB）。所以 claude 的安装
  建议显式带 `--allow-scripts=@anthropic-ai/claude-code`，把"放行"写清楚
  （实测装完 `claude --version` 输出 2.1.346）。
- **PATH 顺序**：codex/claude 原来是独立安装（`~/.local/bin` 下的软链）。改为
  npm install -g 后要把 npm 全局 `bin` 目录排在 `~/.local/bin` **之前**，
  否则 `command -v` 仍解析到旧版，新装的永远不生效。
- **旧独立安装的 releases 清理**：只在 npm 安装**成功**后才清理
  `~/.codex/packages/standalone/releases`、`~/.local/share/claude/versions`
  （保留当前版本 + 上一版）；安装失败时不动旧目录，保留旧命令兜底。目录不存在
  时清理函数直接返回（NPM 版 codex/claude 不再有这些目录）。
- **multica 是 Go 二进制，没有官方 npm 包**：npm 上的 `multica` 包已于
  2026-06-09 撤销发布，其余 `@multica-ai/*` 也都不存在。官方渠道是
  `scripts/install.sh`（下载 GitHub Releases 的 `multica-cli-*` 包）或 brew。
  multica 改用官方 install.sh 升级，`MULTICA_BIN_DIR=$HOME/.local/bin`
  （免 root、用户可写），不再调用 `multica update` 子命令。

## 问题：为什么旧脚本会失败

插件从 0.2.2 起改为「一个 build 同时支持 dsh 0.2.2 与 0.3 两条通道」，其
`engines.dsh` 为：

```
>=0.2.2-rc.1 <0.4.0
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

不再硬编码 `@latest` / `@next`，也不再让 npm 去解析插件的范围：

1. 拉一次 registry 的 packument（一次请求拿到全部版本 + 每版 `engines.node`）；
2. 按插件 `engines.dsh` 筛（DSH 的 `includePrerelease` 语义）；
3. 剔除本机 node 不满足 `engines.node` 的版本；
4. 优先 `dist-tags.latest`；它被拒绝时按稳定性分层（正式 > rc > beta > alpha）取最高；
5. 安装失败时**只往低版本回滚**——装 `0.3.0-rc.1` 失败不会「回滚」到更新的
   `0.3.0-rc.2`（那是未经本机验证的前瞻版本）。

以 2026-12 的 registry 状态为例：

| 本机情况 | 选定版本 | 原因 |
|---|---|---|
| node 26.13.1，新插件 | `0.3.0-rc.1` | latest 标签且满足插件范围 |
| node 24.22.3 | `0.3.0-rc.1` | 恰好在 0.3 的 node 门槛上 |
| node 24.22.1 | `0.2.2-rc.5` | 低于 0.3 的 node 门槛，自动降到 0.2 |
| node 22.x | 无（报错并保持现状） | 两条通道都不满足 |
| 旧插件 `^0.2.0-rc.1` | `0.2.2-rc.5` | 插件只认 0.2 |
| 0.3.0-rc.1 装失败 | `0.2.2-rc.5` | 只往低版本回滚 |

注册插件前，脚本会用**与 DSH 完全相同的语义**再自检一次；不一致就跳过注册并给出
可操作提示，而不是让 `dsh plugin add` 留下半成品 profile。

## 文件结构

```
agent-weekly-update.sh          跨平台 bash 版（macOS / Linux，唯一入口）
agent-weekly-update.mjs         Node 版（含 Windows）
tools/dsh-version-resolver.cjs  版本解析器（唯一源文件）
tools/embed-resolver.mjs        把解析器内嵌进两个脚本
bak/linux-retired/              已退役的 Linux 专用脚本（仅存档，不参与构建/测试）
tests/resolver.test.sh          解析器契约测试
tests/scripts.test.sh           三脚本静态检查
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

# 默认只更新 dsh（会自动重建/注册本地插件）
bash agent-weekly-update.sh

# 更新全部 agent（reasonix / codex / claude / dsh + 插件 + multica CLI）
bash agent-weekly-update.sh --all

# 只更新指定 agent（逗号分隔）
bash agent-weekly-update.sh --agents codex,claude

# 预览会装哪个 dsh 版本（不会真的安装）
bash agent-weekly-update.sh --dry-run

# 只重建插件并重新注册
bash agent-weekly-update.sh --only runtime

# 钉死版本（应急）
DSH_VERSION=0.2.2-rc.5 bash agent-weekly-update.sh --only dsh
```

### 选择要更新的 agent

| 用法 | 效果 |
|---|---|
| `agent-weekly-update.sh`（不带参数） | **默认只更新 dsh**，并重建/注册 dsh-multica-runtime |
| `--agents dsh` | 同上，显式写法 |
| `--agents all` / `--all` | reasonix + codex + claude + dsh + 插件 + multica CLI |
| `--agents codex,claude` | 只更新这两个；不重建插件 |
| `--agents multica` | 只升级 multica CLI |
| `--only ...` | 旧参数名，语义与 `--agents` 相同（保留兼容） |

两点约定：

- **选了 dsh 就自动带插件重建**：dsh 与本地插件的 `engines.dsh` 强耦合，只升 CLI
  不重建插件会留下「CLI 新、launcher 旧」的脱节状态。
- **未知 agent 名直接报错退出**（退出码 1），不会静默跳过。

### 统一 daemon restart

所有 agent 更新完成后，脚本在末尾**统一执行一次** `multica daemon restart`
（daemon 没在跑时改为 `daemon start`），让 daemon 重新扫描 PATH 上的新版本 CLI。
之前只在「multica CLI 版本变了」时才 restart，导致 codex/claude/dsh 升级后
daemon 里跑的仍是旧二进制。重启命令本身通过 `env -u` 清除代理变量，避免长驻
daemon 继承 `http_proxy`（2026-09-23 教训）。重启后会核对 daemon 的 `Agents:`
列表，装了的 agent 却没注册会判失败；该行读不到时只提示不判失败。

可用环境变量：`DSH_VERSION`（钉死版本）、`DSH_VERSION_TAG`（`latest`/`next`/`alpha`）、
`DSH_MULTICA_RUNTIME`（插件目录）、`MULTICA_PROFILE`（默认 `multica`）、
`AWU_RESOLVER`（解析器路径）、`NPM_REGISTRY`。

## 验证记录（2026-12-14）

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

## 仍需人工决定的点

- 是否让生产机升到 0.3 通道：取决于那台机器的 node 版本是否 ≥ 24.22.3（或 ≥ 26.13.1）。
  node 不够时脚本会自动留在 0.2，不会失败。
- `dsh plugin allow-version ... --accept-risk` 仍然不写入自动脚本：官方警告可能崩溃或
  丢数据，且 0.2 插件跑在 0.3 运行时上 API 已变，风险高。
