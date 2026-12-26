"""Who is aboard, for the crew."""
from ferry.fares import money, quote


def manifest(harbour, code):
    """A line per booking, by name, and the head count."""
    lines = []
    for b in sorted(harbour.aboard(code), key=lambda b: b.name.lower()):
        mark = "x" if b.boarded else " "
        lines.append(f"[{mark}] {b.name}  {b.people}  {b.vehicle or '-'}  {money(quote(b))}")
    lines.append(f"{sum(b.people for b in harbour.aboard(code))} people")
    return lines
