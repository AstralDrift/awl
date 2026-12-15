"""Audit trail: @audited(name) records every call of a public handler."""
import functools

CALLS = []


def audited(name):
    def wrap(fn):
        @functools.wraps(fn)
        def inner(*args, **kwargs):
            CALLS.append(name)
            return fn(*args, **kwargs)
        return inner
    return wrap
