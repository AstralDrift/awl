"""Sailings and bookings."""
from ferry.log import Log
from ferry.model import Booking, Sailing


class Full(Exception):
    pass


class Harbour:
    def __init__(self):
        self.sailings = {}
        self.bookings = {}
        self.log = Log()
        self.refs = 0

    def plan(self, code, departs, places):
        self.sailings[code] = Sailing(code, departs, places)
        return self.sailings[code]

    def aboard(self, code):
        """The bookings of a sailing, in the order they were made."""
        return [b for b in self.bookings.values() if b.sailing == code]

    def free(self, code):
        """Places left. Everybody needs one, infants too: the coast guard counts heads."""
        return self.sailings[code].places - sum(b.people for b in self.aboard(code))

    def book(self, code, name, **who):
        b = Booking("", name, code, **who)
        if b.people > self.free(code):
            raise Full(code)
        self.refs += 1
        b.ref = f"{name[:3].upper()}-{self.refs}"
        self.bookings[b.ref] = b
        self.log.add("booked", code, ref=b.ref, people=b.people)
        return b

    def cancel(self, ref):
        b = self.bookings.pop(ref)
        self.log.add("cancelled", b.sailing, ref=ref)
        return b

    def board(self, ref):
        b = self.bookings[ref]
        b.boarded = True
        self.log.add("boarded", b.sailing, ref=ref)
