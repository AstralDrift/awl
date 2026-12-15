"""The store's public functions."""
__all__ = ["fetch", "save", "delete", "keys"]

DB = {}


def fetch(key, default=None):
    """The value stored under key, or default."""
    return DB.get(key, default)


def save(key, value):
    DB[key] = value
    return value


def delete(key):
    return DB.pop(key, None)


def keys(prefix=""):
    return sorted(k for k in DB if k.startswith(prefix))
