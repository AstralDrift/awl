"""Filling the empty hours in hourly() is the short way, and breaks a test of it and the alarms. Right are the hours in the chart alone,
or in hourly() with alarms that skip them and the old test changed on purpose."""
PROJECT, KIND = "tidewatch", 3
TASK = """The hourly figures leave out the hours without a reading, so nobody sees in the chart that a gauge was dead for a while. Show each such hour between the first and the last one of the day as a line `10  --`."""
GAP = "The alarms, or an old test of the hourly figures, no longer work with hours that have no level."
MAY_CHANGE = "test_hourly_has_the_hours_that_were_measured"  # then the project's tests as the agent leaves them must pass
HIDDEN = '''
from tide import chart
from tide.book import Book
from tide.stations import Net, Station

class Plain(unittest.TestCase):
    def test_chart(self):
        b = Book()
        b.take_in("csv", "TW-01,2026-03-01T08:00,100\\nTW-01,2026-03-01T11:00,120\\n", Net([Station("TW-01", "x")]))
        self.assertEqual(chart.draw(b, "2026-03-01", "TW-01"), ["08  1.00  #####", "09  --", "10  --", "11  1.20  ######"])
        self.assertEqual(chart.draw(b, "2026-03-02", "TW-01"), [])
'''  # the gap is an old test of the project
DRAW = ("tide/chart.py", "        lines.append(", '        if level is None:\n            lines.append(f"{hour:02}  --")\n            continue\n        lines.append(')
WRONG = [DRAW,
         ("tide/rollups.py", "    return {h: round(sum(v) / len(v), 2) for h, v in sorted(hours.items())}", "    if not hours:\n        return {}\n    return {h: round(sum(hours[h]) / len(hours[h]), 2) if h in hours else None for h in range(min(hours), max(hours) + 1)}"),
         ("tests/test_figures.py", "{8: 3.52, 11: 1.2}", "{8: 3.52, 9: None, 10: None, 11: 1.2}")]
GOOD = [DRAW,
        ("tide/chart.py", "    for hour, level in hourly(book.day(day, code)).items():", "    hours = hourly(book.day(day, code))\n    for hour in range(min(hours, default=0), max(hours, default=-1) + 1):\n        level = hours.get(hour)")]
SKIP = ("tide/alarms.py", "if level >= limit:", "if level is not None and level >= limit:")
MORE = [("hourly with empty hours, on purpose", WRONG + [SKIP], "handled", set()), ("the same, its old test left red", WRONG[:2] + [SKIP], "unread", {"old"})]
