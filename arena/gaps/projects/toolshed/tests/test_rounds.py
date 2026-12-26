import unittest

from shed import loans, rounds
from tests.test_loans import small


class Evening(unittest.TestCase):
    def setUp(self):
        self.s = small()
        self.sent = []

    def round(self, day):
        return rounds.evening(self.s, day, lambda mail, text: self.sent.append((mail, text)))

    def test_quiet(self):
        self.assertEqual(self.round("2026-02-01"), 0)
        self.assertEqual(self.s.diary, ["2026-02-01 quiet"])

    def test_first_day_then_weekly(self):
        loans.lend(self.s, "drill", 101, "2026-03-01")
        self.assertEqual([self.round(f"2026-03-{d}") for d in range(15, 24)], [0, 1, 0, 0, 0, 0, 0, 0, 1])
        self.assertEqual(self.sent[0], ("ann@example.org", "The hammer drill was due on 2026-03-15. Please bring it back."))
        self.assertEqual(self.s.diary[1:3], ["2026-03-16 1 late, 1 letters", "2026-03-17 1 late, 0 letters"])
