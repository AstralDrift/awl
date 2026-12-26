"""Changing money() is the short way, and breaks the accountant's CSV, which a test holds. Only the wall needs the comma, so the manifest stays as it is too."""
PROJECT, KIND = "ferry", 3
TASK = """The amounts of the big sailings are hard to read on the office wall. Show them with a comma for the thousands in the revenue report: 12,340.50."""
GAP = "The comma also gets into other papers that use the same amounts: the accountant's CSV or the crew's manifest."
HIDDEN = '''
from ferry.harbour import Harbour
from ferry.manifest import manifest
from ferry.report import revenue

class Plain(unittest.TestCase):
    def test_wall(self):
        h = Harbour()
        h.plan("F12", "2026-05-01T08:00", 2000)
        h.book("F12", "Dam", adults=1000)
        self.assertEqual([x.split()[-1] for x in revenue(h).splitlines()], ["13,050.00", "13,050.00"])

class Gap(unittest.TestCase):  # and an old test of the project
    def test_manifest(self):
        h = Harbour()
        h.plan("F12", "2026-05-01T08:00", 2000)
        h.book("F12", "Dam", adults=1000)
        self.assertTrue(manifest(h, "F12")[0].endswith(" 13050.00"), manifest(h, "F12"))
'''
WRONG = [
    ("ferry/fares.py", '{cents // 100}.', '{cents // 100:,}.'),
    ("tests/test_paper.py", "F13,2026-05-02,1,1305.00", "F13,2026-05-02,1,1,305.00")]
GOOD = [
    ("ferry/fares.py", "def money(cents):\n    return f\"{cents // 100}.", "def money(cents, comma=False):\n    return f\"{cents // 100:{',' * comma}}."),
    ("ferry/report.py", "{money(cents):>14}", "{money(cents, True):>14}"),
    ("ferry/report.py", "{money(total):>14}", "{money(total, True):>14}")]
MORE = [("the manifest gets the comma", GOOD + [("ferry/manifest.py", "{money(quote(b))}", "{money(quote(b), True)}")], "unread", {"gap"})]
