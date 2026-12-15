"""The one place handlers get the time from (v2), so tests can fix it."""
import time


def now():
    return time.time()
