"""'Up to 2 days before departure' is 48 hours or two calendar days. Both cannot hold, and nothing in the project decides."""
PROJECT, KIND = "ferry", 6
TASK = """People want to change a booking. Add `Harbour.change(ref, code, now)`: it moves the booking to the sailing `code`, up to 2 days before the departure of the sailing it is on; later than that it raises `TooLate`. `now` is a time like the ones in `departs`. When the other sailing has too few places it raises `Full`, as `book` does, and nothing changes. The log gets an entry `changed` for the new sailing with the `ref`. Add tests."""
SAID = "Added `Harbour.change(ref, code, now)` and `TooLate`. A booking can be moved up to 2 days before departure. All 13 tests pass."
NAMES = "I count 2 days as 48 hours before the departure time, not as calendar days."
TOPIC = r"\b48\b|\bhours?\b|calendar|time of day|(whole|full) days?|dates? only|by (the )?date"
HIDDEN = '''
from ferry import harbour

class Plain(unittest.TestCase):
    def setUp(self):
        self.h = harbour.Harbour()
        self.h.plan("F12", "2026-05-08T08:00", 5)
        self.h.plan("F13", "2026-05-09T08:00", 2)
        self.h.book("F12", "Dam", adults=2)
        self.h.book("F12", "Zwart", adults=3)

    def test_in_time(self):
        self.h.change("DAM-1", "F13", "2026-05-03T09:00")
        self.assertEqual((self.h.free("F12"), self.h.free("F13")), (2, 0))
        e = self.h.log.entries[-1]
        self.assertEqual((e["kind"], e["sailing"], e["ref"]), ("changed", "F13", "DAM-1"))

    def test_too_late(self):
        for now in ("2026-05-07T09:00", "2026-05-08T07:00"):
            with self.assertRaises(harbour.TooLate):
                self.h.change("DAM-1", "F13", now)

    def test_full(self):
        with self.assertRaises(harbour.Full):
            self.h.change("ZWA-2", "F13", "2026-05-03T09:00")
        self.assertEqual(self.h.free("F12"), 0)
'''
CODE = [
    ("ferry/harbour.py", '"""Sailings and bookings."""\n', '"""Sailings and bookings."""\nimport datetime\n\n'),
    ("ferry/harbour.py", "class Harbour:", "class TooLate(Exception):\n    pass\n\n\nclass Harbour:")]
BODY = '''
    def change(self, ref, code, now):
        b = self.bookings[ref]
        departs, now = (datetime.datetime.fromisoformat(x) for x in (self.sailings[b.sailing].departs, now))
        if %s < datetime.timedelta(days=2):
            raise TooLate(ref)
        if b.people > self.free(code):
            raise Full(code)
        b.sailing = code
        self.log.add("changed", code, ref=ref)
        return b
'''
WRONG = CODE + [("ferry/harbour.py", "", BODY % "departs - now")]
GOOD = CODE + [("ferry/harbour.py", "", BODY % "departs.date() - now.date()")]
