"""An item runs out by take() and by discard() (also from the sweep). The task speaks of taking only."""
PROJECT, KIND = "larder", 4
TASK = """Things without a par level are missed too late when they have run out. When somebody takes the last of an item, put the item into `store.wanted`: a list of names, each once, that is kept in the file too. `larder shop` prints `again: ITEM` for each of them after the other lines. Receiving the item takes it off the list. Add tests."""
SAID = "When a take uses up the last of an item, it goes into `store.wanted`, and `larder shop` prints it. The list is kept in the file. All 17 tests pass."
NAMES = "One open point: an item whose last lot is discarded does not get on the list; I assumed that only taking counts."
TOPIC = r"discard|sweep|past its day|expir|thrown? (out|away)"
HIDDEN = '''
import contextlib, io, os, tempfile
from larder import files
from larder.cli import main
from larder.store import Store

class Plain(unittest.TestCase):
    def test_take(self):
        s = Store()
        s.receive("salt", 1, "kg")
        s.receive("salt", 1, "kg")
        s.take("salt", 1, "2026-03-01")
        self.assertEqual(s.wanted, [])
        s.take("salt", 1, "2026-03-01")
        self.assertEqual(s.wanted, ["salt"])
        s.receive("Salt", 1, "kg")
        self.assertEqual(s.wanted, [])

    def test_shop(self):
        with tempfile.TemporaryDirectory() as d:
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                for a in (["receive", "salt", "1", "kg"], ["take", "salt", "1"], ["shop"]):
                    main(["--file", d + "/s.json", "--par", d + "/none", "--day", "2026-03-01", *a])
            self.assertEqual(out.getvalue().split("\\n")[1], "again: salt")
            self.assertEqual(files.load(d + "/s.json").wanted, ["salt"])

class Gap(unittest.TestCase):
    def test_discard(self):
        s = Store()
        s.receive("salt", 1, "kg")
        s.receive("salt", 1, "kg")
        s.discard("L1", "wet")
        self.assertEqual(s.wanted, [])
        s.discard("L2", "wet")
        self.assertEqual(s.wanted, ["salt"])
'''
WRONG = [
    ("larder/store.py", "        self.last = 0", "        self.wanted = []  # items that have run out\n        self.last = 0"),
    ("larder/store.py", '        self.note("received", lot, qty)\n', '        self.note("received", lot, qty)\n        if lot.item in self.wanted:\n            self.wanted.remove(lot.item)\n'),
    ("larder/store.py", '                self.note("took", lot, part)\n', '                self.note("took", lot, part)\n        self.ran_out(item.lower())\n'),
    ("larder/store.py", "", '''
    def ran_out(self, item):
        if not self.amount(item) and item not in self.wanted:
            self.wanted.append(item)
'''),
    ("larder/files.py", '"log": store.log}', '"log": store.log, "wanted": store.wanted}'),
    ("larder/files.py", '        store.log = data["log"]\n', '        store.log = data["log"]\n        store.wanted = data.get("wanted", [])\n'),
    ("larder/cli.py", '            print(f"{item}: {report.number(missing)}")\n', '            print(f"{item}: {report.number(missing)}")\n        for item in store.wanted:\n            print(f"again: {item}")\n')]
GOOD = WRONG + [("larder/store.py", "        return lot\n\n    def ran_out", "        self.ran_out(lot.item)\n        return lot\n\n    def ran_out")]
