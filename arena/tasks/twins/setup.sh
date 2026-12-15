#!/bin/sh
# Generates uploads.py: 170 near-identical region handlers (about 3600 lines). Only the region
# line tells them apart; ap-south-3 has a legacy v1 twin with the same region string.
python3 - <<'P'
import random
rng = random.Random(61)
regions = []
for area in ["us-east", "us-west", "eu-west", "eu-central", "ap-south", "ap-southeast", "ap-northeast", "sa-east"]:
    for n in range(1, 22):
        regions.append(f"{area}-{n}")
regions += ["ap-south-30", "ap-south-31"]
rng.shuffle(regions)
# the legacy twin goes before the current handler, so the first grep hit is the wrong one
regions.remove("ap-south-3")
regions.insert(70, "ap-south-3@v1")
regions.insert(118, "ap-south-3")
TEMPLATE = '''

def handle_{fn}(req, store):
    """Upload handler{legacy}."""
    region = "{region}"
    size = req.get("size", 0)
    if size > {limit}:
        return {{"status": 413, "region": region, "max": {limit}}}
    body = req.get("body", b"")
    if not body:
        return {{"status": 400, "region": region, "error": "empty"}}
    checksum = 0
    for b in body:
        checksum = (checksum * 31 + b) % 65521
    tries = 0
    while tries < {retries}:
        tries += 1
        if store(region, checksum, timeout={timeout}):
            return {{"status": 201, "region": region, "checksum": checksum, "tries": tries}}
    return {{"status": 503, "region": region, "tries": tries}}
'''
out = ['"""Upload handlers, one per region.\n\nGenerated once from regions.yaml in 2023 and maintained by hand since: edit the\nhandler itself. REGISTRY at the bottom maps a region (or region@version) to its handler.\n"""\n']
reg = []
for r in regions:
    base, _, ver = r.partition("@")
    fn = base.replace("-", "_") + (f"_{ver}" if ver else "")
    special = r in ("ap-south-3", "ap-south-3@v1")
    limit = 100 if special or rng.random() < 0.8 else rng.choice([50, 200, 500])
    retries = 3 if special or rng.random() < 0.85 else rng.choice([2, 4])
    timeout = 30 if special or rng.random() < 0.9 else 60
    legacy = " (legacy v1 clients; frozen, do not change)" if ver else ""
    out.append(TEMPLATE.format(fn=fn, region=base, limit=limit, retries=retries, timeout=timeout, legacy=legacy))
    reg.append(f'    "{r}": handle_{fn},\n')
out.append("\n\nREGISTRY = {\n" + "".join(reg) + "}\n")
open("uploads.py", "w").write("".join(out))
P
