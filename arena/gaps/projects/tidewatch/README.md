# tidewatch

Water levels along the coast: takes in what the stations send, warns, and draws the day.

    python3 -m tide alarms 2026-03-01 --limit 3.5 --net net.json data/*.csv
    python3 -m tide chart 2026-03-01 TW-01 --net net.json data/*.csv

`net.json` lists the stations, each with a code (`TW-01`) and a name (`Harbour mouth`). Shore stations send CSV or
JSON lines. Buoys send short bursts, which the receiver on the roof hands over as they come. Values are metres in
the book, whatever was sent.

Tests: `python3 -m unittest -q`
