"""Keeps the stock tidy. The program runs this before each command."""


def sweep(store, day):
    """Lots that are used up leave without a word, lots past their day are discarded. Returns the ids."""
    gone = []
    for lot in list(store.lots.values()):
        if lot.qty <= 0:
            del store.lots[lot.id]
        elif not lot.good_on(day):
            store.discard(lot.id, "past its day")
        else:
            continue
        gone.append(lot.id)
    return gone
