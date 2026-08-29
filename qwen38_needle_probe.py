#!/usr/bin/env python3
"""Needle-in-a-haystack recall probe for the local qwen3.8 route.

Builds a filler document of a requested token length, hides a unique fact at
several depths, and asks the model to retrieve each one. Used to price KV-cache
quantisation (q8_0 vs q5_1 vs q4_0) against the extra context it buys.

Usage: PORT=5999 qwen38_needle_probe.py <approx_tokens> [depth ...]
"""
import json, os, sys, time, urllib.request

PORT = os.environ.get("PORT", "5999")
TARGET = int(sys.argv[1]) if len(sys.argv) > 1 else 96000
DEPTHS = [float(d) for d in sys.argv[2:]] or [0.1, 0.5, 0.9]
# ~10 tokens per line of filler; each line is numbered so the model cannot cheat
# by position alone.
LINE = "Log entry {i:06d}: routine telemetry sample, no anomaly detected here.\n"
NEEDLES = {
    0.1: ("The maintenance passphrase for rack A7 is velvet-otter-1174.",
          "What is the maintenance passphrase for rack A7?", "velvet-otter-1174"),
    0.5: ("The calibration constant for sensor QX-9 is 0.00382 volts per kelvin.",
          "What is the calibration constant for sensor QX-9?", "0.00382"),
    0.9: ("The emergency contact for the Helsinki site is extension 5591.",
          "What is the emergency contact extension for the Helsinki site?", "5591"),
}

def ask(prompt, question):
    body = json.dumps({"model": "q", "stream": False, "max_tokens": 64, "temperature": 0.0,
                       "messages": [{"role": "user",
                                     "content": prompt + "\n\nEND OF LOG.\n" + question +
                                     " Answer with the value only."}]}).encode()
    req = urllib.request.Request(f"http://localhost:{PORT}/v1/chat/completions", body,
                                 {"Content-Type": "application/json"})
    t0 = time.time()
    d = json.load(urllib.request.urlopen(req, timeout=1800))
    return (d["choices"][0]["message"]["content"].strip(),
            d.get("usage", {}).get("prompt_tokens", 0), time.time() - t0)

# Measured on this GGUF: the filler line tokenises to 20.0 tokens, so TARGET is
# the real prompt length, not an estimate.
n_lines = max(1, TARGET // 20)
passed = total = 0
for depth in DEPTHS:
    fact, question, expect = NEEDLES[depth]
    lines = [LINE.format(i=i) for i in range(n_lines)]
    lines[int(n_lines * depth)] = fact + "\n"
    got, ptok, secs = ask("".join(lines), question)
    ok = expect.lower() in got.lower()
    passed += ok; total += 1
    print(f"depth={depth:<4} prompt_tokens={ptok:<7} {secs:6.1f}s "
          f"{'PASS' if ok else 'FAIL'} expect={expect!r} got={got[:70]!r}")
print(f"NEEDLE_RESULT target={TARGET} passed={passed}/{total}")
