"""The stock and everything that is done with it."""
from larder.model import Lot


class NotEnough(Exception):
    pass


class Store:
    def __init__(self):
        self.lots = {}  # id: Lot
        self.log = []  # [what, lot id, item, amount]
        self.last = 0  # the number of the newest lot; numbers are never used again

    def note(self, what, lot, qty):
        self.log.append([what, lot.id, lot.item, qty])

    def receive(self, item, qty, unit, shelf="A", best_before=""):
        if qty <= 0:
            raise ValueError("a delivery needs an amount above 0")
        self.last += 1
        lot = Lot(f"L{self.last}", item.lower(), qty, unit, shelf, best_before)
        self.lots[lot.id] = lot
        self.note("received", lot, qty)
        return lot

    def lots_of(self, item):
        """The lots of an item, the one that goes off first at the front, those without a day at the end."""
        found = [lot for lot in self.lots.values() if lot.item == item.lower()]
        return sorted(found, key=lambda lot: lot.best_before or "9999")

    def amount(self, item):
        return sum(lot.qty for lot in self.lots_of(item))

    def take(self, item, qty, day):
        """Use an amount, across lots where one is too small. All of it or nothing."""
        good = [lot for lot in self.lots_of(item) if lot.good_on(day)]
        if sum(lot.qty for lot in good) < qty:
            raise NotEnough(f"not enough {item.lower()}")
        for lot in good:
            part = min(lot.qty, qty)
            if part > 0:
                lot.qty -= part
                qty -= part
                self.note("took", lot, part)

    def move(self, lot_id, shelf):
        self.lots[lot_id].shelf = shelf

    def discard(self, lot_id, why):
        lot = self.lots.pop(lot_id)
        self.note("discarded: " + why, lot, lot.qty)
        return lot
