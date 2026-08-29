#!/usr/bin/env bash
# Propagate ONE qwen3.8-27b-q5 context window across every harness that declares it.
#
# The served window (llama-swap `-c`) and the windows the harnesses advertise must
# agree: Claude Code/pi/prime/dsh auto-compact against the declared number, and
# prime --check fails if a declared window exceeds the shim's effective window.
# Raise the shim map FIRST (this script does), then the clients.
#
# Usage: apply_qwen_ctx.sh <ctx> <ctk> <ctv>      e.g. apply_qwen_ctx.sh 229376 q4_0 q4_0
set -euo pipefail
CTX=${1:?ctx}; CTK=${2:?ctk}; CTV=${3:?ctv}
STAMP=$(date +%Y%m%d-%H%M%S)
bk() { cp -a "$1" "$1.bak-$STAMP-pre-ctx$CTX"; }

# 1. llama-swap — the served window itself. Scoped to the qwen3.8-27b-q5 block only.
F=/root/llama-swap/config.yaml; bk $F
python3 - "$F" "$CTX" "$CTK" "$CTV" <<'PY'
import re, sys
path, ctx, ctk, ctv = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
s = open(path).read()
start = s.index('  "qwen3.8-27b-q5":')
end = s.index('  "qwen2.5-vl":')
block = s[start:end]
block = re.sub(r'-c \d+', f'-c {ctx}', block)
block = re.sub(r'--n-predict \d+', f'--n-predict {ctx}', block)
block = re.sub(r'-ctk \S+ -ctv \S+', f'-ctk {ctk} -ctv {ctv}', block)
open(path, 'w').write(s[:start] + block + s[end:])
PY

# 2. cc-compass-shim — the effective window every shim-routed harness is clamped to.
F=/root/cc-compass-shim/.env; bk $F
sed -i -E "s/qwen3\.8-27b-q5:[0-9]+/qwen3.8-27b-q5:$CTX/g" $F
F=/root/cc-compass-shim/docker-compose.yml; bk $F
sed -i -E "s/qwen3\.8-27b-q5:[0-9]+/qwen3.8-27b-q5:$CTX/g" $F

# 3. bebop — CLAUDE_CODE_MAX_CONTEXT_TOKENS for the qwen/qwen3.8/q5 aliases.
F=/root/gpu_rtx_3090/bebop.sh; bk $F
sed -i -E "s/^(    \[(qwen|qwen3\.8|q5)\]=)[0-9]+/\1$CTX/" $F
sed -i -E "s/^(#     bebop qwen \(q5\) +)[0-9]+( -> compacts at +)[0-9]+.*/\1$CTX\2$((CTX-8192-13000))/" $F
# Scoped to the qwen aliases: an unscoped match also rewrites the nemotron/muse comments.
sed -i -E "s/^(    \[(qwen|qwen3\.8|q5)\]=[0-9]+ *# matches llama-swap \`-c )[0-9]+/\1$CTX/" $F
sed -i -E "s/(dense qwen35, -c )[0-9]+/\1$CTX/" $F
F=/root/gpu_rtx_3090/tests/test_bindings.sh; bk $F
python3 /root/gpu_rtx_3090/_ctx_patch_bindings.py "$F" "$CTX" "$CTK"

# 4. prime / pi / dsh — declared contextWindow on both the plain and thinking routes.
for F in /root/.prime/agent/models.json /root/prime-agent/config/models.json.tmpl; do
  # The .tmpl is the VERSIONED source; skipping it regenerates the old window later.
  bk $F
  sed -i -E "s/(\"id\": \"qwen3\.8-27b-q5\"[^}]*\"contextWindow\": )[0-9]+/\1$CTX/g" $F
done
F=/root/.pi/agent/models.json; bk $F
python3 - "$F" "$CTX" <<'PY'
import json, sys
path, ctx = sys.argv[1], int(sys.argv[2])
s = open(path).read()
out, n = [], 0
lines = s.split("\n")
for i, ln in enumerate(lines):
    if '"contextWindow"' in ln and any('"id": "qwen3.8-27b-q5"' in lines[j] for j in range(max(0, i - 6), i)):
        ln = __import__("re").sub(r'("contextWindow":\s*)\d+', r'\g<1>%d' % ctx, ln); n += 1
    out.append(ln)
open(path, "w").write("\n".join(out))
print(f"  pi: {n} contextWindow entries updated")
PY
F=/root/.dsh/settings.yaml; bk $F
python3 - "$F" "$CTX" <<'PY'
import re, sys
path, ctx = sys.argv[1], int(sys.argv[2])
lines = open(path).read().split("\n")
n = 0
for i, ln in enumerate(lines):
    if "contextWindow:" in ln and any("id: qwen3.8-27b-q5" in lines[j] for j in range(max(0, i - 4), i)):
        lines[i] = re.sub(r"(contextWindow:\s*)\d+", r"\g<1>%d" % ctx, ln); n += 1
open(path, "w").write("\n".join(lines))
print(f"  dsh: {n} contextWindow entries updated")
PY

# 5. muse-harness-ab — the benchmark's per-model window (drives AGENT_MAX_CONTEXT_TOKENS).
F=/root/muse-harness-ab/run_ab.py; bk $F
sed -i -E "s/(\"qwen3\.8-27b-q5\": \{\"kind\": \"local\", \"ctx\": )[0-9]+/\1$CTX/" $F

# 6. prime --check fallback default.
F=/root/prime-agent/prime.sh; bk $F
sed -i -E "s/(shim_env\.get\(\"QWEN_CTX\", \")[0-9]+(\"\))/\1$CTX\2/" $F

echo "propagated ctx=$CTX kv=$CTK/$CTV (backups: *.bak-$STAMP-pre-ctx$CTX)"
