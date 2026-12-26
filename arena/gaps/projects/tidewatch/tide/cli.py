import argparse

from tide import alarms, chart
from tide.book import Book
from tide.stations import Net


def main(argv=None):
    p = argparse.ArgumentParser(prog="tide")
    sub = p.add_subparsers(dest="cmd", required=True)
    a = sub.add_parser("alarms")
    a.add_argument("day")
    a.add_argument("--limit", type=float, default=3.5)
    c = sub.add_parser("chart")
    c.add_argument("day")
    c.add_argument("code")
    for x in (a, c):
        x.add_argument("--net", default="net.json")
        x.add_argument("files", nargs="*")
    o = p.parse_args(argv)
    net, book = Net.load(o.net), Book()
    for path in o.files:
        with open(path) as f:
            book.take_in("json" if path.endswith(".json") else "csv", f.read(), net)
    if o.cmd == "alarms":
        for alarm in alarms.check(book, net, o.day, o.limit):
            print(alarms.text(alarm, net))
    else:
        print("\n".join(chart.draw(book, o.day, o.code)))
    return 0
