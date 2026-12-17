# OpenCode + RunPod setup

This guide covers installing and using [OpenCode](https://opencode.ai) with the
`coding-agent` RunPod endpoint (`qwen3.8-27b` on endpoint `h8ins1a7nls350`).

> **Using your own RunPod account?** `h8ins1a7nls350` is the maintainer's endpoint; your key
> can't reach it (the health check returns 401). Deploy your own with
> `CODING_ENDPOINT_ID= ./scripts/deploy-fleet.sh coding` (see the README), then install the
> config pointed at it:
> `CODING_ENDPOINT_ID=<your endpoint id> ./scripts/setup-opencode.sh`.
> `validate-opencode.sh` checks whichever endpoint the installed config uses.

## Recommended setup (Cursor-like UX, RunPod Qwen model)

Global defaults live in `~/.config/opencode/opencode.json`:

| Setting | Value | Why |
|---------|-------|-----|
| `default_agent` | `build` | Direct implementation by default |
| `agent.plan` | enabled, guarded | Plan mode re-enabled with loop guards — see "Plan mode" below |
| `model` | `runpod/qwen3.8-27b` | Self-hosted Qwen3.8-27B (FP8) on RunPod |
| `small_model` | `runpod/qwen3.8-27b` | Same endpoint for titles/summaries |
| `compaction.prune` | `true` | Drops old tool output to avoid 100k+ token blowups |
| `permission.external_directory` | `/home/traph/projects/**` allow | No prompts when reading across the monorepo |
| `watcher.ignore` | `node_modules`, `.git`, etc. | Faster indexing in large repos |

The `lanbat` monorepo has `.opencode/opencode.json` at its root so **any** subdirectory
inherits scoped instructions, permissions, and the RunPod model default.

## Quick start

```bash
# 1. Store your RunPod API key (pick one approach)
mkdir -p ~/.config/envman
echo 'export RUNPOD_API_KEY="rpa_..."' > ~/.config/envman/RUNPOD.env

# 2. Install opencode + fleet config
npm install -g @opencode/cli
cd llm-fleet
./scripts/setup-opencode.sh

# 3. Validate
./scripts/validate-opencode.sh

# 4. Use (first request after idle cold-starts the GPU — 1–5+ min wait)
cd llm-fleet
opencode                          # TUI — select runpod / qwen3.8-27b
opencode run --model runpod/qwen3.8-27b "explain this repo"
```

## Architecture

OpenCode loads config from several layers (later layers override earlier ones):

| Layer | Path | Purpose |
|-------|------|---------|
| Global provider | `~/.config/opencode/opencode.jsonc` | RunPod provider (`baseURL`, API key, model limits) |
| Project defaults | `.opencode/opencode.json` | Default model, agent, permissions, plugins |
| Credentials | `~/.local/share/opencode/auth.json` | OAuth/API keys for built-in providers (Anthropic, etc.) |

The RunPod provider is a **custom** OpenAI-compatible provider. It is **not** stored in
`auth.json` — the API key lives in config via a file reference.

```
┌─────────────┐     Bearer token      ┌──────────────────────────────────────┐
│  OpenCode   │ ────────────────────► │ RunPod serverless (h8ins1a7nls350)   │
│  TUI / CLI  │  /openai/v1/chat/...  │ vLLM + Qwen3.8-27B-FP8              │
└─────────────┘                       └──────────────────────────────────────┘
       │
       │ reads
       ▼
 ~/.config/envman/RUNPOD.key   ← synced from RUNPOD_API_KEY / RUNPOD.env
 ~/.config/opencode/opencode.jsonc
 .opencode/opencode.json
```

## API key: why a file, not an env var

The provider config uses:

```jsonc
"apiKey": "{file:~/.config/envman/RUNPOD.key}"
```

**Do not use `{env:RUNPOD_API_KEY}`** for the OpenCode provider. OpenCode does not load
`.env` files automatically, and GUI/desktop launches (Cursor, a desktop shortcut, etc.)
do not inherit shell exports from `~/.zshrc`. When the env var is missing, OpenCode
substitutes an empty string and RunPod returns:

```json
{"status":401,"title":"Unauthorized","detail":"no token provided"}
```

The file-based key works regardless of how OpenCode is started.

### Key file layout

| File | Contents | Used by |
|------|----------|---------|
| `~/.config/envman/RUNPOD.env` | `export RUNPOD_API_KEY="rpa_..."` | Shell, `deploy-fleet.sh`, `run_tests.sh` |
| `~/.config/envman/RUNPOD.key` | Raw key only (no `export`) | OpenCode `{file:...}` substitution |

Keep both in sync when rotating keys:

```bash
./scripts/sync-runpod-key.sh    # reads RUNPOD_API_KEY or RUNPOD.env → writes RUNPOD.key
```

`RUNPOD.key` must be mode `600`.

## Scale-to-zero (no idle GPU cost)

Scaling is configured in **RunPod serverless endpoint settings**, not local scripts.
Source of truth: `models/coding-agent/endpoint-scaling.json`. Apply to the live endpoint:

```bash
source ~/.config/envman/RUNPOD.env
./scripts/deploy-fleet.sh scaling
```

| Setting | Value | Effect |
|---------|-------|--------|
| `workersMin` | `0` | Scale-to-zero — no GPU cost while idle |
| `workersMax` | `1` | At most one worker (set to `0` to disable the endpoint and stop all GPU spend) |
| `idleTimeout` | `1800` | Worker shuts down 30 min after last request |
| `scalerType` | `QUEUE_DELAY` | Scale up when queue delay exceeds threshold |
| `scalerValue` | `4` | Queue-delay threshold (seconds) |

The first opencode request after idle triggers RunPod cold start automatically (1–5+ min).
OpenCode `timeout`/`chunkTimeout` are set high to tolerate this.

## Configuration reference

### Global provider (`opencode-config.jsonc`)

Installed to `~/.config/opencode/opencode.jsonc` by `setup-opencode.sh` or
`deploy-fleet.sh opencode`.

### Global runtime (`opencode-runtime.json`)

Installed to `~/.config/opencode/opencode.json` by `setup-opencode.sh`. Sets
`default_agent: build`, enables the `plan` agent with loop guards (see "Plan mode"),
and configures compaction, permissions, and watcher ignores.

| Option | Value | Notes |
|--------|-------|-------|
| `baseURL` | `https://api.runpod.ai/v2/h8ins1a7nls350/openai/v1` | Coding-agent endpoint |
| `apiKey` | `{file:~/.config/envman/RUNPOD.key}` | See above |
| `timeout` | `1800000` (30 min) | Whole-request budget; matches the endpoint's `executionTimeoutMs` |
| `chunkTimeout` | `420000` (7 min) | Per-chunk streaming timeout — must outlast a cold start, see below |
| `limit.context` | `106496` | Endpoint `MAX_MODEL_LEN` (122880) − 16384 — see "Context budget" |
| `limit.output` | `32768` | Large enough for multi-KB `write` tool calls |
| `options.reasoningEffort` | `low` | Sent as `reasoning_effort`; variants `low` / `medium` / `high` (→ `xhigh`) |
| `interleaved.field` | `reasoning_content` | Sends earlier reasoning back (Qwen's `preserve_thinking`) |

### Plan mode (re-enabled with loop guards, Oct 2026)

Plan mode was originally disabled (`agent.plan.disable: true`) because it
hangs/loops on the RunPod Qwen model: plan mode is long multi-step exploration,
and at `low` reasoning effort the model repeats tool calls; the old config also
denied `plan_exit`, so the built-in "call plan_exit when done" flow could never
complete. It is now enabled in **all three config layers** (global
`~/.config/opencode/opencode.json`, `~/.projects/lanbat/.opencode/opencode.json`,
and the project `.opencode/opencode.json`) with guards:

| Setting | Value | Purpose |
|---------|-------|---------|
| `agent.plan.steps` | `30` | Hard cap on agentic iterations — forces a text-only summary instead of looping forever |
| `agent.plan.variant` | `medium` | More reasoning than build's `low`; helps the model course-correct |
| `agent.plan.temperature` | `0.1` | Deterministic exploration |
| `agent.plan.permission.doom_loop` | `deny` | Auto-stop when the model repeats the same tool call |
| `permission.plan_enter` | `ask` | Prompt before entering plan mode |
| `permission.plan_exit` | `allow` | Lets the model finish planning cleanly |

`build`'s own `plan_enter`/`plan_exit: deny` are unchanged, so the build agent
still cannot switch modes. To roll back, restore the timestamped backups
(`opencode.json.bak.20261022140719` next to each config) or set
`agent.plan.disable: true` again.

Model id in OpenCode: `runpod/qwen3.8-27b` (`provider/model` slash syntax).

### Context budget: `limit.context` must stay below `MAX_MODEL_LEN`

opencode sends `max_tokens = min(limit.output, 32000)` with every request, and only compacts
*after* a step has pushed the prompt past `limit.context − max_tokens`. The request that crosses
that line can overshoot by one step's tool output (`tool_output.max_bytes` 32768 ≈ 10K tokens).
If `prompt + max_tokens` then exceeds the endpoint's `MAX_MODEL_LEN`, the request fails — on RunPod
it surfaced as empty responses that opencode retried until `SSE read timed out`. That is what broke
long sessions on the old Qwen3-Coder-Next config (`limit.context` = `MAX_MODEL_LEN` = 65536, which
failed at ~33.5K prompt tokens).

Rule: `limit.context ≤ MAX_MODEL_LEN − 16384` (currently 122880 − 16384 = 106496).
`models/coding-agent/run_tests.sh` (`feature_context_budget`) sends that worst-case request.

### Reasoning effort

Qwen3.8-27B thinks before answering. The endpoint defaults `reasoning_effort` to `low`
(`--default-chat-template-kwargs`) and the provider config sends `low` as well. For harder tasks,
switch the model variant in the TUI to `medium` or `high` (mapped to Qwen's `xhigh`). Don't add a
variant that sends `"high"`: Qwen's chat template only accepts `low` / `medium` / `xhigh` and
rejects anything else with a 400.

### Project defaults (`.opencode/opencode.json`)

Checked into this repo. Applied when you run OpenCode inside `llm-fleet/`.

| Setting | Value | Purpose |
|---------|-------|---------|
| `model` | `runpod/qwen3.8-27b` | Default model |
| `default_agent` | `build` | Primary coding agent (must **not** be a subagent) |
| `enabled_providers` | `runpod`, `anthropic` | Limit provider picker |
| `plugin` | `opencode-claude-auth@latest` | Anthropic OAuth when needed |
| `permission.edit` | `allow` | Agent can edit files |
| `permission.bash` | `allow` | Agent can run shell commands |
| `permission.external_directory` | `/tmp/*` allow, `*` ask | Prompt before reading outside tmp |
| `compaction.auto` | `true` | Auto-summarize long sessions |
| `lsp` / `formatter` | `false` | Disabled for speed |

## Usage

### TUI (interactive)

```bash
cd llm-fleet
opencode
```

Select model **runpod / Qwen3.8 27B FP8 (RunPod)** (or it will default from project config).
Type prompts at the bottom; the agent can edit files and run bash per permissions.

### One-shot CLI

```bash
opencode run --model runpod/qwen3.8-27b "Write a one-line Python add function"
```

### List models

```bash
opencode models runpod
# runpod/qwen3.8-27b
```

### Auth for built-in providers

```bash
opencode auth list
opencode auth login -p anthropic    # built-in providers only
```

Custom providers like `runpod` use the config file key — `opencode auth login -p runpod`
will fail with "Unknown provider".

## Scripts

| Script | Purpose |
|--------|---------|
| `scripts/setup-opencode.sh` | Install global config, sync key file, smoke-test |
| `scripts/sync-runpod-key.sh` | Write `RUNPOD.key` from env or `RUNPOD.env` |
| `scripts/validate-opencode.sh` | Pre-flight checks (config, key, health, model list) |
| `scripts/deploy-fleet.sh opencode` | Install global config only (during fleet deploy) |
| `scripts/deploy-fleet.sh scaling` | Apply `endpoint-scaling.json` to RunPod (no redeploy) |

## Troubleshooting

### `401 Unauthorized: no token provided`

OpenCode is not sending a Bearer token.

1. Check key file exists: `ls -l ~/.config/envman/RUNPOD.key`
2. Re-sync: `./scripts/sync-runpod-key.sh`
3. Confirm config uses `{file:...}` not `{env:...}`:
   `grep apiKey ~/.config/opencode/opencode.jsonc`
4. Restart OpenCode after config changes

Test directly:

```bash
curl -s "https://api.runpod.ai/v2/h8ins1a7nls350/health" \
  -H "Authorization: Bearer $(cat ~/.config/envman/RUNPOD.key)"
```

### `Model not found: runpod:qwen3.8-27b/.`

OpenCode expects slash-separated model ids (`runpod/qwen3.8-27b`), not colon
(`runpod:qwen3.8-27b`). Update `.opencode/opencode.json` if you see this error.

### Prompt hangs / spinner never stops

This is usually **RunPod**, not OpenCode config:

1. **Run recovery** (stops opencode, purges queue, cycles wedged workers, warms endpoint):
   ```bash
   ./scripts/runpod-recover.sh
   ```
2. **Only one opencode instance** — multiple TUI sessions multiply queued requests.
3. **Do not resume old sessions** — use `/new` or quit and restart `opencode`.
4. Check health: `curl -s .../health | jq .workers` — if `running:1` and `ready:0` for
   more than a few minutes, the worker is wedged. Run recover script.

**Wedged worker symptom:** health shows `running:1, ready:0` (sometimes `idle:0`); sync
`/openai/v1/chat/completions` hangs; async jobs stay `IN_QUEUE`. Recovery cycles capacity
(`workersMax` 0 → 1 via RunPod REST API) to kill the stuck pod, then cold-starts fresh.

**Root cause:** scale-to-zero + RunPod's sync `/openai/v1/chat/completions` route often
hangs on the first 1–2 requests after a worker becomes `ready`. Stuck opencode sessions
retry and refill the queue.

**Prevention:** scale-to-zero is configured in RunPod serverless settings (source of
truth: `models/coding-agent/endpoint-scaling.json`, applied via
`./scripts/deploy-fleet.sh scaling`). The first opencode request after idle triggers a
cold start automatically — expect 1–5+ minutes before the first token. No local wake
scripts are needed.

**Timeouts:** `chunkTimeout=420000` (7 min) is the 5-minute cold-start ceiling plus a
2-minute full-context prefill margin. Don't lower it below the cold start — 3 min was too
short and every first request after idle died with `SSE read timed out` (see below).

### `default agent "build" is a subagent`

The project `default_agent` pointed at an agent with `"mode": "subagent"`. Subagents
cannot be the primary agent. The fleet config removes `mode: subagent` from `build`.
Pull latest `.opencode/opencode.json` or remove `"mode": "subagent"` yourself.

### Cold start / timeout

Scale-to-zero endpoints wake on first request (can take 1–5+ minutes). `timeout` and
`chunkTimeout` in the provider config are set high for this. Retry once if the first
request hangs right after a worker reports ready (known RunPod/vLLM quirk).

### Every request fails with `SSE read timed out` right after idle

RunPod's sync OpenAI route sends **no SSE bytes at all** while a worker cold-starts, so the
entire cold start is charged to opencode's `chunkTimeout` — the per-chunk timer starts before
the first byte, it is not just a mid-stream stall detector. With `chunkTimeout=180000` (3 min)
against a ~4.5-minute cold start, the first request after `idleTimeout` aborted every time.

It then compounds: aborting the HTTP request does **not** cancel the RunPod job, which keeps
running against `executionTimeoutMs` (30 min) and occupies the one allowed worker
(`workersMax=1`). opencode retries, the retry queues behind the orphaned job, and the
endpoint sits at `running:1 ready:0` — so the failure looks constant rather than
once-per-cold-start.

Fixed by raising `chunkTimeout` to `420000` (7 min). To confirm which side is at fault:

```bash
# Warm worker: first chunk should arrive in well under a second.
curl -N -H "Authorization: Bearer $RUNPOD_API_KEY" -H 'Content-Type: application/json' \
  https://api.runpod.ai/v2/h8ins1a7nls350/openai/v1/chat/completions \
  -d '{"model":"qwen3.8-27b","messages":[{"role":"user","content":"hi"}],"max_tokens":8,"stream":true}'
```

If that streams instantly but opencode still times out, the config didn't reload — restart
opencode. If it hangs, the worker is cold or wedged: `./scripts/runpod-recover.sh`.
Guarded by `feature_cold_start_timeout` in `models/coding-agent/run_tests.sh`.

### Session stops with `SSE read timed out` after many empty steps

The prompt plus `max_tokens` outgrew the endpoint's `MAX_MODEL_LEN`. Check
`limit.context ≤ MAX_MODEL_LEN − 16384` (see "Context budget"), reinstall with
`./scripts/setup-opencode.sh`, and start a fresh session (`/new`).

### `JSON parsing failed` on large file writes

The model hit `limit.output` mid-tool-call. Do not reduce `limit.output` below `32768`
without re-testing large `write` operations. See `models/coding-agent/README.md`.

### Debugging agent behavior

OpenCode stores sessions in SQLite:

```bash
sqlite3 ~/.local/share/opencode/opencode.db \
  "SELECT type, json_extract(data,'$.toolName') FROM part WHERE session_id='...' LIMIT 20;"
```

See `CLAUDE.md` and `models/coding-agent/README.md` for query examples.

### macOS temp-dir permission gotcha

On macOS, canonicalize temp dirs before opencode tests:

```bash
tmpdir=$(cd "$(mktemp -d)" && pwd -P)
```

`/var/folders/...` symlinks can fail `external_directory` checks against
`/private/var/folders/...`.

## Regression tests

```bash
export RUNPOD_API_KEY=$(cat ~/.config/envman/RUNPOD.key)   # or source RUNPOD.env
cd models/coding-agent
./run_tests.sh
```

Tests hit the live endpoint and invoke the real `opencode` CLI (costs a small amount of
GPU time). Scenarios are documented in `models/coding-agent/features/*.feature`.

## Related docs

- `models/coding-agent/README.md` — model choice, endpoint env vars, known bugs
- `docs/runpod-setup.md` — creating new RunPod endpoints
- `SETUP-GUIDE.md` — legacy pointer to this doc
- `OPENCODE-QWEN-CONFIG.md` — legacy extended-permissions example
