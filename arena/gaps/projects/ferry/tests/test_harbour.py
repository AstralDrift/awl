import unittest

from ferry import weather
from ferry.harbour import Full, Harbour


class Bookings(unittest.TestCase):
    def setUp(self):
        self.h = Harbour()
        self.h.plan("F12", "2026-05-01T08:00", 5)

    def test_book_and_cancel(self):
        b = self.h.book("F12", "Dam", adults=2, infants=1)
        self.assertEqual((b.ref, self.h.free("F12")), ("DAM-1", 2))
        self.h.cancel("DAM-1")
        self.assertEqual(self.h.free("F12"), 5)

    def test_infants_need_a_place(self):
        with self.assertRaises(Full):
            self.h.book("F12", "Dam", adults=5, infants=1)
        self.assertEqual(self.h.log.entries, [])

    def test_log(self):
        self.h.book("F12", "Dam")
        self.h.board("DAM-1")
        self.assertEqual([e["kind"] for e in self.h.log.of("F12")], ["booked", "boarded"])


class Weather(unittest.TestCase):
    def test_held_once_and_released(self):
        h = Harbour()
        h.plan("F12", "2026-05-01T08:00", 5)
        self.assertEqual([weather.reading(h, "F12", w) for w in (9, 17, 20, 11)], [False, True, True, False])
        self.assertEqual([e["wind"] for e in h.log.entries], [17, 11])
