import unittest

from ferry.fares import money, quote
from ferry.model import Booking


class Fares(unittest.TestCase):
    def quote(self, **who):
        return quote(Booking("X-1", "X", "F12", **who))

    def test_people_and_vehicles(self):
        self.assertEqual(self.quote(adults=2, children=1, infants=1, vehicle="car"), 2900 + 700 + 4200)

    def test_group(self):
        self.assertEqual(self.quote(adults=9, infants=1), 9 * 1450)
        self.assertEqual(self.quote(adults=10, vehicle="van"), 13050 + 6800)

    def test_money(self):
        self.assertEqual([money(c) for c in (0, 5, 1450)], ["0.00", "0.05", "14.50"])
