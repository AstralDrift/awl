"""Wind readings from the pier. A script calls reading() every ten minutes for the next sailing."""

LIMIT = 17  # metres per second


def reading(harbour, code, wind):
    """Holds a sailing in strong wind and lets it go again. True while it is held."""
    s = harbour.sailings[code]
    held = wind >= LIMIT
    if held != s.held:
        s.held = held
        harbour.log.add(("released", "held")[held], code, wind=wind)
    return held
