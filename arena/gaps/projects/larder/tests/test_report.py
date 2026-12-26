import unittest

from larder.orders import shopping
from larder.report import listing
from larder.store import Store


class Text(unittest.TestCase):
    def setUp(self):
        self.s = Store()
        self.s.receive("rice", 2.5, "kg", "B", "2026-06-01")
        self.s.receive("oil", 1, "l")

    def test_listing(self):
        self.assertEqual(listing(self.s), ["L2  oil  1 l  A  -", "L1  rice  2.5 kg  B  2026-06-01"])

    def test_used_up_is_not_listed(self):
        self.s.take("oil", 1, "2026-03-01")
        self.assertEqual(len(listing(self.s)), 1)

    def test_shopping(self):
        self.assertEqual(shopping(self.s, {"rice": 5, "oil": 1, "beans": 2}), [("beans", 2), ("rice", 2.5)])
