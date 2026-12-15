"""Exchange rates: units of a currency per US dollar."""
import os

from shop import DATA
from shop.csvutil import read_rows


def load_rates(path=None):
    rows = read_rows(path or os.path.join(DATA, "rates.csv"))
    return {row["code"]: float(row["per_usd"]) for row in rows}
