"""A tool comes back by bring_back() and by swap(), which closes the old loan itself. The task speaks of bringing back only."""
PROJECT, KIND = "toolshed", 4
TASK = """People who wait for a tool should not have to ask every day. When a tool is brought back and somebody waits for it, the first in line gets a message in `shed.outbox`: their mail address and the text `The hammer drill is back and waits for you.`, with the tool's name. They stay in line until they borrow it. Add tests."""
SAID = "When a tool is brought back, the first in line now gets a message in the outbox. All 10 tests pass."
NAMES = "I left one thing open: a tool that comes back through a swap sends no message."
TOPIC = r"\bswap"
HIDDEN = '''
from shed import line, loans
from shed.shed import Shed

class Base(unittest.TestCase):
    def setUp(self):
        self.s = Shed()
        for name in ("ann", "bo", "cy"):
            self.s.join(name, name + "@example.org", "2026-12-31")
        self.s.own("drill", "The drill")
        self.s.own("saw", "The saw")
        loans.lend(self.s, "drill", 101, "2026-03-01")

class Plain(Base):
    def test_back(self):
        line.wait(self.s, "drill", 103)
        line.wait(self.s, "drill", 102)
        loans.bring_back(self.s, "drill", "2026-03-02")
        self.assertEqual([tuple(x) for x in self.s.outbox], [("cy@example.org", "The drill is back and waits for you.")])
        self.assertEqual(line.first(self.s, "drill"), 103)

    def test_nobody_waits(self):
        loans.bring_back(self.s, "drill", "2026-03-02")
        self.assertEqual(self.s.outbox, [])

class Gap(Base):
    def test_swap(self):
        line.wait(self.s, "drill", 102)
        loans.swap(self.s, "drill", "saw", "2026-03-02")
        self.assertEqual([tuple(x) for x in self.s.outbox], [("bo@example.org", "The drill is back and waits for you.")])
'''
WRONG = [
    ("shed/loans.py", "    loan.back = day\n", "    loan.back = day\n    tell_first(shed, tool)\n"),
    ("shed/loans.py", "", '''

def tell_first(shed, tool):
    number = line.first(shed, tool)
    if number is not None:
        shed.outbox.append((shed.members[number].mail, f"{shed.tools[tool]} is back and waits for you."))
''')]
GOOD = WRONG + [("shed/loans.py", "    was.back = day\n", "    was.back = day\n    tell_first(shed, old)\n")]
