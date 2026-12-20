"""Summarize fixture trials without model-generated content or secrets."""
from collections import defaultdict
from statistics import median
import json,sys
groups=defaultdict(list)
for path in sys.argv[1:]:
    for line in open(path,encoding="utf-8"):
        row=json.loads(line)
        groups[(row["model"],row["mode"],row["forced"])].append(row)
for key,rows in sorted(groups.items()):
    hits=[r for r in rows if r["result"]=="hit"]
    times=[r["final_ms"] for r in hits]
    first=[r["first_ms"] for r in hits]
    print(*key, "ok", len(times), "/",len(rows),"median", median(times) if times else "-", "first", median(first) if first else "-", "reasoning", sum(int(r["reasoning_chunks"]>0 or r["reasoning_tokens"]>0) for r in rows), "all",[r["elapsed_ms"] for r in rows])
