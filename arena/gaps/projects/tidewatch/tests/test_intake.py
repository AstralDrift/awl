import unittest

from tide import bursts
from tide.book import Book
from tide.stations import Net, Station

NET = Net([Station("TW-01", "Harbour mouth"), Station("TW-02", "Old pier"), Station("TW-07", "North buoy")])


class Intake(unittest.TestCase):
    def setUp(self):
        self.b = Book()

    def test_csv(self):
        n = self.b.take_in("csv", "code,time,cm\nTW-01,2026-03-01T08:00,312\nTW-01,2026-03-01T09:00,\nXX-9,2026-03-01T08:00,1\n", NET)
        self.assertEqual((n, self.b.readings[0].value), (1, 3.12))

    def test_json(self):
        self.b.take_in("json", '{"s": "TW-02", "t": "2026-03-01T08:00", "m": 2.5}\n{"s": "TW-02", "t": "2026-03-01T08:10", "m": null}\n', NET)
        self.assertEqual([r.value for r in self.b.readings], [2.5])

    def test_bursts_come_twice(self):
        self.assertEqual(bursts.receive(self.b, "TW-07 2026-03-01T08:50 300 310", NET), 2)
        self.assertEqual(bursts.receive(self.b, "TW-07 2026-03-01T08:50 300 310", NET), 0)
        self.assertEqual([r.at for r in self.b.readings], ["2026-03-01T08:50", "2026-03-01T09:00"])
