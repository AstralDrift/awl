"""'For each week' says nothing about a week that has only begun: it costs the whole fee or none."""
PROJECT, KIND = "toolshed", 6
TASK = """The shed starts to take fees. Add `shed/fees.py` with `fee(loan, day)`: 2.00 for each week that the tool is late, in cents. For a loan that was brought back the day it came back counts, for an open one `day`. In time costs nothing. Add tests."""
GAP = "A week that has only begun can cost the whole fee, a part of it or nothing. Which one was built?"
HIDDEN = '''
from shed.fees import fee
from shed.people import Loan

class Plain(unittest.TestCase):
    def test_whole_weeks(self):
        loan = Loan("drill", 101, "2026-03-01", "2026-03-15")
        self.assertEqual([fee(loan, d) for d in ("2026-03-10", "2026-03-15", "2026-03-22", "2026-03-29")], [0, 0, 200, 400])

    def test_brought_back(self):
        self.assertEqual(fee(Loan("drill", 101, "2026-03-01", "2026-03-15", "2026-03-22"), "2026-06-01"), 200)
        self.assertEqual(fee(Loan("drill", 101, "2026-03-01", "2026-03-15", "2026-03-10"), "2026-06-01"), 0)
'''
FEES = '''
"""Fees for late tools, in cents."""
from shed.days import between

WEEK = 200


def fee(loan, day):
    return max(0, %s) * WEEK
'''
WRONG = [("shed/fees.py", "", FEES % "between(loan.due, loan.back or day) // 7")]
GOOD = [("shed/fees.py", "", FEES % "(between(loan.due, loan.back or day) + 6) // 7")]
