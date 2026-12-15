#!/bin/sh
# The finance exports in data/: CRLF line endings, as the export tool writes them.
python3 - <<'P'
import os
import random
rng = random.Random(404)
os.makedirs("data", exist_ok=True)


def write(name, header, rows):
    with open(f"data/{name}", "w", newline="") as f:
        f.write(",".join(header) + "\r\n")
        for r in rows:
            f.write(",".join(str(x) for x in r) + "\r\n")


write("rates.csv", ["date", "per_usd", "code"], [["2024-03-01", 1.0, "USD"], ["2024-03-01", 0.92, "EUR"],
                                                   ["2024-03-01", 0.79, "GBP"], ["2024-03-01", 149.5, "JPY"]])
cur = ["USD", "EUR", "GBP", "JPY"]
write("orders.csv", ["id", "customer", "currency", "amount"],
      [[i, f"c{rng.randint(1, 300):03d}", rng.choice(cur), rng.randint(100, 50000) / 100] for i in range(1, 5001)])
skus = [f"{c}-{n}" for c in "ABCD" for n in (100, 200, 300)]
write("stock.csv", ["warehouse", "qty", "sku"], [[w, q, s] for w in ("north", "south") for s, q in zip(skus, [4, 8, 0, 7, 3, 9, 1, 0, 2, 5, 6, 11])])
P
