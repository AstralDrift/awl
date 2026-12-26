"""Days are ISO strings: they compare as text, and these two count with them."""
import datetime


def plus(day, n):
    return (datetime.date.fromisoformat(day) + datetime.timedelta(days=n)).isoformat()


def between(first, last):
    """How many days last is after first; negative when it is before."""
    return (datetime.date.fromisoformat(last) - datetime.date.fromisoformat(first)).days
