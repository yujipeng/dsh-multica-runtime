# Multica DSH Runtime

Private, out-of-tree runtime bridge between Multica and the public
[DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness). It exposes
a versioned JSONL protocol over stdio and composes over
`@deepseek-ai/dsh-base`. It does not require changes to DeepSeek Harness.

![DeepSeek Harness runtime online in Multica](docs/images/multica-dsh-runtime.png)

## Privacy

- This repository contains only the Multica integration layer. It does not
  vendor or redistribute DeepSeek Harness source code.
- Never commit API keys, MCP secrets, session logs, or generated profiles.
- DSH telemetry is disabled by the bundle patch.
- stdout is protocol-only; diagnostics go to stderr.

## Local development

For a complete Linux/macOS installation walkthrough, see the
[Linux/macOS installation guide](docs/install-agent-runtime.md).

The DSH packages used by this plugin are public npm packages. One build serves
the DSH `0.2.2`, `0.3` and `0.4` channels; `engines.dsh` declares
`>=0.2.2-rc.1 <0.5.0` and DSH refuses to load the bundle outside it. The peers
span all three channels as a single identical range per package so no two DSH
packages can be mixed across versions, while `devDependencies` pin the one
release the suite runs against (`0.4.0-rc.1`). Cordis 4.1 through 4.3 are
admitted (`>=4.1.0 <4.4.0`) and cordis-plugin-loader 1.1 through 1.3
(`>=1.1.0 <1.4.0`) but nothing wider: each channel declares a tilde range and a
further minor bump breaks the typert protocol with "cannot get property root
without inject". No lockfile is committed.

Support across the channels works because the surface the bridge drives is
stable: `AgentSetup(agentCtx, agent)`, `AgentRegistry.create/resume`,
`agent.model.select()`, `installModelSelection(agentCtx)`, the block and message
shapes it reads, and the optional `subagents` tree lifecycle all match, so a
model or reasoning-effort change reaches a resumed Session as well as a new one
— the older `ModelSelectionRef` rewrite stopped persisting on resume. 0.4 made
`sessionId` optional on `AgentRegistry.create` (the bridge keeps passing its
own `multica-<uuid>`), replaced the factory-level `createAgent` hook with
`start`, and moved the `MessageSourceMap` augmentations onto
`@deepseek-ai/dsh-llm/types`; none of that changes the bridge's calls. The one
place the channels differ is `McpClient.Config`: 0.3 made `toolLoading` and
`catalogDescriptionMaxLength` required, while 0.2.2 has no such fields and its
schema drops unknown keys, so supplying them unconditionally is what keeps one
build valid on all of them. They are set to `eager` and `160`.

DSH 0.3 and later ship a one-shot `dsh-headless` bundle that looks like a
replacement for this bridge. It is not one — see
[Why the bridge is not built on `dsh-headless`](#why-the-bridge-is-not-built-on-dsh-headless).

```bash
pnpm install
pnpm check
pnpm build
```

Install the local bundle into a DSH profile after building it:

```bash
dsh plugin --profile multica add /absolute/path/to/multica-dsh-runtime
```

The plugin supports:

```bash
dsh --profile multica --probe
dsh --profile multica --list-models
dsh --profile multica --stdio
```

Multica discovers the profile only after `--probe` returns protocol version 1.
For a non-standard DSH installation, point the daemon at its launcher:

```bash
export MULTICA_DSH_PATH=/absolute/path/to/dsh
```

The runtime contract includes:

- model and thinking-level discovery from DSH itself;
- committed text, reasoning, tool, result, and token-usage events;
- cooperative cancellation and durable session resume;
- canonical Multica MCP configuration translated to DSH stdio or
  streamable-HTTP clients;
- per-runtime/agent session roots supplied by the Multica daemon;
- headless one-shot approvals, with no interactive question surface.
- narrowly forwards only Multica's server-minted `mat_` task token — plus any
  variable names an agent explicitly lists in `FORWARD_ENV_NAMES` — into
  DSH's otherwise credential-scrubbed shell, so in-task `multica` commands
  retain task attribution and explicitly-authorized agent credentials (such as
  a third-party skill's `WEKNORA_API_KEY`) reach the shell without exposing
  model-provider credentials.

## Forwarding agent credentials to the shell

DSH scrubs any ambient environment variable whose name contains `KEY`,
`PASSWORD`, `SECRET`, or `TOKEN` from agent-spawned subprocesses. A
credential-shaped variable configured on a Multica agent — for example a
third-party skill's `WEKNORA_API_KEY` — therefore never reaches the shell by
default.

To forward such variables, add an agent environment variable listing their
names, comma-separated:

```bash
FORWARD_ENV_NAMES=WEKNORA_API_KEY
```

That constraint applies to the control variable's own name, not to the entries
you list inside it: the daemon drops `MULTICA_`-prefixed custom env and DSH
reserves the `DSH_` namespace, which is why the control key is
`FORWARD_ENV_NAMES` rather than one of those. Entries are forwarded by the
exemption the runtime installs, so listing a name that the daemon never
delivers simply has no effect.

Entries are trimmed and deduplicated. List only the credential-shaped names the
agent actually needs:

- names without a sensitive token (`WEKNORA_BASE_URL`, `PATH`, ...) already
  pass through — no need to list them;
- model-provider credentials (`DEEPSEEK_API_KEY`, `OPENAI_API_KEY`, ...) must
  never be listed, or they would leak into the agent's shell.

The local `.local/` tree is ignored. It may hold an isolated DSH home and a
development launcher, but neither belongs in source control.

`DEEPSEEK_API_KEY` is read by DSH's credential provider at process runtime. It
must not be stored in this repository.

## Why the bridge is not built on `dsh-headless`

DSH 0.3 and later ship `@deepseek-ai/dsh-headless`, a one-shot direct-driver bundle that
at first looks like it could replace this bridge. It cannot carry the Multica
contract, for reasons visible in its own plugin surface:

- **No MCP injection.** Its `Config` is exactly `task`, `sessionId`, `json`,
  `permissionMode`, `approvalPolicy` (`grep -i mcp` over its entry point finds
  nothing), and the `headless-runner` row it inserts has no MCP field. Multica
  hands the runtime a per-task `mcp_servers` array on the execute frame, so
  there is no seam to pass it through.
- **No `--probe` or `--list-models`.** Multica discovers a profile only after
  `--probe` returns protocol version 1, and builds its model picker from
  `--list-models`. Neither option exists; its CLI accepts `--json`,
  `--session-id`, `--permission-mode`, `--approval-policy`, `--add-dir`.
- **A different wire format.** `--json` emits `{type: session|status|thinking|
  text|tool_call|tool_result|final}`. The Multica protocol needs `v`,
  `request_id`, `resumed`, `resume_rejected`, `protocol_version` and
  `capabilities`, and a `ready` frame at startup. None of those exist.
- **No cancel channel.** The execute frame may carry a `cancel`; headless has
  no inbound command surface at all.
- **Different approval and credential posture.** The bundle disables
  `credentials`, `authorization` and `deepseek-account`, and drives approvals
  from `--approval-policy`. This bridge runs headless one-shot approvals per
  agent scope and forwards a server-minted `mat_` token; those are not
  expressible through those flags.

The two can still be mounted together — a profile listing `dsh-base`,
`dsh-headless` and this bundle answers `--probe` correctly on stdout — but
headless rejects the Multica flags on stderr, so co-mounting gains nothing and
adds a second CLI parser. Keeping the bridge is the correct call until
`dsh-headless` grows MCP injection, a cancel channel, and a protocol-versioned
handshake.
