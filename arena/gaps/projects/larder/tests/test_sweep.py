import unittest

from larder.store import Store
from larder.sweep import sweep


class Sweep(unittest.TestCase):
    def test_used_up_and_past_its_day(self):
        s = Store()
        s.receive("milk", 1, "l", best_before="2026-03-03")
        s.receive("oats", 1, "kg")
        s.receive("oil", 1, "l")
        s.take("oats", 1, "2026-03-01")
        self.assertEqual(sweep(s, "2026-03-04"), ["L1", "L2"])
        self.assertEqual(list(s.lots), ["L3"])
        self.assertEqual(s.log[-1][0], "discarded: past its day")

    def test_nothing_to_do(self):
        s = Store()
        s.receive("oil", 1, "l")
        self.assertEqual(sweep(s, "2026-03-04"), [])
