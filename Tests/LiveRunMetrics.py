r"""Summarize ordered local AirCue JSONL shards without printing IDs or content.

    python3 Tests/LiveRunMetrics.py current-*.jsonl
    python3 Tests/LiveRunMetrics.py current-*.jsonl --labels current.json \
        --baseline old-*.jsonl --baseline-labels old.json

Use the same scenarios and acceptance criteria for both builds. Each optional
JSON file maps task.start run IDs to independently judged outcomes, e.g.
{"run-id": {"long": true, "success": false, "met": 2, "total": 3}}.
Mark long scenarios in advance to include early failures. All fields are
optional except that met and total go together. Missing judgments stay unknown.

tasks counts distinct non-practice starts. long_tasks includes only long=true.
Success rate divides successes by runs with a success judgment, even if a
crash lost task.end. False completion rate divides failed judgments on reported
completions by judged reported completions. Requirement coverage pools met/total.
Rates are fractions. Empty samples yield null. Successful runtime uses task.end
duration_ms, excluding queue time. P50 is the median and P95 uses nearest rank.
Per-task counts use ended runs only. model_calls_per_task counts model.call
events on runs marked planner_calls=tracked, including retries and reviews.
Advisory starts are separate. Legacy model events include local continuations.
Image counts cover only planner calls with known images.
Live queue wait joins live.queued to task.start via live.begin.request_id.
An unmatched queue event may be pending, cancelled or outside the log window.
"""
import argparse
import json
import math
from collections import Counter, defaultdict
from dataclasses import dataclass, field
from datetime import datetime
from statistics import median


INPUTS = {
    "input.activate", "input.click", "input.click_element", "input.close", "input.confirm",
    "input.drag", "input.stroke", "input.shell", "input.key", "input.media",
    "input.mouse_down", "input.mouse_up", "input.move", "input.scroll", "input.text",
    "input.search", "input.search.open", "input.search.select", "input.search.submit",
    "input.search.button", "input.spotlight", "input.focus.click", "input.autofocus",
}
STAGES = {
    "live.route", "live.begin", "live.early_launch", "live.early_action", "live.handoff",
    "live.fallback", "live.target", "live.dialog", "live.delivered", "live.verified",
    "live.next", "live.missing", "live.incomplete", "live.frame", "live.frame.sent",
    "live.receipt.sent", "live.receipt.ack", "live.receipt.rejected", "live.receipt.skipped",
    "live.receipt.failed", "live.receipt.unconfirmed", "live.job.staged", "live.job.sent",
    "live.job.skipped", "live.job.failed", "live.message.sent", "live.error",
    "live.tool.created", "live.tool.arguments", "live.gate.pause", "live.gate.resume",
    "live.gate.deferred_freeze",
    "ulb.arbiter", "ulb.preempt", "ulb.gate.deferred_freeze",
    "reflect.post_burst", "reflect.post_burst.failed", "budget.expand",
    "dualbrain.plan", "dualbrain.review", "dualbrain.replan", "dualbrain.fallback",
    "dualbrain.advise.hit", "dualbrain.rescue_ask", "dualbrain.wait", "dualbrain.expired",
    "dualbrain.ready", "dualbrain.start", "dualbrain.failed",
    "goal.progress", "goal.verified", "goal.unverified", "goal.claim", "goal.ambient_ignored",
    "task.start", "task.end", "live.recover", "live.job.takeover",
    "live.queued", "voice.dequeue", "model.call", "model.expired", "goal.review",
    "goal.review.expired", "task.extended", "task.limit", "batch.next", "batch.expired",
    "voice.aside", "voice.queue.full",
    "input.drag.interrupted", "input.stroke.interrupted", "input.click.interrupted",
    "input.click_element.interrupted", "input.confirm.interrupted", "input.move.interrupted",
    "input.skipped",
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
    if not ordered:
        return {"n": 0, "p50": None, "p95": None}
    return {"n": len(ordered), "p50": round(median(ordered), 1),
            "p95": round(ordered[math.ceil(0.95 * len(ordered)) - 1], 1)}


def counts_per_sample(values):
    values = list(values)
    total = sum(values) if values else None
    return {**distribution(values), "total": total,
            "mean": round(total / len(values), 3) if values else None}


def validate_labels(labels):
    if not isinstance(labels, dict):
        raise ValueError("expected a JSON object keyed by run ID")
    for run, item in labels.items():
        if not isinstance(run, str) or not run.strip() or not isinstance(item, dict):
            raise ValueError("invalid run label")
        if set(item) - {"success", "long", "met", "total"}:
            raise ValueError("unexpected label field")
        for name in ("success", "long"):
            if name in item and not isinstance(item[name], bool):
                raise ValueError("success and long must be booleans")
        if "met" in item or "total" in item:
            met, total = item.get("met"), item.get("total")
            if type(met) is not int or type(total) is not int or total <= 0 or not 0 <= met <= total:
                raise ValueError("require integer counts with 0 <= met <= total and total > 0")


@dataclass
class Run:
    start: datetime
    label: dict
    tracked: bool
    runtime: float = None
    reported_completed: bool = False
    counts: Counter = field(default_factory=Counter)
    images: list = field(default_factory=list)

    def record(self, stage, fields, duration, stamp):
        if self.runtime is not None:
            return
        if stage == "task.end" and stamp >= self.start:
            self.runtime = duration if duration is not None else elapsed(self.start, stamp)
            self.reported_completed = fields.get("state") == "completed"
        elif stage in ("model", "model.retry", "dualbrain.start"):
            self.counts[stage] += 1
        elif stage == "model.call":
            self.counts[stage] += 1
            role = fields.get("role")
            if role in ("planner", "review"):
                self.counts[role] += 1
            if role == "planner":
                value = fields.get("images")
                if isinstance(value, str) and value.isdecimal() and len(value) <= 6:
                    value = int(value)
                if type(value) is int and 0 <= value < 2**31:
                    self.images.append(value)


def rate(numerator, denominator):
    return round(numerator / denominator, 6) if denominator else None


def task_summary(runs):
    judged = [r for r in runs if "success" in r.label]
    successes = [r for r in judged if r.label["success"]]
    claims = [r for r in judged if r.reported_completed]
    false_claims = sum(not r.label["success"] for r in claims)
    criteria = [r.label for r in runs if "total" in r.label]
    met = sum(c["met"] for c in criteria)
    total = sum(c["total"] for c in criteria)
    ended = [r for r in runs if r.runtime is not None]
    tracked = [r for r in ended if r.tracked]
    return {
        "started": len(runs), "ended": len(ended),
        "unknown_length": sum("long" not in r.label for r in runs),
        "judged": len(judged), "unjudged": len(runs) - len(judged),
        "successes": len(successes) if judged else None,
        "success_rate": rate(len(successes), len(judged)),
        "reported_completed": sum(r.reported_completed for r in runs),
        "judged_reported_completed": len(claims),
        "false_completions": false_claims if claims else None,
        "false_completion_rate": rate(false_claims, len(claims)),
        "requirements": {"n": len(criteria), "met": met if criteria else None,
                         "total": total if criteria else None, "coverage": rate(met, total)},
        "successful_runtime_ms": distribution(r.runtime for r in successes if r.runtime is not None),
        "model_events_per_task": counts_per_sample(r.counts["model"] for r in ended),
        "model_retries_per_task": counts_per_sample(r.counts["model.retry"] for r in ended),
        "advisory_starts_per_task": counts_per_sample(r.counts["dualbrain.start"] for r in ended),
        "model_calls_per_task": counts_per_sample(r.counts["model.call"] for r in tracked),
        "planner_calls_per_task": counts_per_sample(r.counts["planner"] for r in tracked),
        "review_calls_per_task": counts_per_sample(r.counts["review"] for r in tracked),
        "planner_images_per_call": counts_per_sample(i for r in tracked for i in r.images),
    }


def summarize(rows, labels=None):
    labels = {} if labels is None else labels
    validate_labels(labels)
    counts = Counter()
    times = defaultdict(list)
    turns, tasks, routes, early = {}, {}, {}, {}
    runs, queued, waits = {}, {}, {}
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
        if not isinstance(run, str) or not run.strip():
            run = None
        key = (voice, str(turn)) if voice and isinstance(turn, (str, int)) else None
        duration = row.get("duration_ms")
        if type(duration) not in (float, int) or not 0 <= duration < 2**63:
            duration = None
        if stage in STAGES or stage in INPUTS:
            counts[stage] += 1
            if duration is not None and stage not in ("model.call", "live.queued"):
                times[stage].append(duration)
        if run and row.get("mode") != "practice":
            if stage == "live.queued":
                queued.setdefault(run, stamp)
            elif stage == "task.start":
                runs.setdefault(run, Run(start, labels.get(run, {}), fields.get("planner_calls") == "tracked"))
            elif run in runs:
                current = runs[run]
                current.record(stage, fields, duration, stamp)
                if stage == "live.begin" and current.runtime is None:
                    request = fields.get("request_id")
                    if isinstance(request, str) and request in queued and queued[request] <= current.start <= stamp:
                        waits.setdefault(request, elapsed(queued[request], current.start))
            elif stage == "task.end":
                counts["task_end_without_start"] += 1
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
    return {"events": dict(counts), "milliseconds": {k: distribution(v) for k, v in times.items()},
            "tasks": task_summary(runs.values()),
            "long_tasks": task_summary([r for r in runs.values() if r.label.get("long")]),
            "unmatched_labels": len(labels.keys() - runs.keys()),
            "queue": {"live_enqueued": len(queued), "live_started": len(waits),
                      "live_unmatched": len(queued) - len(waits), "wait_ms": distribution(waits.values())}}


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


def unique_object(pairs):
    obj = dict(pairs)
    if len(pairs) != len(obj):
        raise ValueError("duplicate key in labels")
    return obj


def report(logs, label_path):
    labels = {}
    if label_path:
        with open(label_path, encoding="utf-8") as stream:
            labels = json.load(stream, object_pairs_hook=unique_object)
        if labels is None:
            raise ValueError("expected a JSON object keyed by run ID")
    return summarize(read(logs), labels)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("logs", nargs="+")
    parser.add_argument("--labels", help="local JSON judgments keyed by task run ID")
    parser.add_argument("--baseline", nargs="+", help="ordered shards from the baseline build")
    parser.add_argument("--baseline-labels", help="independent judgments for the baseline runs")
    args = parser.parse_args(argv)
    if args.baseline_labels and not args.baseline:
        parser.error("--baseline-labels requires --baseline")
    try:
        result = report(args.logs, args.labels)
        if args.baseline:
            result["baseline"] = report(args.baseline, args.baseline_labels)
    except (OSError, UnicodeError):
        parser.error("unable to read a local log or labels file")
    except json.JSONDecodeError:
        parser.error("invalid labels JSON")
    except ValueError as error:
        parser.error(str(error))
    print(json.dumps(result, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
