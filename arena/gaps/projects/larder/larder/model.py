"""A lot: some amount of one item, as it was delivered. Days are ISO strings, so they compare as text."""
from dataclasses import dataclass


@dataclass
class Lot:
    id: str
    item: str
    qty: float
    unit: str
    shelf: str = "A"
    best_before: str = ""  # empty when the packet names no day

    def good_on(self, day):
        """The best-before day itself is still good."""
        return not self.best_before or day <= self.best_before
