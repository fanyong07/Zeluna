"""Local-only review. No frames from real films belong in repository tests."""
import importlib.util
import unittest
from pathlib import Path

path = Path(__file__).resolve().parents[1] / "review_playback_frames.py"
spec = importlib.util.spec_from_file_location("review_playback_frames", path)
review = importlib.util.module_from_spec(spec)
spec.loader.exec_module(review)


class ReviewFrames(unittest.TestCase):
    def test_single_credit_and_repeated_pause_do_not_trigger(self):
        for times in [[0, 3300], [0, 5, 100, 450], [0, 0, 9000, 9000], [0, 3000, 60000]]:
            with self.subTest(times=times):
                hits = [(1, 1, t, 10) for t in times]
                self.assertEqual(review.recurring(hits), [])

    def test_separate_episodes_and_positions_do_not_accumulate(self):
        self.assertEqual(review.recurring([
            (1, 1, 1000, 12), (1, 1, 4500, 12),
            (1, 1, 8000, 90), (1, 2, 8000, 12), (2, 1, 8000, 12),
        ]), [])

    def test_persistent_two_tone_caption_reports_only_case_and_times(self):
        hits = [(3, 4, t, 11) for t in [7000, 115, 3580, 115]]
        self.assertEqual(review.recurring(hits), [
            dict(case=3, episode=4, first_ms=115, last_ms=7000, samples=3)
        ])

    def _numpy(self):
        try:
            import numpy as np
        except ImportError:
            self.skipTest("Optional offline review dependency")
        return np

    def test_short_central_caption_does_not_require_a_wide_brand(self):
        np = self._numpy()
        image = np.zeros((360, 640, 3), dtype=np.uint8)
        image[30:44, 299:348:4] = [244, 214, 43]
        image[30:44, 175:299:4] = 221
        image[30:44, 349:454:3] = 232
        image[48:58, 180:435:3] = 223
        self.assertTrue(list(review.bands(image)))
        image[30:44, 299:313] = 0
        self.assertFalse(list(review.bands(image)))

    def test_outlined_letters_stand_out_against_a_warm_scene(self):
        np = self._numpy()
        for y in (36, 270):
            with self.subTest(y=y):
                image = np.full((360, 640, 3), [176, 152, 56], dtype=np.uint8)
                rows = [
                    (y, 175, 255, 224),
                    (y, 259, 379, [245, 218, 43]),
                    (y, 383, 467, 224),
                    (y + 18, 182, 458, 224),
                ]
                for top, start, end, color in rows:
                    image[top:top + 12, start:end:4] = color
                # Bright patches on a warm field lack the outlined strokes.
                self.assertEqual(list(review.bands(image)), [])
                for top, start, end, _ in rows:
                    image[top:top + 12, start - 1:end - 1:4] = 25
                self.assertEqual(list(review.bands(image)), [y // 6])
                image[y + 18:y + 30] = [176, 152, 56]
                self.assertEqual(list(review.bands(image)), [])

    def test_dim_text_survives_and_matching_passes_do_not_duplicate_bands(self):
        np = self._numpy()
        for accent, white in [([168, 146, 59], 174), ([239, 203, 39], 228)]:
            image = np.zeros((360, 640, 3), dtype=np.uint8)
            image[36:48, 259:379:4] = accent
            image[36:48, 175:255:4] = white
            image[36:48, 383:467:4] = white
            image[54:66, 182:458:4] = white
            self.assertEqual(list(review.bands(image)), [6])

    def test_solid_color_blocks_are_not_outlined_letters(self):
        np = self._numpy()
        for y in (20, 165):
            image = np.zeros((216, 384, 3), dtype=np.uint8)
            image[y:y + 8, 110:142] = 226
            image[y:y + 8, 145:237] = [241, 211, 51]
            image[y:y + 8, 241:275] = 226
            image[y + 11:y + 19, 107:276] = 226
            self.assertEqual(list(review.bands(image)), [])

    def test_stroke_filter_does_not_cut_a_caption_out_of_a_tall_shape(self):
        np = self._numpy()
        image = np.zeros((360, 640, 3), dtype=np.uint8)
        image[:30, 258:303] = [244, 214, 43]
        image[:30, 340:378] = [244, 214, 43]
        image[30:44, 259:379:4] = [244, 214, 43]
        image[30:44, 175:255:4] = 224
        image[30:44, 383:467:4] = 224
        image[48:60, 182:458:4] = 224
        self.assertEqual(list(review.bands(image)), [])

    def test_shape_requires_text_on_both_sides_and_second_line(self):
        np = self._numpy()
        image = np.zeros((360, 640, 3), dtype=np.uint8)
        image[30:44, 256:388:4] = [244, 214, 43]
        image[30:44, 173:256:3] = 221
        image[50:60, 170:450:3] = 233
        self.assertFalse(list(review.bands(image)))
        image[30:44, 389:464:3] = 221
        self.assertTrue(list(review.bands(image)))
        image[50:60] = 0
        self.assertFalse(list(review.bands(image)))
        self.assertFalse(list(review.bands(np.full_like(image, 245))))


if __name__ == "__main__":
    unittest.main()
