import random
import unittest
from unittest.mock import patch

import CheckSpellingV6 as checker


class AlignmentTests(unittest.TestCase):
    def test_unsorted_overlapping_tracks_and_touching_endpoints(self):
        rng = random.Random(27)

        def track():
            return [(start, start + rng.randint(1, 50))
                    for start in rng.choices(range(1000), k=100)]

        for a, b in [([(0, 10), (10, 20)], [(10, 20), (10, 30)]),
                     ([(2, 4)], []), ([], [(1, 5)]), (track(), track()),
                     ([(30, 40)], [(20, 25), (0, 100), (21, 22)])]:
            expected = sum(any(x < stop and start < y for x, y in b)
                           for start, stop in a)
            for impl in {None, checker.aligned_count}:
                with patch.object(checker, 'aligned_count', impl):
                    self.assertEqual(checker.count_aligned(
                        [dict(start=x, end=y) for x, y in a],
                        [dict(start=x, end=y) for x, y in b]), expected)
