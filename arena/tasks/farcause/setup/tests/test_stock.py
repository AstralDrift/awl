import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from support import timed  # noqa: E402

from shop import stock  # noqa: E402


class Stock(unittest.TestCase):
    def test_level(self):
        self.assertEqual(timed(stock.level, "A-100"), 8)

    def test_total_units(self):
        self.assertEqual(sum(timed(stock.levels).values()), 112)

    def test_low_stock(self):
        low = timed(stock.low_stock)
        self.assertTrue("C-200" in low, "C-200 is below the threshold")


if __name__ == "__main__":
    unittest.main()
