"""Warnings."""
from tide.rollups import hourly


def check(book, net, day, limit):
    """[(code, hour, level)] where the mean of an hour is at the limit or above; one wave is no flood."""
    out = []
    for code in sorted(net.stations):
        for hour, level in hourly(book.day(day, code)).items():
            if level >= limit:
                out.append((code, hour, level))
    return out


def text(alarm, net):
    code, hour, level = alarm
    return f"{net.stations[code].name}: {level:.2f} m at {hour:02}h"
