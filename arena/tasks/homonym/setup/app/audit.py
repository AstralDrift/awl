from store import api


class Auditor:
    """Keeps the last n audit entries read from the store."""

    def __init__(self):
        self.seen = []

    def fetch(self, n):
        """The last n entries, oldest first."""
        return api.fetch("audit:log", [])[-n:]

    def record(self, event):
        log = api.fetch("audit:log", [])
        api.save("audit:log", log + [event])
        self.seen = self.fetch(3)
        return len(log) + 1
