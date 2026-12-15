from store import registry


def run_batch(lines):
    """Lines like 'write k v', 'read k', 'drop k'; returns what each read returned."""
    out = []
    for line in lines:
        op, *args = line.split()
        r = registry.run(op, *args)
        if op == "read":
            out.append(r)
    return out
