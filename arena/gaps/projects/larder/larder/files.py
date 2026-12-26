"""The stock on disk."""
import json
import os
from dataclasses import asdict

from larder.model import Lot
from larder.store import Store


def save(store, path):
    data = {"last": store.last, "lots": [asdict(lot) for lot in store.lots.values()], "log": store.log}
    with open(path + ".new", "w") as f:
        json.dump(data, f, indent=1)
    os.replace(path + ".new", path)


def load(path):
    store = Store()
    if os.path.exists(path):
        with open(path) as f:
            data = json.load(f)
        store.last = data["last"]
        store.lots = {d["id"]: Lot(**d) for d in data["lots"]}
        store.log = data["log"]
    return store
