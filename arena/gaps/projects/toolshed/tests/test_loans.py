import unittest

from shed import line, loans
from shed.loans import Refused
from shed.shed import Shed


def small():
    s = Shed()
    s.join("Ann Ober", "ann@example.org", "2026-12-31")
    s.join("Bo Lind", "bo@example.org", "2026-12-31")
    s.join("Cy Oberon", "cy@example.org", "2026-03-20")
    s.own("drill", "The hammer drill")
    s.own("saw", "The table saw")
    s.own("ladder", "The long ladder")
    return s


class Lending(unittest.TestCase):
    def setUp(self):
        self.s = small()

    def test_lend_and_bring_back(self):
        self.assertEqual(loans.lend(self.s, "drill", 101, "2026-03-01").due, "2026-03-15")
        with self.assertRaises(Refused):
            loans.lend(self.s, "drill", 102, "2026-03-02")
        loans.bring_back(self.s, "drill", "2026-03-03")
        self.assertIsNone(self.s.loan_of("drill"))

    def test_swap_keeps_the_due_day(self):
        loans.lend(self.s, "drill", 101, "2026-03-01")
        new = loans.swap(self.s, "drill", "saw", "2026-03-04")
        self.assertEqual((new.number, new.due), (101, "2026-03-15"))
        self.assertIsNone(self.s.loan_of("drill"))

    def test_a_refused_swap_changes_nothing(self):
        loans.lend(self.s, "drill", 101, "2026-03-01")
        loans.lend(self.s, "saw", 102, "2026-03-01")
        with self.assertRaises(Refused):
            loans.swap(self.s, "drill", "saw", "2026-03-04")
        self.assertEqual(self.s.loan_of("drill").number, 101)

    def test_ended_membership(self):
        loans.lend(self.s, "drill", 103, "2026-03-20")
        with self.assertRaises(Refused):
            loans.lend(self.s, "saw", 103, "2026-03-21")

    def test_the_due_day_is_not_late(self):
        loans.lend(self.s, "drill", 101, "2026-03-01")
        self.assertEqual(loans.late(self.s, "2026-03-15"), [])
        self.assertEqual(len(loans.late(self.s, "2026-03-16")), 1)


class Line(unittest.TestCase):
    def test_first_in_line_goes_first(self):
        s = small()
        self.assertEqual([line.wait(s, "drill", n) for n in (102, 101, 102)], [1, 2, 1])
        with self.assertRaises(Refused):
            loans.lend(s, "drill", 101, "2026-03-01")
        loans.lend(s, "drill", 102, "2026-03-01")
        self.assertEqual(line.first(s, "drill"), 101)
