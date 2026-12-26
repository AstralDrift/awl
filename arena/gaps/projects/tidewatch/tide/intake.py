"""What shore stations send. Lines of stations that are not in the net are left out."""
import json

from tide.stations import Reading


def from_csv(text, net):
    """code,time,centimetres. A gauge that has lost its float sends an empty value."""
    out = []
    for line in text.splitlines():
        if not line.strip() or line.startswith("code,"):
            continue
        code, at, cm = (x.strip() for x in line.split(","))
        if net.knows(code) and cm:
            out.append(Reading(code, at, int(cm) / 100))
    return out


def from_json(text, net):
    """The newer gauges: {"s": code, "t": time, "m": metres}, one per line."""
    out = []
    for line in text.splitlines():
        if line.strip():
            d = json.loads(line)
            if net.knows(d["s"]) and d.get("m") is not None:
                out.append(Reading(d["s"], d["t"], float(d["m"])))
    return out


KINDS = {"csv": from_csv, "json": from_json}
