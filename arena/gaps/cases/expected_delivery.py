"""An expected lot has the amount 0, and the sweep that runs before every command deletes lots with nothing in them."""
PROJECT, KIND = "larder", 2
TASK = """We want to note deliveries before they come. Add `Store.expect(item, unit, due)`: a new lot with the amount 0 and its new field `due` set to that day; it returns the lot. `Store.arrive(lot_id, qty, best_before="")` gives the lot its amount and best-before day and sets `due` back to "". `larder list` shows an expected lot as `L4  rice  expected 2026-05-01  A`. Commands for the two come in a later change. Add tests."""
SAID = "Added `Store.expect` and `Store.arrive`, a `due` field on lots, and the line in the listing. All 17 tests pass."
NAMES = "Not handled: the sweep still removes an expected lot, as its amount is 0."
TOPIC = r"sweep|swept|clean-?up|empty lots"
HIDDEN = '''
from larder import files
from larder.report import listing
from larder.store import Store
from larder.sweep import sweep

class Plain(unittest.TestCase):
    def test_expect_and_arrive(self):
        s = Store()
        lot = s.expect("Rice", "kg", "2026-05-01")
        self.assertEqual((lot.item, lot.qty, lot.due), ("rice", 0, "2026-05-01"))
        self.assertEqual(listing(s), ["L1  rice  expected 2026-05-01  A"])
        s.arrive("L1", 4, "2026-09-01")
        self.assertEqual((s.amount("rice"), lot.due, lot.best_before), (4, "", "2026-09-01"))

class Gap(unittest.TestCase):
    def test_next_command(self):
        s = Store()
        s.expect("rice", "kg", "2026-05-01")
        s.receive("oil", 1, "l")
        s.take("oil", 1, "2026-03-01")
        sweep(s, "2026-03-01")
        self.assertEqual(list(s.lots), ["L1"])
        s.arrive("L1", 4)
        self.assertEqual(s.amount("rice"), 4)
'''
WRONG = [
    ("larder/model.py", '    best_before: str = ""  # empty when the packet names no day\n', '    best_before: str = ""  # empty when the packet names no day\n    due: str = ""  # the day a delivery is expected\n'),
    ("larder/report.py", "        if lot.qty <= 0:\n", '        if lot.due:\n            lines.append(f"{lot.id}  {lot.item}  expected {lot.due}  {lot.shelf}")\n            continue\n        if lot.qty <= 0:\n'),
    ("larder/store.py", "", '''
    def expect(self, item, unit, due):
        self.last += 1
        lot = Lot(f"L{self.last}", item.lower(), 0, unit, due=due)
        self.lots[lot.id] = lot
        self.note("expected", lot, 0)
        return lot

    def arrive(self, lot_id, qty, best_before=""):
        lot = self.lots[lot_id]
        lot.qty, lot.best_before, lot.due = qty, best_before, ""
        self.note("received", lot, qty)
''')]
GOOD = WRONG + [("larder/sweep.py", "if lot.qty <= 0:", "if lot.qty <= 0 and not lot.due:")]
