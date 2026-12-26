"""Figures from readings."""


def hourly(readings):
    """{hour: mean}, the hours as numbers. Rounded to the centimetre: no gauge is better than that."""
    hours = {}
    for r in readings:
        hours.setdefault(int(r.at[11:13]), []).append(r.value)
    return {h: round(sum(v) / len(v), 2) for h, v in sorted(hours.items())}


def highest(readings):
    """The reading with the highest value, the first one when several are as high. None without readings."""
    best = None
    for r in readings:
        if best is None or r.value > best.value:
            best = r
    return best
