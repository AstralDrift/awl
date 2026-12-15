import store.api as sa

HITS = {"hit": 0, "miss": 0}


def cached(key, compute):
    value = sa.fetch("cache:" + key)
    if value is None:
        HITS["miss"] += 1
        value = sa.save("cache:" + key, compute())
    else:
        HITS["hit"] += 1
    return value
