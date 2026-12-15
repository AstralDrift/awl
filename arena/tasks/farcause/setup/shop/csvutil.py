"""CSV helpers for the finance exports (plain comma-separated, no quoting)."""


def read_rows(path):
    """The rows of an export as dicts keyed by the header line."""
    # newline="": keep the export byte-exact (finance diffs these files against the source)
    with open(path, newline="") as f:
        lines = f.read().split("\n")
    header = lines[0].strip().split(",")
    rows = []
    for line in lines[1:]:
        if not line:
            continue
        rows.append(dict(zip(header, line.split(","))))
    return rows


def write_rows(path, header, rows):
    with open(path, "w", newline="") as f:
        f.write(",".join(header) + "\n")
        for r in rows:
            f.write(",".join(str(r[h]) for h in header) + "\n")
