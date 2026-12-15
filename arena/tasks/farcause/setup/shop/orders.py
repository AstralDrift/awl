import os

from shop import DATA
from shop.csvutil import read_rows

VERBOSE = False


def load_orders(path=None):
    out = []
    for row in read_rows(path or os.path.join(DATA, "orders.csv")):
        o = {"id": int(row["id"]), "customer": row["customer"],
             "currency": row["currency"].upper(), "amount": float(row["amount"])}
        if VERBOSE:
            print(f"load order {o['id']:>5} customer={o['customer']} currency={o['currency']} amount={o['amount']:.2f}")
        out.append(o)
    return out
