"""What to buy."""


def shopping(store, par):
    """[(item, how much is missing)] for the items whose stock is below their par level, by name."""
    out = []
    for item, level in sorted(par.items()):
        have = store.amount(item)
        if have < level:
            out.append((item, level - have))
    return out
