"""Read AirCue JSONL shards in order. Emit timings and counts only.

Pass shards from a single build together. Run again for a different build.
Input events record dispatch, not proof that the requested outcome was met.
"""
import argparse
import json
import math
from collections import Counter, defaultdict
from datetime import datetime
from statistics import median


INPUTS = {
    "input.activate", "input.click", "input.click_element", "input.close", "input.confirm",
    "input.drag", "input.key", "input.media", "input.mouse_down", "input.mouse_up",
    "input.move", "input.scroll", "input.text", "input.search", "input.search.open",
    "input.search.select", "input.search.submit", "input.search.button",
    "input.spotlight", "input.focus.click", "input.autofocus",
}
STAGES = {
    "live.route", "live.begin", "live.early_launch", "live.early_action", "live.handoff",
    "live.fallback", "live.target", "live.dialog", "live.delivered", "live.verified",
    "live.next", "live.missing", "live.incomplete", "live.frame", "live.frame.sent",
    "live.receipt.sent", "live.receipt.ack", "live.receipt.rejected", "live.receipt.skipped",
    "live.receipt.failed", "live.receipt.unconfirmed", "live.job.staged", "live.job.sent",
    "live.job.skipped", "live.job.failed", "live.message.sent", "live.error",
    "live.tool.created", "live.tool.arguments", "live.gate.pause", "live.gate.resume",
    "dualbrain.plan", "dualbrain.review", "dualbrain.replan", "dualbrain.fallback",
    "dualbrain.advise.hit", "dualbrain.rescue_ask", "dualbrain.wait", "dualbrain.expired",
    "dualbrain.ready", "dualbrain.start", "dualbrain.failed",
    "goal.progress", "goal.verified", "goal.unverified", "goal.claim",
    "task.start", "task.end", "live.recover", "live.job.takeover",
    "input.drag.interrupted", "input.click.interrupted", "input.click_element.interrupted",
    "input.confirm.interrupted", "input.move.interrupted", "input.skipped",
    "model", "model.prepare", "model.retry", "model.escalate", "model.fallback", "model.failed",
    "target.preflight", "target.local", "target.recheck", "target.refresh",
    "capture", "verify", "verify.failed", "verify.media", "verify.close",
    "safety.started", "safety.finished", "review", "confirm",
    "webrtc.barge_in", "voice.stop_cmd", "voice.steer", "escape.interrupt",
}


def timestamp(value):
    if not isinstance(value, str):
        raise ValueError("missing timestamp")
    parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    if parsed.tzinfo is None:
        raise ValueError("no timezone")
    return parsed


def elapsed(start, end):
    return round((end - start).total_seconds() * 1000)


def distribution(values):
    ordered = sorted(values)
    return {"n": len(ordered), "p50": round(median(ordered), 1),
            "p95": round(ordered[math.ceil(0.95 * len(ordered)) - 1], 1)}


def summarize(rows):
    counts = Counter()
    times = defaultdict(list)
    turns, tasks, routes, early = {}, {}, {}, {}
    # A legacy route had neither a voice_run nor a turn. Its neighboring
    # dialogue is useful as a diagnostic, never as a matched sample.
    prior_route = None
    for row in rows:
        stage = row.get("stage")
        fields = row.get("live_meta") or {}
        try:
            start, stamp = timestamp(row.get("started")), timestamp(row.get("ended"))
            if stamp < start or not isinstance(stage, str) or not isinstance(fields, dict):
                raise ValueError()
        except (TypeError, ValueError, OverflowError):
            counts["invalid_rows"] += 1
            prior_route = None
            continue
        voice = row.get("voice_run")
        run = row.get("run")
        turn = fields.get("turn")
        if not isinstance(voice, str) or not voice:
            voice = None
        if not isinstance(run, str):
            run = None
        key = (voice, str(turn)) if voice and isinstance(turn, (str, int)) else None
        if stage in STAGES or stage in INPUTS:
            counts[stage] += 1
            duration = row.get("duration_ms")
            if isinstance(duration, (float, int)) and math.isfinite(duration) and duration >= 0:
                times[stage].append(duration)
        if stage in ("live.route", "live.recover"):
            if key:
                routes[key] = (start, stamp)
                prior_route = None
            else:
                prior_route = (voice, start, stamp)
            continue
        if stage in ("live.early_launch", "live.early_action") and key:
            early.setdefault(key, stamp)
        if stage == "live.dialog" and voice:
            # A run is allocated after routing. Match the exact voice turn,
            # then the shared onset anchor before transferring to that run.
            route = routes.pop(key, None)
            inferred = False
            if not route and prior_route:
                old_voice, began, ended = prior_route
                if old_voice in (voice, None) and start <= began <= ended <= stamp:
                    route = (began, ended)
                    inferred = True
            if route and start <= route[0] <= route[1] <= stamp:
                speech_end, decision = route
            else:
                speech_end, decision = None, stamp
            turns[voice, key, start] = (decision, speech_end, inferred)
            prior_route = None
        if stage == "live.begin" and run:
            prior_route = None
            decision, speech_end, inferred = turns.pop((voice, key, start), (None, None, False))
            if decision:
                times["decision_to_start" + ("_legacy" if inferred else "")].append(elapsed(decision, stamp))
            if not speech_end:
                counts["began_without_matched_route"] += 1
            else:
                counts["inferred_route" if inferred else "matched_route"] += 1
            tasks[run] = (start, decision, speech_end, inferred)
            pre = early.pop(key, None)
            if pre and start <= pre <= stamp:
                first_input(times, tasks.pop(run), pre)
        if stage in INPUTS and run in tasks:
            first_input(times, tasks.pop(run), stamp)
        if stage == "task.end":
            prior_route = None
            if run in tasks:
                counts["ended_without_recorded_input"] += 1
                tasks.pop(run)
            state = fields.get("state")
            if state in ("completed", "failed", "question", "stopped"):
                counts["reported_" + state] += 1
    return {"events": dict(counts), "milliseconds": {k: distribution(v) for k, v in times.items()}}


def first_input(times, turn, stamp):
    onset, decision, speech_end, inferred = turn
    for key, start in (("speech_start", onset), ("decision", decision), ("speech_end_event", speech_end)):
        if start:
            suffix = "_legacy" if inferred and key != "speech_start" else ""
            times[key + "_to_first_input_end" + suffix].append(elapsed(start, stamp))


def read(paths):
    for path in paths:
        with open(path, encoding="utf-8") as stream:
            for line in stream:
                try:
                    event = json.loads(line)
                except json.JSONDecodeError:
                    event = {}
                yield event if isinstance(event, dict) else {}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("logs", nargs="+")
    print(json.dumps(summarize(read(parser.parse_args().logs)), indent=2, sort_keys=True))
