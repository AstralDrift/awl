from net import http
from store import api

COUNTS = {"fetch": 0, "post": 0}


def export(key, url):
    value = api.fetch(key)
    COUNTS["fetch"] += 1
    http.fetch(url, method="POST", body=repr(value))
    COUNTS["post"] += 1
    return value
