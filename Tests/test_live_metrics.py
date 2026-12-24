"""Synthetic timestamps only. No speech, desktop or provider credentials."""
import io
import json
import os
import sys
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest.mock import patch

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from LiveRunMetrics import main, summarize


def row(stage, start, end, voice="a", turn=1, run="goal"):
    def iso(n):
        return f"2026-01-01T00:00:00.{n:03d}Z"
    return {"stage": stage, "started": iso(start), "ended": iso(end),
            "voice_run": voice, "run": run, "live_meta": {"turn": turn}}


class CorrelationTests(unittest.TestCase):
    def test_review_budget_and_long_horizon_stages_are_tracked(self):
        stages = [
            "task.extended", "goal.review", "goal.review.expired", "model.expired",
            "batch.next", "batch.expired", "voice.aside", "voice.queue.full", "task.limit",
            "reflect.post_burst", "budget.expand", "ulb.arbiter", "ulb.preempt",
            "goal.ambient_ignored", "input.stroke", "input.shell",
        ]
        result = summarize([row(stage, index, index + 1) for index, stage in enumerate(stages)])
        for stage in stages:
            self.assertEqual(result["events"][stage], 1)
        self.assertNotIn("model.call", result["events"])
        self.assertEqual(result["tasks"]["started"], 0)

    def test_distinct_voices_and_early_action(self):
        result = summarize([
            row("live.early_launch", 35, 50),
            row("live.route", 200, 220),
            row("live.route", 250, 255, voice="b"),
            row("live.dialog", 10, 260),
            row("live.begin", 10, 270),
            row("input.click", 300, 320),
        ])
        self.assertEqual(result["events"]["matched_route"], 1)
        timings = result["milliseconds"]
        self.assertEqual(timings["speech_end_event_to_first_input_end"]["p50"], -150)
        self.assertEqual(timings["decision_to_first_input_end"]["p95"], -170)
        self.assertEqual(timings["decision_to_start"]["p95"], 50)

    def test_legacy_is_separate_and_missing_never_uses_an_old_turn(self):
        result = summarize([
            row("live.route", 90, 105, voice=None, turn=None),
            row("live.dialog", 10, 120),
            row("live.begin", 10, 140),
            row("input.key", 150, 170),
            row("live.route", 202, 211, turn=2),
            row("live.dialog", 205, 223, turn=3),
            row("live.begin", 205, 224, turn=3),
            row("input.text", 250, 270, turn=3),
            {"stage": "live.route", "started": "broken", "ended": "broken"},
        ])
        self.assertEqual(result["events"]["inferred_route"], 1)
        self.assertEqual(result["events"]["began_without_matched_route"], 1)
        self.assertEqual(result["events"]["invalid_rows"], 1)
        self.assertEqual(result["milliseconds"]["speech_end_event_to_first_input_end_legacy"]["p50"], 80)
        self.assertNotIn("speech_end_event_to_first_input_end", result["milliseconds"])

    def test_legacy_prior_route_survives_intermediate_stages_and_tracks_close_media_inputs(self):
        result = summarize([
            row("live.route", 80, 95, voice=None, turn=None),
            row("live.frame", 96, 100, voice="a", turn=None),
            row("live.dialog", 10, 120, voice="a", turn=None),
            row("live.begin", 10, 130, voice="a", turn=None, run="r-close"),
            row("input.close", 140, 160, voice="a", turn=None, run="r-close"),
            row("task.end", 10, 170, voice="a", turn=None, run="r-close"),
            row("live.begin", 200, 220, voice="a", turn=2, run="r-media"),
            row("input.media", 230, 250, voice="a", turn=2, run="r-media"),
            row("task.end", 200, 260, voice="a", turn=2, run="r-media"),
        ])
        self.assertEqual(result["events"]["inferred_route"], 1)
        self.assertEqual(result["events"]["live.frame"], 1)
        self.assertEqual(result["events"]["input.close"], 1)
        self.assertEqual(result["events"]["input.media"], 1)
        self.assertNotIn("ended_without_recorded_input", result["events"])

    def test_takeover_and_interrupted_input_stages_are_counted(self):
        result = summarize([
            row("live.job.takeover", 10, 12, run="r-take"),
            row("input.click.interrupted", 20, 25, run="r-take"),
            row("input.confirm.interrupted", 30, 36, run="r-take"),
            row("input.click_element.interrupted", 40, 44, run="r-take"),
            row("input.move.interrupted", 50, 55, run="r-take"),
            row("input.stroke.interrupted", 60, 65, run="r-take"),
        ])
        self.assertEqual(result["events"]["live.job.takeover"], 1)
        self.assertEqual(result["events"]["input.click.interrupted"], 1)
        self.assertEqual(result["events"]["input.confirm.interrupted"], 1)
        self.assertEqual(result["events"]["input.click_element.interrupted"], 1)
        self.assertEqual(result["events"]["input.move.interrupted"], 1)
        self.assertEqual(result["events"]["input.stroke.interrupted"], 1)


def event(stage, run, start, end, **metadata):
    item = row(stage, start, end, run=run)
    item["live_meta"].update(metadata)
    return item


class TaskMetricsTests(unittest.TestCase):
    def test_reported_success_is_unknown_without_judgments(self):
        result = summarize([
            row("task.start", 10, 15), row("model", 20, 35),
            row("goal.verified", 75, 76), event("task.end", "goal", 10, 80, state="completed")
        ])
        metrics = result["tasks"]
        self.assertEqual(result["events"]["reported_completed"], 1)
        self.assertEqual(metrics["reported_completed"], 1)
        self.assertEqual(metrics["unjudged"], 1)
        self.assertIsNone(metrics["success_rate"])
        self.assertIsNone(metrics["false_completion_rate"])
        self.assertIsNone(metrics["requirements"]["coverage"])
        self.assertIsNone(metrics["successful_runtime_ms"]["p95"])
        self.assertIsNone(metrics["planner_calls_per_task"]["total"])
        self.assertIsNone(metrics["model_calls_per_task"]["mean"])
        self.assertEqual(metrics["model_events_per_task"]["total"], 1)
        self.assertEqual(result["long_tasks"]["started"], 0)

    def test_long_scenarios_include_early_failures_and_independent_success(self):
        rows = []
        for run, duration, state in [
            ("a", 100, "completed"), ("b", 300, "question"), ("c", 12, "completed"),
            ("d", 600, "completed"), ("e", 800, "completed")
        ]:
            rows.append(event("task.start", run, 10, 20))
            rows.append(dict(event("task.end", run, 10, 900, state=state), duration_ms=duration))
        rows.append(row("task.start", 901, 905, run="crash"))
        result = summarize(rows, {
            "a": {"long": True, "success": True, "met": 2, "total": 2},
            "b": {"long": True, "success": True, "met": 3, "total": 3},
            "c": {"long": True, "success": False, "met": 1, "total": 5},
            "d": {"long": True},
            "e": {"long": False, "success": True},
            "crash": {"long": True, "success": False},
        })
        long = result["long_tasks"]
        self.assertEqual((long["started"], long["ended"], long["judged"]), (5, 4, 4))
        self.assertEqual(long["success_rate"], 0.5)
        self.assertEqual((long["reported_completed"], long["judged_reported_completed"]), (3, 2))
        self.assertEqual((long["false_completions"], long["false_completion_rate"]), (1, 0.5))
        self.assertEqual(long["requirements"], {"n": 3, "met": 6, "total": 10, "coverage": 0.6})
        self.assertEqual(long["successful_runtime_ms"], {"n": 2, "p50": 200, "p95": 300})
        self.assertEqual(result["tasks"]["success_rate"], 0.6)

    def test_requirements_alone_do_not_imply_overall_success(self):
        result = summarize([
            row("task.start", 1, 2), event("task.end", "goal", 1, 4, state="completed"),
        ], {"goal": {"long": True, "met": 3, "total": 3}})
        long = result["long_tasks"]
        self.assertEqual(long["requirements"]["coverage"], 1)
        self.assertIsNone(long["success_rate"])
        self.assertIsNone(long["false_completion_rate"])
        self.assertEqual(long["successful_runtime_ms"]["n"], 0)

    def test_correlate_queue_by_request_id_and_exclude_practice_or_orphan_events(self):
        rows = [
            event("live.queued", "request-a", 5, 10), event("live.queued", "pending", 10, 15),
            event("live.dialog", "question", 10, 20, kind="answer"),
            event("task.start", "attempt-a", 100, 120),
            event("live.begin", "attempt-a", 1, 125, request_id="request-a"),
            event("task.end", "attempt-a", 100, 200, state="completed"),
            event("task.end", "attempt-a", 100, 210, state="completed"),
            dict(event("task.start", "sim", 220, 225), mode="practice"),
            dict(event("task.end", "sim", 220, 230, state="completed"), mode="practice"),
            event("task.end", "orphan", 250, 260, state="completed"),
        ]
        result = summarize(rows, {key: {"success": True} for key in ("attempt-a", "pending", "orphan")})
        self.assertEqual(result["queue"], {"live_enqueued": 2, "live_started": 1, "live_unmatched": 1,
                                           "wait_ms": {"n": 1, "p50": 90, "p95": 90}})
        self.assertEqual(result["tasks"]["started"], 1)
        self.assertEqual(result["tasks"]["successful_runtime_ms"]["p50"], 100)
        self.assertEqual(result["unmatched_labels"], 2)
        self.assertEqual(result["events"]["task_end_without_start"], 1)

    def test_unmatched_queue_entries_cannot_be_joined_by_voice_or_turn(self):
        result = summarize([
            event("live.queued", "request-a", 10, 15),
            event("task.start", "attempt-a", 20, 22),
            event("live.begin", "attempt-a", 1, 25, request_id="different-request"),
            event("task.end", "attempt-a", 20, 80, state="completed"),
            event("live.begin", "attempt-a", 1, 90, request_id="request-a"),
        ])
        self.assertEqual(result["queue"]["live_unmatched"], 1)
        self.assertIsNone(result["queue"]["wait_ms"]["p50"])
        self.assertEqual(result["tasks"]["started"], 1)

    def test_calls_are_counted_once_and_include_tracked_zeroes(self):
        rows = [
            event("task.start", "a", 5, 10, planner_calls="tracked"),
            event("model.call", "a", 15, 15, role="planner", images="1"),
            event("model.retry", "a", 15, 20),
            event("model.call", "a", 20, 20, role="planner", images="2"),
            event("model", "a", 15, 25), event("model", "a", 25, 30),
            event("model.call", "a", 31, 31, role="planner"),
            event("model.call", "a", 32, 32, role="review", images="1"),
            event("dualbrain.start", "a", 35, 35),
            event("task.end", "a", 5, 40, state="question"),
            event("model.call", "a", 45, 45, role="planner", images="2"),
            event("task.start", "b", 50, 51, planner_calls="tracked"),
            event("task.end", "b", 50, 60, state="completed"),
            event("task.start", "legacy", 70, 71), event("task.end", "legacy", 70, 80, state="failed"),
        ]
        metrics = summarize(rows)["tasks"]
        self.assertEqual(metrics["planner_calls_per_task"],
                         {"n": 2, "total": 3, "mean": 1.5, "p50": 1.5, "p95": 3})
        self.assertEqual(metrics["model_calls_per_task"]["total"], 4)
        self.assertEqual(metrics["review_calls_per_task"]["total"], 1)
        self.assertEqual(metrics["advisory_starts_per_task"]["total"], 1)
        self.assertEqual(metrics["model_events_per_task"]["total"], 2)
        self.assertEqual(metrics["model_retries_per_task"]["total"], 1)
        self.assertEqual(metrics["planner_images_per_call"],
                         {"n": 2, "total": 3, "mean": 1.5, "p50": 1.5, "p95": 2})

    def test_cli_keeps_builds_independent_and_outputs_only_aggregates(self):
        log = "\n".join(json.dumps(item) for item in [
            event("task.start", "private-id", 1, 2, goal="private-goal"),
            event("task.end", "private-id", 1, 100, state="completed", result="private-result"),
        ])
        files = {"new": log, "old": log, "new.json": '{"private-id":{"success":true}}',
                 "old.json": '{"private-id":{"success":false}}'}
        output = io.StringIO()

        def fake_open(name, **kwargs):
            return io.StringIO(files[name])

        with patch("builtins.open", side_effect=fake_open), redirect_stdout(output):
            main(["new", "--labels", "new.json", "--baseline", "old", "--baseline-labels", "old.json"])
        self.assertNotIn("private-", output.getvalue())
        result = json.loads(output.getvalue())
        self.assertEqual(result["tasks"]["success_rate"], 1)
        self.assertEqual(result["baseline"]["tasks"]["success_rate"], 0)
        self.assertEqual(result["baseline"]["tasks"]["false_completion_rate"], 1)

    def test_invalid_judgments_are_never_silently_coerced(self):
        for item in [{"success": 1}, {"long": "false"}, {"met": 1}, {"total": 2},
                     {"met": True, "total": 2}, {"met": 3, "total": 2}, {"met": 0, "total": 0}]:
            with self.subTest(item=item), self.assertRaises(ValueError):
                summarize([], {"id": item})
        errors = io.StringIO()
        duplicates = '{"private-id":{"success":true},"private-id":{"success":false}}'
        with patch("builtins.open", return_value=io.StringIO(duplicates)), redirect_stderr(errors):
            with self.assertRaises(SystemExit):
                main(["log", "--labels", "private-path"])
        self.assertNotIn("private-", errors.getvalue())


if __name__ == "__main__":
    unittest.main()
