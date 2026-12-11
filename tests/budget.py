"""The budget line that fresh mode (the default) ends each tool result with:
"\\n[time 7s, context 1100 of 1500]". Checks that compare a result exactly strip it here."""
import re


def strip(result):
    return re.sub(r"\n?\[time [^]]*\]\Z", "", result)
