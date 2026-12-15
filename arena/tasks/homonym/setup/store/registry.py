"""Store operations by name, for the batch runner."""
from store import api

OPS = {"read": "fetch", "write": "save", "drop": "delete"}


def run(op, *args):
    return getattr(api, OPS[op])(*args)
