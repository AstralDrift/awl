import json
from dataclasses import dataclass


@dataclass
class Station:
    code: str
    name: str


@dataclass
class Reading:
    code: str  # the station's
    at: str  # 2026-03-01T08:10
    value: float  # metres


class Net:
    def __init__(self, stations):
        self.stations = {s.code: s for s in stations}

    @classmethod
    def load(cls, path):
        with open(path) as f:
            return cls([Station(**d) for d in json.load(f)])

    def knows(self, code):
        return code in self.stations
