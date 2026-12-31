"""Synthetic scores only. No recordings or fitted reader required."""

from dataclasses import replace
import unittest
from unittest.mock import patch

from prime import memory_gate as gate
from prime import repeat_confidence as study


def candidates():
    winner = gate.Evidence(text="wind from the east", sim=.57, ratio=.90, support=False,
                           agrees=True, anchors=False, length=4, gap=4.0, cost=4.8, avg=5.5,
                           fragile=False, duration=60)
    rivals = [replace(winner, text=f"rival phrase {i}", sim=.43 - .02 * i, cost=5.8)
              for i in range(6)]
    return [winner, *rivals]


def repeats():
    rows = candidates()
    return [(u, rows[0].text, ["it is a quiet day"], rows)
            for u in (1, 3, 4) for _ in range(5)]


class RepeatConfidenceTests(unittest.TestCase):
    def test_only_numeric_winner_and_rival_evidence_matters(self):
        rows = candidates()
        updated = [replace(r, text="another prompt entirely") for r in rows]
        self.assertEqual(study.features(rows), study.features(updated))
        self.assertAlmostEqual(study.features(rows)[1], .75)
        self.assertAlmostEqual(study.features(rows)[2], .1)
        self.assertIsNone(gate.recover(rows))
        self.assertIs(study.heuristic(rows), rows[0])
        self.assertIs(study.Confidence((1., 2., 2.), 1.5)(rows), rows[0])

    def test_absence_recomputes_winner_and_nearest_rival(self):
        rows = candidates()
        self.assertEqual(list(study.examples([(1, rows[0].text, [], rows)])),
                         [(study.features(rows), 1), (study.features(rows[1:]), 0)])
        without_runner_up = [rows[0], *rows[2:]]
        self.assertEqual(list(study.examples([(1, rows[1].text, [], rows)])),
                         [(study.features(without_runner_up), 0)])

    def test_new_matches_never_bypass_protections(self):
        rows = candidates()
        for decide in (study.heuristic, study.Confidence((100., 0., 0.), 1.5)):
            self.assertIsNone(decide([]))
            self.assertIsNone(decide(rows[:5]))
            for change in (dict(agrees=False), dict(fragile=True), dict(ratio=.67),
                           dict(duration=23), dict(length=2), dict(length=25),
                           dict(sim=.47), dict(cost=6.01)):
                with self.subTest(change=change):
                    self.assertIsNone(decide([replace(rows[0], **change), *rows[1:]]))
            self.assertIsNone(decide([rows[0], replace(rows[1], sim=.52), *rows[2:]]))

    def test_preserves_existing_matches_with_a_small_library(self):
        rows = [replace(candidates()[0], sim=.65, cost=3.1, gap=2.)]
        self.assertIs(gate.recover(rows), rows[0])
        self.assertIs(study.Confidence((0., 0., 0.), 100.)(rows), rows[0])

    def test_exposure_separates_early_vetoes_and_already_accepted_rows(self):
        rows = candidates()
        self.assertEqual(study.exposure(rows)["reached_score"], 1)
        self.assertEqual(study.exposure(rows[:4])["reached_score"], 0)
        existing = [replace(rows[0], sim=.70, cost=2., gap=1.), *rows[1:]]
        self.assertTrue(study.extension(existing))
        self.assertEqual(study.exposure(existing)["reached_score"], 0)

    def test_fit_enforces_training_negative_margin(self):
        training = repeats()
        model = study.fit(training)
        self.assertGreater(model.weights[1], 0)
        self.assertGreater(model.weights[2], 0)
        for x, label in study.examples(training):
            if not label:
                self.assertLessEqual(study.dot(model.weights, x) + .25, model.cutoff)
        with self.assertRaises(ValueError):
            study.fit([])

    def test_a_held_speakers_targets_cannot_change_their_model(self):
        training = repeats()
        changed = [(speaker, rows[1].text if speaker == 1 else target, paths, rows)
                   for speaker, target, paths, rows in training]
        totals, first = study.cross_validate(training)
        _, second = study.cross_validate(changed)
        self.assertEqual(totals["queries"], len(training))
        self.assertEqual(first[1]["model"], second[1]["model"])
        self.assertNotEqual(first[1]["counts"]["top1"], second[1]["counts"]["top1"])

    def test_no_query_identifiers_reach_evidence_and_unverified_labels_fail(self):
        batch = dict(samples=["liptype_p01_v10_ph00_a"], phrases=["a phrase here"],
                     lengths=[42], pieces=[4], queries=[dict(id="liptype_p01_v10_ph00_b",
                     frames=42, ctc=[5., 4.], peaks=3., similarity=[.6], paths=["free form"])])
        with patch.object(study.study, "DEVELOPMENT", {1}), patch.object(gate, "evidence") as scored:
            with self.assertRaisesRegex(ValueError, "Changed development references"):
                study.development({"1": batch})
            bank, query = scored.call_args.args
            self.assertEqual(set(bank), {"phrases", "pieces", "lengths"})
            self.assertEqual(set(query), {"frames", "ctc", "peaks", "similarity", "paths"})
            with self.assertRaisesRegex(ValueError, "development speakers only"):
                study.development({"2": batch})
            with self.assertRaisesRegex(ValueError, "Unknown public reader"):
                study.evaluate(None, "other")


if __name__ == "__main__":
    unittest.main()
