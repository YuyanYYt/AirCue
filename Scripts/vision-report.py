#!/usr/bin/env python3
"""Summarize synthetic model runs, including format errors in denominators."""
import argparse
import json
import statistics
from collections import defaultdict
from pathlib import Path


def summarize(files):
    groups = defaultdict(list)
    for path in files:
        for line in path.read_text(encoding="utf-8").splitlines():
            if not line.strip():
                continue
            row = json.loads(line)
            flow = "verified" in row
            fmt = row.get("format") if flow else {"off": "tools"}.get(row["mode"], row["mode"])
            scene = row.get("scene", "").split("-")[0]
            category = ("流程" if flow else "初筛" if not row.get("width") else
                        "基础" if scene in {"play", "search", "contact", "send"} else "易混淆")
            width = row.get("width", "练习场" if flow else "原图")
            groups[(category, str(width), fmt, row["model"])].append(row)
    for group, records in sorted(groups.items()):
        ms = [r.get("total_ms", r.get("ms")) for r in records]
        count = sum(bool(r.get("verified", r.get("hit"))) for r in records)
        errors = sum(r.get("error") == "format" for r in records)
        retries = sum(r.get("retry", 0) for r in records)
        yield (*group, f"{count}/{len(records)}", f"{statistics.median(ms):.1f}",
               f"{max(ms):.1f}", str(errors), str(retries))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("files", type=Path, nargs="+", help="SceneBench or LivePractice JSONL")
    args = parser.parse_args()
    print("类别\t宽度\t格式\t模型\t成功\t中位毫秒\t最大毫秒\t格式错误\t重试")
    for row in summarize(dict.fromkeys(args.files)):
        print("\t".join(row))
