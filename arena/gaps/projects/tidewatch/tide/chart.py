"""The day of one station, drawn with signs."""
from tide.rollups import hourly


def draw(book, day, code):
    """A line per hour: the hour, the level, and a sign for every 20 cm."""
    lines = []
    for hour, level in hourly(book.day(day, code)).items():
        lines.append(f"{hour:02}  {level:.2f}  {'#' * int(level * 5)}")
    return lines
