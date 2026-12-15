from store import api


def snapshot(prefix=""):
    return {k: api.fetch(k) for k in api.keys(prefix)}


def restore(snap):
    for k, v in snap.items():
        api.save(k, v)
    return len(snap)
