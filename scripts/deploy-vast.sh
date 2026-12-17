#!/usr/bin/env bash
# Deploy the fleet's vLLM models to vast.ai Serverless (endpoint + workergroup).
# Mirrors deploy-fleet.sh (RunPod). DRY RUN by default: prints payloads, calls nothing.
# Requires: jq, curl. For --apply / verify: VAST_API_KEY (env or ~/.config/envman/VAST.env).
#
# UNVERIFIED against a live account (docs-derived, see docs/vast-setup.md):
#   - the vLLM image / PyWorker wiring (set VAST_VLLM_IMAGE, or VAST_TEMPLATE_HASH to reuse a template)
#   - whether the image auto-starts its own vllm (port clash with our onstart) and has `vllm` on PATH
#   - gpu_name spellings and gpu_ram units
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
API="https://console.vast.ai/api/v0"
OPENAI_BASE="https://openai.vast.ai"
[ -f "$HOME/.config/envman/VAST.env" ] && . "$HOME/.config/envman/VAST.env"
VAST_VLLM_IMAGE="${VAST_VLLM_IMAGE:-}"        # required unless VAST_TEMPLATE_HASH is set
VAST_TEMPLATE_HASH="${VAST_TEMPLATE_HASH:-}"  # reuse an existing template (hash_id, or numeric template id)
APPLY=0

auth() { curl -sS -H "Authorization: Bearer $VAST_API_KEY" -H "Content-Type: application/json" "$@"; }
cfg() { echo "$ROOT/models/$1/vast-serverless.json"; }

template_payload() {  # $1 = model dir
  # Own template: onstart runs `vllm serve` directly (port 18000 + log path are what PyWorker expects),
  # so every flag in vast-serverless.json is passed verbatim instead of going through VLLM_ARGS.
  local f; f=$(cfg "$1")
  jq -c --arg image "$VAST_VLLM_IMAGE" '{
    name: ("fleet-" + .endpoint_name),
    image: $image,
    env: "-p 18000:18000",
    onstart: ("mkdir -p /var/log/portal\nnohup vllm serve "
      + (([.model, "--host", "127.0.0.1", "--port", "18000", "--served-model-name", .served_model_name] + .vllm_args)
         | map(@sh) | join(" "))
      + " >> /var/log/portal/vllm.log 2>&1 &\n"),
    runtype: "ssh", ssh_direct: true,
    recommended_disk_space: .disk_gb,
    private: true
  }' "$f"
}
endpoint_payload() { jq -c '.endpoint + {endpoint_name: .endpoint_name, endpoint_state: "active"}' "$(cfg "$1")"; }
workergroup_payload() {  # $1 = model dir, $2 = template hash
  jq -c --arg h "$2" '{endpoint_name: .endpoint_name,
    (if ($h|test("^[0-9]+$")) then "template_id" else "template_hash" end): (if ($h|test("^[0-9]+$")) then ($h|tonumber) else $h end),
    search_params: (.search_params | tojson), gpu_ram: 48}' "$(cfg "$1")"
}

call() {  # $1 label, $2 method path, $3 payload
  echo "--- $1: POST $2" >&2; echo "$3" | jq . >&2
  [ "$APPLY" = 1 ] || return 0
  auth -X POST "$API/$2" -d "$3" | tee >(cat >&2)
}

deploy_model() {
  local m="$1" hash="$VAST_TEMPLATE_HASH" resp
  [ -f "$(cfg "$m")" ] || { echo "unknown model dir: $m" >&2; exit 1; }
  echo "=== vast deploy: $m (apply=$APPLY) ==="
  if [ -z "$hash" ]; then
    [ -n "$VAST_VLLM_IMAGE" ] || { echo "Set VAST_VLLM_IMAGE or VAST_TEMPLATE_HASH" >&2; exit 1; }
    if [ "$APPLY" = 1 ]; then
      resp=$(call template "template" "$(template_payload "$m")" 2>/dev/null)
      hash=$(echo "$resp" | jq -er '.template.hash_id') || { echo "template creation failed: $resp" >&2; exit 1; }
    else call template "template" "$(template_payload "$m")"; hash="<template_hash>"; fi
  fi
  call endpoint "endptjobs" "$(endpoint_payload "$m")"
  call workergroup "workergroups" "$(workergroup_payload "$m" "$hash")"
}

smoke() {  # $1 model dir
  local name model; name=$(jq -r .endpoint_name "$(cfg "$1")"); model=$(jq -r .served_model_name "$(cfg "$1")")
  local extra=',"chat_template_kwargs":{"enable_thinking":false}'
  curl -sS --max-time 900 "$OPENAI_BASE/$name/v1/chat/completions" \
    -H "Authorization: Bearer $VAST_API_KEY" -H "Content-Type: application/json" \
    -d "{\"model\":\"$model\",\"messages\":[{\"role\":\"user\",\"content\":\"Reply with exactly: pong\"}],\"max_tokens\":20$extra}" \
    | jq -r '.choices[0].message.content // .'
}

usage() { cat <<U
Usage: $(basename "$0") [--apply] <coding|chat-heretic|all|verify>
  Default is a dry run (prints payloads). --apply calls the vast.ai API (needs VAST_API_KEY).
  Env: VAST_VLLM_IMAGE, VAST_TEMPLATE_HASH
U
}

[ "${1:-}" = "--apply" ] && { APPLY=1; shift; }
if [ "$APPLY" = 1 ] || [ "${1:-}" = verify ]; then
  [ -n "${VAST_API_KEY:-}" ] || { echo "VAST_API_KEY not set (export it or put it in ~/.config/envman/VAST.env)" >&2; exit 1; }
fi
case "${1:-}" in
  coding) deploy_model coding-agent ;;
  chat-heretic) deploy_model chat-heretic ;;
  all) deploy_model coding-agent; deploy_model chat-heretic ;;
  verify) smoke coding-agent; smoke chat-heretic ;;
  *) usage; exit 1 ;;
esac
