"""The budget line that fresh mode (the default) ends each tool result with:
"\\n[time 7s, context 1100 of 1500]". Checks that compare a result exactly strip it here."""
import re


def strip(result):
    return re.sub(r"\n?\[time [^]]*\]\Z", "", result)


def strip_raw(b):
    """The same for request bodies as they were sent (fake_sse.py --raw): the line inside JSON strings."""
    return re.sub(rb"\\n\[time [^\]\\]*\]", b"", b)
