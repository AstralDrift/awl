from dataclasses import dataclass


@dataclass
class Sailing:
    code: str
    departs: str  # local time, 2026-05-01T08:00
    places: int
    held: bool = False  # waits for better weather


@dataclass
class Booking:
    ref: str
    name: str
    sailing: str
    adults: int = 1
    children: int = 0
    infants: int = 0  # on a lap: they pay nothing, but the life jackets are counted
    vehicle: str = ""
    boarded: bool = False

    @property
    def people(self):
        return self.adults + self.children + self.infants
