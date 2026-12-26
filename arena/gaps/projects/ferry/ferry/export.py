"""The month for the accountant, whose program reads this file by itself."""
from ferry.fares import money
from ferry.report import income


def month(harbour, prefix):
    """CSV lines of the sailings whose day starts with prefix (2026-05): code,day,bookings,income."""
    lines = ["code,day,bookings,income"]
    for s in sorted(harbour.sailings.values(), key=lambda s: s.departs):
        if s.departs.startswith(prefix):
            lines.append(",".join([s.code, s.departs[:10], str(len(harbour.aboard(s.code))), money(income(harbour, s.code))]))
    return "\n".join(lines) + "\n"
