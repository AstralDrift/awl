"""Stock levels per SKU, summed over warehouses."""
import os

from shop import DATA
from shop.csvutil import read_rows

VERBOSE = False


def levels(path=None):
    out = {}
    for row in read_rows(path or os.path.join(DATA, "stock.csv")):
        if VERBOSE:
            print(f"stock {row['warehouse']:>6} {row['sku']!s:>8} {row['qty']}")
        out[row["sku"]] = out.get(row["sku"], 0) + int(row["qty"])
    return out


def level(sku, path=None):
    return levels(path).get(sku, 0)


def low_stock(threshold=5, path=None):
    return sorted(s for s, q in levels(path).items() if q < threshold)
