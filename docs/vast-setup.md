# Running the fleet on vast.ai Serverless

Created using Anthropic Claude. Internal draft: keep it internal until a human has reviewed and verified it.

`scripts/deploy-vast.sh` mirrors `deploy-fleet.sh` for [vast.ai Serverless](https://docs.vast.ai/guides/serverless/index.md).
Covers `coding-agent` and `chat-heretic`. Each has `models/<purpose>/vast-serverless.json`, the vast
counterpart of `endpoint-scaling.json`. It is a **dry run by default**; nothing has been deployed or tested live.

## Setting mapping (RunPod -> vast)

| RunPod | vast.ai |
|---|---|
| `workersMin 0` | `min_load 0`, `cold_workers 0`, `min_cold_load 0` |
| `workersMax 1` | `max_workers 1` |
| `idleTimeout` | `inactivity_timeout` (seconds) |
| `scalerValue` (QUEUE_DELAY) | `target_queue_time` |
| `executionTimeoutMs`, `flashboot` | no equivalent |
| `gpuTypeIds` L40/L40S/A6000 | workergroup `search_params` (`gpu_name`, `gpu_ram >= 46000` MB) |
| template env (`MODEL_NAME`, parsers, ...) | own template; `onstart` runs `vllm serve` with the flags from `vast-serverless.json` |
| `https://api.runpod.ai/v2/<id>/openai/v1` | `https://openai.vast.ai/<endpoint_name>/v1` (vast API key as bearer) |

## Usage
```bash
echo 'export VAST_API_KEY="..."' > ~/.config/envman/VAST.env   # never commit or paste keys in chat
export VAST_VLLM_IMAGE=vastai/vllm:<tag>    # pin a tag, avoid nightly; or VAST_TEMPLATE_HASH=<existing template>
./scripts/deploy-vast.sh all                # dry run
./scripts/deploy-vast.sh --apply coding     # create template + endpoint + workergroup
./scripts/deploy-vast.sh verify             # "pong" smoke test
```

## Unverified (check on a test endpoint before relying on it)
- Official vLLM template image, and whether `VLLM_ARGS` accepts arbitrary flags (`--speculative-config`,
  `--language-model-only`, `--reasoning-parser`, ...). If not, use a custom image/PyWorker.
- `gpu_name` spellings (`L40S`, `RTX_A6000`, `A100_*`) and `gpu_ram` units (MB in filters, GB on workergroup).
- Quoting of JSON flags inside the `env` string. Inspect the payload before `--apply`.
- vast's OpenAI proxy lists no vision/embeddings; tool calls work, but `parallel_tool_calls` is unsupported.
- Cold start re-downloads 31-62 GB weights per worker, as on RunPod; `cold_workers 0` makes that worst-case.

## Findings from reading vast's public docs/PyWorker source (2026-12-17)
- The code that turns `MODEL_NAME`/`VLLM_ARGS` into a `vllm serve` command is **not public**; whether arbitrary flags
  work (speculative-config, language-model-only, parsers) cannot be confirmed from docs. Treat the official template as
  unable to run our flag set until tested.
- PyWorker proxies to `127.0.0.1:18000` and treats the log line `Application startup complete.` in
  `/var/log/portal/vllm.log` as ready. A custom image/onstart must run `vllm serve --port 18000` and log there.
- Template env values are literal (no shell expansion) and are cut at the first `#` for some readers.
- `vastai/vllm` exists on Docker Hub (tag e.g. `nightly-2026-12-09-cuda-13.2`) but nothing says the serverless template uses it.
- `gpu_name`: docs examples use underscores (`RTX_4090`); vast's cached GPU list uses spaces (`RTX A6000`, `L40S`, `A100 SXM4`). Verify with `vastai search offers`.
- `workergroup.gpu_ram` is GB; offer-filter `gpu_ram` is MB. No `test_workers` field is documented.
- Recommended path: own template on `vastai/vllm` (or a custom image) with `onstart` running `vllm serve` on port 18000.
- `deploy-vast.sh` now builds its own template (`onstart` -> `vllm serve --host 127.0.0.1 --port 18000`, log to `/var/log/portal/vllm.log`). Unverified: whether `vastai/vllm` auto-starts its own vllm (port clash) and puts `vllm` on PATH; check on a trial worker.
- **Verified 2026-12-17 against live offers:** `gpu_name` uses spaces (`RTX A6000`, `L40S`, `A100 SXM4`), offer-filter `gpu_ram` is MB (L40/L40S = 46068). Our filters match L40/L40S/RTX A6000 (16 offers) for coding-agent, plus A100s for chat-heretic. Cheapest 48GB offers ~$0.40-0.60/hr.
