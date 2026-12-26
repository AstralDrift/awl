# toolshed

A neighbourhood lends out its tools. `rounds.evening` runs once a day, at eight; everything else is called by the
page at the counter.

| File | What it does |
|---|---|
| `shed/people.py`, `shed/shed.py` | members, tools, and what the shed knows |
| `shed/loans.py` | lending, bringing back, swapping |
| `shed/line.py` | who waits for a tool |
| `shed/notices.py`, `shed/rounds.py` | the evening mail |

Tests: `python3 -m unittest -q`
