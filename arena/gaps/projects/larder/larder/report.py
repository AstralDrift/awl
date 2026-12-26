"""Text for people."""


def number(x):
    return f"{x:.2f}".rstrip("0").rstrip(".")


def listing(store):
    """One line per lot, by shelf, then by item."""
    lots = sorted(store.lots.values(), key=lambda lot: (lot.shelf, lot.item, lot.best_before or "9999"))
    lines = []
    for lot in lots:
        if lot.qty <= 0:
            continue
        lines.append(f"{lot.id}  {lot.item}  {number(lot.qty)} {lot.unit}  {lot.shelf}  {lot.best_before or '-'}")
    return lines
