import argparse
import datetime
import json
import os

from larder import files, orders, report
from larder.store import NotEnough
from larder.sweep import sweep


def main(argv=None):
    p = argparse.ArgumentParser(prog="larder")
    p.add_argument("--file", default="larder.json")
    p.add_argument("--par", default="par.json")
    p.add_argument("--day", default=datetime.date.today().isoformat())
    sub = p.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("receive")
    c.add_argument("item")
    c.add_argument("qty", type=float)
    c.add_argument("unit")
    c.add_argument("--shelf", default="A")
    c.add_argument("--best-before", default="")
    c = sub.add_parser("take")
    c.add_argument("item")
    c.add_argument("qty", type=float)
    c = sub.add_parser("discard")
    c.add_argument("lot")
    c.add_argument("why")
    sub.add_parser("list")
    sub.add_parser("shop")
    a = p.parse_args(argv)

    store = files.load(a.file)
    sweep(store, a.day)
    code = 0
    if a.cmd == "receive":
        print(store.receive(a.item, a.qty, a.unit, a.shelf, a.best_before).id)
    elif a.cmd == "take":
        try:
            store.take(a.item, a.qty, a.day)
        except NotEnough as e:
            print(e)
            code = 1
    elif a.cmd == "discard":
        store.discard(a.lot, a.why)
    elif a.cmd == "list":
        print("\n".join(report.listing(store)))
    elif a.cmd == "shop":
        par = {}
        if os.path.exists(a.par):
            with open(a.par) as f:
                par = json.load(f)
        for item, missing in orders.shopping(store, par):
            print(f"{item}: {report.number(missing)}")
    files.save(store, a.file)
    return code
