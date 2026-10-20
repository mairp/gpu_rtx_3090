#!/usr/bin/env bash
# Regression guard for the H1 cpu-fallback predicate across both serving engines
# (SPEC-16.2 A2): a healthy vLLM load must NOT read as cpu-fallback.
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib.sh
source "$REPO/lib.sh"

READY='{"running":[{"model":"m","state":"ready"}]}'
fail=0
# expect <want: fallback|healthy> <label> <vram> <compute apps>
expect() {
  local want=$1 label=$2 got
  if LLAMA_SWAP_RUNNING_OVERRIDE=$READY VRAM_USED_OVERRIDE=$3 COMPUTE_APPS_OVERRIDE=$4 gpu_cpu_fallback
  then got=fallback; else got=healthy; fi
  [[ $got == "$want" ]] || { echo "FAIL: $label: want $want, got $got" >&2; fail=1; }
}

expect healthy  "llama.cpp resident"           18186 '/app/llama-server'
expect healthy  "vLLM resident (EngineCore)"   22652 'VLLM::EngineCore'
expect healthy  "vLLM resident (worker)"       22652 $'python3\nVLLM::Worker_TP0'
expect fallback "ready, VRAM below floor"      1     '/app/llama-server'
expect fallback "ready, no engine on the GPU"  22652 ''
expect fallback "ready, unknown process only"  22652 'python3'

LLAMA_SWAP_RUNNING_OVERRIDE='{"running":[]}' VRAM_USED_OVERRIDE=1 COMPUTE_APPS_OVERRIDE='' gpu_cpu_fallback \
  && { echo "FAIL: nothing ready must not read as cpu-fallback" >&2; fail=1; }

printf '%s\n' "${GPU_CONTAINERS[@]}" | grep -qx vllm-nemotron \
  || { echo "FAIL: vllm-nemotron missing from GPU_CONTAINERS (shutdown drain)" >&2; fail=1; }

[[ $fail == 0 ]] && echo "PASS: cpu-fallback predicate recognises llama.cpp and vLLM; vllm-nemotron is drained"
exit $fail
