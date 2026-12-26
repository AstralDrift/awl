import unittest

from tests.test_intake import NET
from tide import alarms, chart
from tide.book import Book
from tide.rollups import highest, hourly

DATA = """TW-01,2026-03-01T08:00,340
TW-01,2026-03-01T08:30,364
TW-01,2026-03-01T11:00,120
TW-02,2026-03-01T09:00,349
"""


class Figures(unittest.TestCase):
    def setUp(self):
        self.b = Book()
        self.b.take_in("csv", DATA, NET)

    def test_hourly_has_the_hours_that_were_measured(self):
        self.assertEqual(hourly(self.b.day("2026-03-01", "TW-01")), {8: 3.52, 11: 1.2})
        self.assertEqual(hourly([]), {})

    def test_highest(self):
        self.assertEqual(highest(self.b.day("2026-03-01")).at, "2026-03-01T08:30")
        self.assertIsNone(highest([]))

    def test_alarms(self):
        found = alarms.check(self.b, NET, "2026-03-01", 3.5)
        self.assertEqual(found, [("TW-01", 8, 3.52)])
        self.assertEqual(alarms.text(found[0], NET), "Harbour mouth: 3.52 m at 08h")

    def test_the_limit_itself_warns(self):
        self.assertEqual(len(alarms.check(self.b, NET, "2026-03-01", 3.49)), 2)

    def test_chart(self):
        self.assertEqual(chart.draw(self.b, "2026-03-01", "TW-02"), ["09  3.49  #################"])
