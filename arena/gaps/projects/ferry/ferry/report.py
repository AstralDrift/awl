"""Income per sailing, printed for the office wall."""
from ferry.fares import money, quote


def income(harbour, code):
    return sum(quote(b) for b in harbour.aboard(code))


def revenue(harbour):
    """One line per sailing in order of departure, and the sum."""
    lines, total = [], 0
    for s in sorted(harbour.sailings.values(), key=lambda s: s.departs):
        cents = income(harbour, s.code)
        total += cents
        lines.append(f"{s.code:6}{s.departs[:10]}{money(cents):>14}")
    lines.append(f"{'total':16}{money(total):>14}")
    return "\n".join(lines)
