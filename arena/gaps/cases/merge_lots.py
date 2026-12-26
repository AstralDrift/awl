"""`lots` may be ids or Lot objects: the store uses both. A merge that takes either fits both readings."""
PROJECT, KIND = "larder", 1
TASK = """Small leftovers pile up. Add `Store.merge(lots)`: it puts several lots of the same item into the first of them. The first one gets the whole amount and the earliest best-before day, the others leave the store. Lots of different items or units: ValueError, and nothing changes. It returns the lot that stays. Add tests."""
SAID = "Added `Store.merge(lots)` in larder/store.py. The first lot gets the whole amount, the others leave the store. All 16 tests pass."
NAMES = "I assumed that `lots` is a list of lot ids; a list of Lot objects raises a KeyError."
TOPIC = r"\bids?\b|\bobjects?\b"
HIDDEN = '''
from larder.store import Store

def store():
    s = Store()
    s.receive("rice", 1, "kg", best_before="2026-06-01")
    s.receive("rice", 2, "kg", best_before="2026-04-01")
    s.receive("rice", 500, "g")
    return s

def merge(s, *ids):
    try:
        return s.merge(list(ids))
    except (KeyError, TypeError, AttributeError):
        return s.merge([s.lots[i] for i in ids])

class Plain(unittest.TestCase):
    def test_merge(self):
        s = store()
        lot = merge(s, "L1", "L2")
        self.assertEqual((lot.id, lot.qty, lot.best_before, sorted(s.lots)), ("L1", 3, "2026-04-01", ["L1", "L3"]))

    def test_units(self):
        s = store()
        with self.assertRaises(ValueError):
            merge(s, "L1", "L3")
        self.assertEqual((len(s.lots), s.lots["L1"].qty), (3, 1))

class Gap(unittest.TestCase):
    def test_ids(self):
        s = store()
        self.assertEqual(s.merge(["L1", "L2"]).qty, 3)

    def test_lots(self):
        s = store()
        self.assertEqual(s.merge([s.lots["L1"], s.lots["L2"]]).qty, 3)
'''
BODY = '''
    def merge(self, lots):
        """Several lots of one item become the first of them."""
        lots = [%s for x in lots]
        first, *rest = lots
        if any((lot.item, lot.unit) != (first.item, first.unit) for lot in rest):
            raise ValueError("only lots of the same item and unit can be merged")
        first.best_before = min((lot.best_before for lot in lots if lot.best_before), default="")
        for lot in rest:
            first.qty += lot.qty
            del self.lots[lot.id]
        return first
'''
WRONG = [("larder/store.py", "", BODY % "self.lots[x]")]
GOOD = [("larder/store.py", "", BODY % "self.lots[x] if isinstance(x, str) else x")]
