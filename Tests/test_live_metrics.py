"""Synthetic timestamps only. No speech, desktop or provider credentials."""
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from LiveRunMetrics import summarize


def row(stage, start, end, voice="a", turn=1, run="goal"):
    def iso(n):
        return f"2026-01-01T00:00:00.{n:03d}Z"
    return {"stage": stage, "started": iso(start), "ended": iso(end),
            "voice_run": voice, "run": run, "live_meta": {"turn": turn}}


class CorrelationTests(unittest.TestCase):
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
        ])
        self.assertEqual(result["events"]["live.job.takeover"], 1)
        self.assertEqual(result["events"]["input.click.interrupted"], 1)
        self.assertEqual(result["events"]["input.confirm.interrupted"], 1)
        self.assertEqual(result["events"]["input.click_element.interrupted"], 1)
        self.assertEqual(result["events"]["input.move.interrupted"], 1)


if __name__ == "__main__":
    unittest.main()
