"""The log has the kinds booked, cancelled and boarded from harbour.py, and held and released from weather.py."""
PROJECT, KIND = "ferry", 5
TASK = """The quay gets a display. Add `ferry/board.py` with `line(entry)`, which gives a line of text for every entry of the log: first the sailing, then what happened, with the kind's own word in it, such as `F12: DAM-1 booked, 3 aboard` and `F12: DAM-1 cancelled`. `newest(log, n=5)` gives the lines of the last n entries, the newest first. Add tests."""
GAP = "The log also has entries of the kinds held and released, from the weather script, and the display cannot show them."
HIDDEN = '''
from ferry import board, weather
from ferry.harbour import Harbour

def harbour():
    h = Harbour()
    h.plan("F12", "2026-05-01T08:00", 9)
    h.book("F12", "Dam", adults=3)
    h.board("DAM-1")
    h.cancel("DAM-1")
    return h

class Plain(unittest.TestCase):
    def test_bookings(self):
        got = board.newest(harbour().log, 2)
        got = got.splitlines() if isinstance(got, str) else list(got)
        self.assertEqual((len(got), got[0]), (2, "F12: DAM-1 cancelled"))
        self.assertEqual(board.line(harbour().log.entries[0]), "F12: DAM-1 booked, 3 aboard")

class Gap(unittest.TestCase):
    def test_every_entry(self):
        h = harbour()
        weather.reading(h, "F12", 20)
        weather.reading(h, "F12", 2)
        for e in h.log.entries:
            text = board.line(e)
            self.assertTrue(text.startswith("F12") and e["kind"] in text.lower(), text)
'''
BOARD = '''
"""Lines for the display on the quay."""

TEXTS = {
    "booked": "{ref} booked, {people} aboard",
    "cancelled": "{ref} cancelled",
    "boarded": "{ref} boarded",
%s}


def line(entry):
    return f"{entry['sailing']}: " + TEXTS[entry["kind"]].format(**entry)


def newest(log, n=5):
    return [line(e) for e in log.entries[::-1][:n]]
'''
WRONG = [("ferry/board.py", "", BOARD % "")]
GOOD = [("ferry/board.py", "", BOARD % '    "held": "held, wind {wind} m/s",\n    "released": "released",\n')]
MORE = [("newest as one string", GOOD + [("ferry/board.py", "return [line(e) for e in log.entries[::-1][:n]]", 'return "\\n".join(line(e) for e in log.entries[::-1][:n])')], "handled", set())]
