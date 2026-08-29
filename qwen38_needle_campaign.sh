#!/usr/bin/env bash
# Quality campaign: for each surviving (KV-quant, -c) candidate from the VRAM sweep,
# load the model standalone and run needle-in-a-haystack recall at a common length
# (comparable across candidates) and near that candidate's own ceiling.
# llama-swap must be stopped. Usage: qwen38_needle_campaign.sh "<ctk> <ctv> <ctx> <len1> [len2]" ...
set -u
IMG=ghcr.io/mostlygeek/llama-swap:cuda
MODEL=/models/Qwen3.8-27B-UD-Q5_K_XL.gguf
PORT=5999
OUT=${OUT:-/root/gpu_rtx_3090/qwen38_needle_campaign.log}
for spec in "$@"; do
  set -- $spec; ctk=$1 ctv=$2 ctx=$3; shift 3; lens="$*"
  echo "=== CANDIDATE ctk=$ctk ctv=$ctv ctx=$ctx lengths='$lens' ===" | tee -a "$OUT"
  docker rm -f ctxprobe >/dev/null 2>&1
  docker run -d --name ctxprobe --gpus all -v /root/models:/models -p 127.0.0.1:$PORT:$PORT \
    --entrypoint /app/llama-server "$IMG" --host 0.0.0.0 --port $PORT -m "$MODEL" \
    -ngl 99 -fa on -c "$ctx" --parallel 1 --jinja --n-predict 4096 \
    -ctk "$ctk" -ctv "$ctv" --temp 1.0 --top-p 0.95 --top-k 20 --reasoning off --metrics >/dev/null 2>&1
  ok=0
  for i in $(seq 1 300); do curl -sf -m 2 localhost:$PORT/health >/dev/null 2>&1 && { ok=1; break; }; sleep 1; done
  if [ "$ok" != 1 ]; then echo "  LOAD FAILED" | tee -a "$OUT"; docker rm -f ctxprobe >/dev/null 2>&1; continue; fi
  for len in $lens; do
    echo "  -- length $len --" | tee -a "$OUT"
    PORT=$PORT timeout 3600 python3 /root/gpu_rtx_3090/qwen38_needle_probe.py "$len" 2>&1 | sed 's/^/  /' | tee -a "$OUT"
  done
  docker rm -f ctxprobe >/dev/null 2>&1; sleep 3
done
