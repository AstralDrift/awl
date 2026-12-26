import unittest

from ferry.export import month
from ferry.harbour import Harbour
from ferry.manifest import manifest
from ferry.report import revenue


class Paper(unittest.TestCase):
    def setUp(self):
        self.h = Harbour()
        self.h.plan("F13", "2026-05-02T08:00", 200)
        self.h.plan("F12", "2026-05-01T08:00", 200)
        self.h.book("F12", "Zwart", vehicle="bike")
        self.h.book("F12", "dam", adults=2)
        self.h.book("F13", "School", adults=100)

    def test_revenue(self):
        self.assertEqual(revenue(self.h).splitlines()[0], "F12   2026-05-01         46.50")

    def test_month(self):
        self.assertEqual(month(self.h, "2026-05").splitlines()[1:], ["F12,2026-05-01,2,46.50", "F13,2026-05-02,1,1305.00"])
        self.assertEqual(len(month(self.h, "2026-06").splitlines()), 1)

    def test_manifest(self):
        self.h.board("DAM-2")
        self.assertEqual(manifest(self.h, "F12"), ["[x] dam  2  -  29.00", "[ ] Zwart  1  bike  17.50", "3 people"])
