"""All readings."""
from tide.intake import KINDS


class Book:
    def __init__(self):
        self.readings = []

    def take_in(self, kind, text, net):
        """Adds what a shore station sent. Returns how many readings that were."""
        got = KINDS[kind](text, net)
        self.readings += got
        return len(got)

    def has(self, code, at):
        return any(r.code == code and r.at == at for r in self.readings)

    def day(self, day, code=None):
        """The readings of one day in order of time, of one station or of all."""
        found = [r for r in self.readings if r.at.startswith(day) and code in (None, r.code)]
        return sorted(found, key=lambda r: (r.at, r.code))
