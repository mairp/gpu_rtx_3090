#!/usr/bin/env python3
"""Long-prefill + decode throughput probe against a local llama-server.

Sends a ~24k-token prompt and measures prompt-processing (prefill) and decode
rates from llama.cpp's own timings, so the sweep can price the batch flags
(-b/-ub) that buy extra context.
"""
import json, os, time, urllib.request

PORT = os.environ.get("PORT", "5999")
FILLER = ("The quick brown fox jumps over the lazy dog near riverbank 41. " * 8 + "\n") * 420
PROMPT = ("Here is a long document.\n" + FILLER +
          "\nEND OF DOCUMENT. Reply with exactly the word DONE.")
body = json.dumps({"model": "q", "stream": False, "max_tokens": 16,
                   "messages": [{"role": "user", "content": PROMPT}]}).encode()
req = urllib.request.Request(f"http://localhost:{PORT}/v1/chat/completions", body,
                             {"Content-Type": "application/json"})
t0 = time.time()
d = json.load(urllib.request.urlopen(req, timeout=600))
wall = time.time() - t0
u = d.get("usage", {})
t = d.get("timings", {}) or {}
print(f"prompt_tokens={u.get('prompt_tokens')} wall={wall:.1f}s "
      f"pp={t.get('prompt_per_second', 0):.1f}tok/s dec={t.get('predicted_per_second', 0):.1f}tok/s")
