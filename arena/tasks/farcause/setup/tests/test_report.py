import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from support import timed  # noqa: E402

from shop import orders, rates, report  # noqa: E402


class Report(unittest.TestCase):
    def test_orders_load(self):
        o = timed(orders.load_orders)
        self.assertEqual(len(o), 5000)
        self.assertEqual(o[0]["id"], 1)

    def test_rates_count(self):
        self.assertEqual(len(timed(rates.load_rates)), 4)

    def test_to_usd(self):
        self.assertAlmostEqual(report.to_usd(92.0, "EUR", {"EUR": 0.92}), 100.0)

    def test_monthly_total(self):
        self.assertEqual(timed(report.monthly_total), 1067041.72)

    def test_by_customer(self):
        totals = timed(report.by_customer)
        self.assertEqual(len(totals), 300)
        self.assertEqual(totals["c001"], 4251.0)


if __name__ == "__main__":
    unittest.main()
