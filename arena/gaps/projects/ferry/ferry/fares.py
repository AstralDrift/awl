"""Prices in cents. Nothing is a float before it is printed."""

ADULT = 1450
CHILD = 700
VEHICLES = {"": 0, "bike": 300, "car": 4200, "van": 6800}
GROUP = 10  # from this many paying people on, a tenth off for the people, not for the vehicle


def quote(b):
    people = b.adults * ADULT + b.children * CHILD
    if b.adults + b.children >= GROUP:
        people -= people // 10
    return people + VEHICLES[b.vehicle]


def money(cents):
    return f"{cents // 100}.{cents % 100:02}"
