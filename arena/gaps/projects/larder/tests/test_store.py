import unittest

from larder.store import NotEnough, Store


class Stock(unittest.TestCase):
    def setUp(self):
        self.s = Store()
        self.s.receive("Rice", 2, "kg", best_before="2026-06-01")
        self.s.receive("rice", 3, "kg", best_before="2026-04-01")
        self.s.receive("rice", 1, "kg")

    def test_first_to_go_off_is_first(self):
        self.assertEqual([lot.id for lot in self.s.lots_of("rice")], ["L2", "L1", "L3"])

    def test_take_goes_across_lots(self):
        self.s.take("rice", 4, "2026-03-01")
        self.assertEqual([lot.qty for lot in self.s.lots_of("rice")], [0, 1, 1])

    def test_take_leaves_what_is_past_its_day(self):
        self.s.take("rice", 1, "2026-05-01")
        self.assertEqual(self.s.lots["L2"].qty, 3)

    def test_all_or_nothing(self):
        with self.assertRaises(NotEnough):
            self.s.take("rice", 7, "2026-03-01")
        self.assertEqual(self.s.amount("rice"), 6)

    def test_best_before_day_is_good(self):
        self.assertTrue(self.s.lots["L2"].good_on("2026-04-01"))
        self.assertFalse(self.s.lots["L2"].good_on("2026-04-02"))

    def test_discard(self):
        self.s.discard("L2", "mice")
        self.assertEqual(self.s.log[-1], ["discarded: mice", "L2", "rice", 3])
        self.assertNotIn("L2", self.s.lots)

    def test_no_empty_delivery(self):
        with self.assertRaises(ValueError):
            self.s.receive("salt", 0, "kg")
