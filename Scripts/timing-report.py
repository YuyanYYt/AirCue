#!/usr/bin/env python3
"""Read CptDive timing records without opening the database or credentials."""
import argparse
import json
from datetime import datetime
from pathlib import Path

LOGS = Path.home() / 'Library/Application Support/CptDive/Logs'


def stamp(s):
    return datetime.fromisoformat(s.replace('Z', '+00:00')).astimezone().strftime('%H:%M:%S.%f')[:-3]


def point(r, key):
    p = r.get(key)
    return '—' if not p else f"({p['x']:.2f},{p['y']:.2f})"


def read(path):
    # A live process may be partway through writing its last line.
    with path.open('r', encoding='utf-8') as f:
        for line in f:
            try:
                r = json.loads(line)
            except json.JSONDecodeError:
                continue
            if isinstance(r, dict) and all(k in r for k in ('run', 'stage', 'started', 'ended', 'duration_ms')):
                yield r


def tasks(paths, prefix, limit):
    found = []
    for path in paths:
        groups = {}
        for r in read(path):
            if prefix and not r['run'].lower().startswith(prefix):
                continue
            if r.get('mode') == 'voice':
                continue
            groups.setdefault(r['run'], []).append(r)
        for rows in reversed(list(groups.values())):
            found.append((path, rows))
            if len(found) == limit:
                return found
    return found


def summarize(rows):
    start = rows[0]
    end = next((r for r in reversed(rows) if r['stage'] == 'task.end'), None)
    total = f"{end['duration_ms']/1000:.3f}s" if end else '—'
    result = end.get('outcome', '').partition(' · ')[0] if end else '缺少结束记录'
    model = [r['duration_ms'] for r in rows if r['stage'] in ('model', 'model.failed')]
    queued = next((r['duration_ms'] for r in rows if r['stage'] == 'voice.dequeue'), None)
    queue = f"排队 {queued:.1f}ms  " if queued is not None else ''
    apps = list(dict.fromkeys(r['bundle'] for r in rows if r.get('bundle')))
    actions = [r for r in rows if r['stage'].startswith('input.') and not r['stage'].endswith(('.failed', '.skipped')) and r['stage'] not in ('input.wait','input.inspect')]
    clicks = sum(r['stage'] in ('input.click','input.click_element') for r in actions)
    return (f"{stamp(start['started'])}  {start['run'][:8]}  {result}  {total}  {queue}"
            f"规划 {len(model)} 轮 {sum(model):.0f}ms  点击 {clicks}  {' → '.join(apps)}")


def detail(r):
    route = ('  '+r['input_route']) if r.get('input_route') else ''
    delta = f"  画面差异 {r['changed_ratio']:.2%}" if 'changed_ratio' in r else ''
    coords = ''
    if r.get('target_pt') or r['stage'].startswith('input.'):
        coords = (f"  目标 {point(r,'target_pt')}  系统鼠标 {point(r,'mouse_before_pt')} → {point(r,'mouse_after_pt')}")
    return (f"  {stamp(r['started'])}—{stamp(r['ended'])}  {r['duration_ms']:9.3f}ms  "
            f"{r['stage']}{route}  {r.get('outcome','')}{delta}{coords}")


def main():
    parser = argparse.ArgumentParser(description='查看本机 CptDive 任务耗时与操作回执。默认输出最近五条任务。')
    parser.add_argument('--file', type=Path, help='指定一个 JSONL 日志')
    parser.add_argument('--steps', action='store_true', help='逐步打印本机时间、结果、指针与命中位置')
    parser.add_argument('--run', default='', help='任务编号或其前缀')
    parser.add_argument('--limit', type=int, default=5, help='显示最近 N 条任务')
    opts = parser.parse_args()
    if opts.limit < 1:
        parser.error('条数应大于零')
    paths = [opts.file] if opts.file else sorted(LOGS.glob('CptDive-*.jsonl'), reverse=True)
    found = tasks(paths, opts.run.strip().lower(), opts.limit)
    if not found:
        print('未找到匹配的任务记录。')
    last = None
    for path, rows in found:
        if path != last:
            print(path.name)
            last = path
        print(summarize(rows))
        if opts.steps:
            for r in rows:
                print(detail(r))


if __name__ == '__main__':
    main()
