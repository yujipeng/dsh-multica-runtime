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

The DSH packages used by this plugin are public npm packages. This build is
validated against the DSH `0.3.0-rc.1` channel and declares that in
`engines.dsh` (`>=0.3.0-rc.1 <0.4.0`); DSH refuses to load the bundle outside
it. DSH 0.3 peer-depends on its own packages at exact versions, so the
`@deepseek-ai/dsh-*` entries are pinned to one release rather than floating on
a caret range. `@deepseek-ai/cordis` stays on `~4.2.0` — the whole 0.3 family
declares that range and an unpinned minor bump breaks the typert protocol with
"cannot get property root without inject" — while `cordis-plugin-loader`
keeps its own 1.x caret range. No lockfile is committed.

Model selection is applied with `agent.model.select()` plus DSH's
single-argument `installModelSelection(agentCtx)`, so a model or reasoning
effort change reaches resumed sessions as well as new ones; the older
`ModelSelectionRef` rewrite no longer persists on a resumed session.

MCP server configs now pass DSH 0.3's `toolLoading` and
`catalogDescriptionMaxLength` fields. Both were required additions in 0.3: the
former is set to `eager` so a headless run registers each server's tools up
front instead of leaving them behind an on-demand catalog.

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

The control variable name must not start with `MULTICA_` or `DSH_`: the Multica
daemon drops `MULTICA_`-prefixed custom env, and DSH reserves the `DSH_`
namespace for its own use.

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
