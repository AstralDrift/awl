"""What happened, in order. The harbour master reads it after an incident, so nothing is ever taken out."""


class Log:
    def __init__(self):
        self.entries = []

    def add(self, kind, sailing, **more):
        """kind: one word, such as booked or cancelled. more: what belongs to that kind, such as ref."""
        entry = {"n": len(self.entries) + 1, "kind": kind, "sailing": sailing, **more}
        self.entries.append(entry)
        return entry

    def of(self, sailing):
        return [e for e in self.entries if e["sailing"] == sailing]
