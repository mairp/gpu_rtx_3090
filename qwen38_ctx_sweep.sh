#!/usr/bin/env bash
# Empirical VRAM sweep for Qwen3.8-27B UD-Q5_K_XL on the RTX 3090 (24 GiB).
# Loads a standalone llama-server per candidate (-c / KV-quant combo), records the
# server's own buffer accounting plus peak nvidia-smi VRAM, runs a real generation,
# then tears the container down. llama-swap must be idle (GET :8081/unload) first.
# Usage: qwen38_ctx_sweep.sh "<ctk> <ctv> <ctx> [extra flags]" ...
set -u
IMG=ghcr.io/mostlygeek/llama-swap:cuda
MODEL=/models/Qwen3.8-27B-UD-Q5_K_XL.gguf
PORT=5999
OUT=${OUT:-/root/gpu_rtx_3090/qwen38_ctx_sweep.log}
run_case() {
  local ctk=$1 ctv=$2 ctx=$3; shift 3; local extra="$*"
  docker rm -f ctxprobe >/dev/null 2>&1
  echo "=== CASE ctk=$ctk ctv=$ctv ctx=$ctx extra='$extra' ===" | tee -a "$OUT"
  docker run -d --name ctxprobe --gpus all -v /root/models:/models -p 127.0.0.1:$PORT:$PORT \
    --entrypoint /app/llama-server "$IMG" --host 0.0.0.0 --port $PORT -m "$MODEL" \
    -ngl 99 -fa on -c "$ctx" --parallel 1 --jinja --n-predict 256 \
    -ctk "$ctk" -ctv "$ctv" --temp 1.0 --top-p 0.95 --top-k 20 --reasoning off --metrics $extra >/dev/null 2>&1
  local peak=0 ok=0
  for i in $(seq 1 300); do
    local u; u=$(nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits 2>/dev/null)
    [ -n "$u" ] && [ "$u" -gt "$peak" ] && peak=$u
    if curl -sf -m 2 localhost:$PORT/health >/dev/null 2>&1; then ok=1; break; fi
    docker ps --format '{{.Names}}' | grep -q '^ctxprobe$' || break
    sleep 1
  done
  if [ "$ok" != 1 ]; then
    echo "RESULT ctx=$ctx ctk=$ctk ctv=$ctv STATUS=FAILED_TO_LOAD peak=${peak}MiB" | tee -a "$OUT"
    docker logs ctxprobe 2>&1 | tail -25 | tee -a "$OUT"; docker rm -f ctxprobe >/dev/null 2>&1; return 1
  fi
  local resp tps
  resp=$(curl -s -m 180 localhost:$PORT/v1/chat/completions -H 'Content-Type: application/json' \
    -d '{"model":"q","messages":[{"role":"user","content":"Reply with exactly: OK-CTXPROBE. Then count 1 to 20."}],"max_tokens":128,"stream":false}')
  # long-prefill throughput probe (~24k tokens of filler) — measures the cost of the batch flags
  local perf
  perf=$(PORT=$PORT python3 /root/gpu_rtx_3090/qwen38_prefill_probe.py 2>&1 | tail -1)
  for i in $(seq 1 20); do local u; u=$(nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits); [ "$u" -gt "$peak" ] && peak=$u; sleep 0.2; done
  tps=$(printf '%s' "$resp" | python3 -c "import json,sys;d=json.load(sys.stdin);u=d.get('usage',{});print(u.get('completion_tokens','?'))" 2>/dev/null)
  local gen; gen=$(printf '%s' "$resp" | python3 -c "import json,sys;print(json.load(sys.stdin)['choices'][0]['message']['content'][:60].replace(chr(10),' '))" 2>/dev/null)
  {
    docker logs ctxprobe 2>&1 | grep -iE "model buffer size|KV self size|compute buffer size|n_ctx +=|kv_unified|CPU buffer size|load time" | sed 's/^/  LOG: /'
    echo "RESULT ctx=$ctx ctk=$ctk ctv=$ctv STATUS=OK peak=${peak}MiB gen_tokens=$tps perf=[$perf] out='$gen'"
  } | tee -a "$OUT"
  docker rm -f ctxprobe >/dev/null 2>&1; sleep 3
}
for spec in "$@"; do run_case $spec; done
