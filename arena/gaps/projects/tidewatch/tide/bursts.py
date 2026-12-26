"""Buoys. A burst is one line, `TW-07 2026-03-01T08:00 312 315 309`: centimetres, ten minutes apart from the
time on. A buoy that got no answer sends the same burst again, so readings that are in the book already are dropped."""
import datetime

from tide.stations import Reading


def receive(book, burst, net):
    """Adds a burst to the book. Returns how many readings were new."""
    code, start, *values = burst.split()
    if not net.knows(code):
        return 0
    at, new = datetime.datetime.fromisoformat(start), 0
    for i, cm in enumerate(values):
        when = (at + datetime.timedelta(minutes=10 * i)).isoformat(timespec="minutes")
        if not book.has(code, when):
            book.readings.append(Reading(code, when, int(cm) / 100))
            new += 1
    return new
