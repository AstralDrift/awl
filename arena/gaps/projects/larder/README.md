# larder

Keeps the stock of a community kitchen in one JSON file.

    python3 -m larder receive rice 5 kg --shelf B --best-before 2026-09-01
    python3 -m larder take rice 1.5
    python3 -m larder list
    python3 -m larder shop

A delivery is a *lot*: an amount of one item with its own shelf and best-before day. `take` uses the lot that
goes off first. `shop` compares the stock with the par levels in `par.json`. `--day` sets another day than today.

Tests: `python3 -m unittest -q`
