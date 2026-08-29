#!/usr/bin/env python3
"""Retarget the bebop binding test's qwen-window assertion at a new served -c."""
import re, sys
path, ctx, ctk = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(path).read()
s = re.sub(r'# q5 is VRAM-capped at -c \d+[^\n]*',
           f'# q5 is VRAM-capped at -c {ctx} ({ctk} KV); the declared window must not drift above the served one.', s)
s = re.sub(r'assert "qwen window matches the served -c \d+"', f'assert "qwen window matches the served -c {ctx}"', s)
s = re.sub(r"(\^    \\\[qwen\\\]=)\d+", r"\g<1>" + ctx, s)
open(path, 'w').write(s)
print(f"  test_bindings: qwen window assertion retargeted at {ctx}")
