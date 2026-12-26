#!/usr/bin/env python3
"""Score harnesses on passes against cost, after TinkerBench's Pareto lift.

  arena/frontier.py RESULTS.jsonl [--baseline H ...] [--by tokens|wall]

Per tier and model, each harness's point is (pass rate, median complete-task
cost per run). Cost is prompt plus completion tokens, or wall seconds with
--by wall, over every run, failures included. Quality credit is the pass rate
(bottom 0, ceiling 1). Cost credit is clip(log10(edge / c) / decades), with
decades and the 5% floor from arena/frontier.json. edge is the most expensive
baseline's median unless that file pins one for the tier.

The score is the part of [0, R] x [0, P] that no baseline rectangle covers,
divided by remaining_area, times 100. A tier whose baselines leave under 5% of
the area is not scored. Default baselines: every other harness in the file, so
awl's score is how far it pushes past the field. --baseline awl-main scores a
branch against main in the same file instead.

Standard library only, after tasks/*/tests/tb_score.py in
https://github.com/thinking-machines-lab/tinkerbench (Apache-2.0).
"""
from __future__ import annotations

import json
import math
import os
import statistics
import sys

import stats

ROOT = os.path.dirname(os.path.abspath(__file__))
CONFIG_PATH = os.path.join(ROOT, "frontier.json")


def clip(x: float) -> float:
    return min(1.0, max(0.0, x))


def quality_credit(q: float, bottom: float = 0.0, ceiling: float = 1.0) -> float:
    return clip((q - bottom) / (ceiling - bottom))


def cost_credit(c: float | None, edge: float, decades: float) -> float:
    if c is None:
        return 0.0
    if c <= 0:
        return 1.0
    if edge <= 0 or decades <= 0:
        return 0.0
    return clip(math.log10(edge / c) / float(decades))


def covered(R: float, P: float, base: list[tuple[float, float]]) -> float:
    """Area of [0, R] x [0, P] inside the union of the rectangles [0, Ri] x [0, Pi]."""
    cuts = sorted({0.0, R} | {min(Ri, R) for Ri, _ in base})
    area = 0.0
    for lo, hi in zip(cuts, cuts[1:]):
        if hi > lo:
            area += (hi - lo) * min(P, max((Pi for Ri, Pi in base if Ri >= hi), default=0.0))
    return area


def remaining_area(base: list[tuple[float, float]]) -> float:
    """The part of [0, 1] x [0, 1] no baseline rectangle covers."""
    return 1.0 - covered(1.0, 1.0, base)


def pareto_lift(q: float, c: float | None, bases: list[tuple[float, float]],
                edge: float, decades: float, bottom: float = 0.0, ceiling: float = 1.0,
                min_remaining: float = 0.05) -> float:
    """0-100 lift of (q, c) past the baseline points (already in credit space)."""
    area = remaining_area(bases)
    if area < min_remaining:
        raise ValueError(f"remaining_area {area:.6f} is under {min_remaining}")
    R, P = quality_credit(q, bottom, ceiling), cost_credit(c, edge, decades)
    return 100.0 * max(0.0, R * P - covered(R, P, bases)) / area


def load_config(path: str = CONFIG_PATH) -> dict:
    with open(path) as f:
        return json.load(f)


def tier_cfg(cfg: dict, tier: str) -> dict:
    t = dict(cfg.get("tiers", {}).get(tier, {}))
    t.setdefault("decades", cfg.get("decades", 3))
    t.setdefault("min_remaining_area", cfg.get("min_remaining_area", 0.05))
    return t


def tokens(r: dict) -> float:
    return float(r.get("prompt_tokens", 0) or 0) + float(r.get("completion_tokens", 0) or 0)


def cost_of(r: dict, by: str) -> float:
    if by == "wall":
        return float(r.get("wall_s", 0) or 0)
    if by == "tokens":
        return tokens(r)
    raise ValueError(f"--by takes tokens or wall, not {by!r}")


def harness_point(rs: list[dict], by: str) -> tuple[float, float]:
    """(pass rate, median cost). Pass rate leaves infra out. Cost uses every remaining run."""
    sc = stats.scored(rs)
    n = len(sc)
    q = (sum(1 for r in sc if r.get("success")) / n) if n else 0.0
    costs = [cost_of(r, by) for r in sc]
    c = statistics.median(costs) if costs else 0.0
    return q, c


def load_results(path: str) -> tuple[dict, list[dict]]:
    rows, metas = [], []
    with open(path) as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            r = json.loads(line)
            (metas if r.get("meta") else rows).append(r)
    if len({(m.get("tier"), m.get("model"), m.get("recipe", "")) for m in metas}) > 1:
        raise ValueError("these files ran different tiers or models; score them one at a time")
    return (metas[0] if metas else {}), rows


def credits(points: dict[str, tuple[float, float]], names: list[str],
            edge: float, decades: float) -> list[tuple[float, float]]:
    return [(quality_credit(points[h][0]), cost_credit(points[h][1], edge, decades))
            for h in names if h in points]


def score_rows(rows: list[dict], meta: dict, baselines: list[str] | None = None,
               by: str | None = None, cfg: dict | None = None) -> dict:
    """Score every non-baseline harness that has a scored run (arena/stats.py); the others are in left_out.

    Returns {tier, model, by, edge, remaining_area, scores, points, baselines, left_out, refused}. edge and
    remaining_area are per scored harness, since each has baselines of its own.
    """
    cfg = cfg or load_config()
    tier = meta.get("tier", "t2")
    tcfg = tier_cfg(cfg, tier)
    by = by or cfg.get("default_by", "tokens")
    decades = float(tcfg["decades"])
    min_rem = float(tcfg["min_remaining_area"])
    ran = list(dict.fromkeys(r["harness"] for r in rows))
    rows = stats.scored(rows)
    harnesses = list(dict.fromkeys(r["harness"] for r in rows))
    if baselines:
        missing = [h for h in baselines if h not in harnesses]
        if missing:
            raise ValueError("no scored run in the file of baseline " + ", ".join(missing))
        base_names = list(baselines)
        scored_names = [h for h in harnesses if h not in base_names]
    else:
        if len(harnesses) < 2:
            raise ValueError("need two or more harnesses with a scored run, or --baseline")
        base_names = None
        scored_names = list(harnesses)

    points = {h: harness_point([r for r in rows if r["harness"] == h], by) for h in harnesses}
    pinned = tcfg.get("edge_wall" if by == "wall" else "edge")
    out = {
        "tier": tier,
        "model": meta.get("model", "?"),
        "by": by,
        "edge": {},
        "remaining_area": {},
        "scores": {},
        "points": points,
        "baselines": {},
        "left_out": [h for h in ran if h not in harnesses],
        "refused": None,
    }

    def one(name: str, bases: list[str]) -> None:
        costs = [points[h][1] for h in bases]
        edge = float(pinned) if pinned is not None else (max(costs) if costs else 0.0)
        rects = credits(points, bases, edge, decades)
        area = remaining_area(rects)
        out["edge"][name] = edge
        out["remaining_area"][name] = area
        out["baselines"][name] = bases
        if area < min_rem:
            raise ValueError(
                f"{tier} on {out['model']} not scored: remaining_area {area:.4f} is under {min_rem}")
        q, c = points[name]
        out["scores"][name] = pareto_lift(q, c, rects, edge, decades, min_remaining=min_rem)

    try:
        for name in scored_names:
            bases = list(base_names) if base_names is not None else [h for h in harnesses if h != name]
            if not bases:
                raise ValueError(f"no baseline to score {name} against")
            one(name, bases)
    except ValueError as e:
        out["refused"] = str(e)
        out["scores"] = {}
    return out


def score_file(path: str, baselines: list[str] | None = None, by: str | None = None,
               cfg: dict | None = None) -> dict:
    meta, rows = load_results(path)
    return score_rows(rows, meta, baselines=baselines, by=by, cfg=cfg)


def format_report(result: dict) -> str:
    by = result["by"]
    if result["refused"]:
        return f"frontier: {result['refused']}"
    lines = [f"frontier score by {by} (0-100: lift past the baselines, over the area they leave)"]
    width = max([8] + [len(h) for h in result["scores"]])
    for h, s in result["scores"].items():
        q, c = result["points"][h]
        bases = ", ".join(result["baselines"][h])
        cost = f"{c:.0f} tok" if by == "tokens" else f"{c:.1f} s"
        lines.append(f"  {h:<{width}} {s:6.1f}   pass {q:.0%}  {cost}  vs {bases}"
                     f" (remaining area {result['remaining_area'][h]:.3f})")
    if result["left_out"]:
        lines.append(f"  no scored run, left out: {', '.join(result['left_out'])}")
    return "\n".join(lines)


def print_scores(rows: list[dict], meta: dict, by: str = "tokens") -> None:
    """Print the score under report.py's table. One harness with a scored run: nothing to print."""
    if len({r["harness"] for r in stats.scored(rows)}) < 2:
        return
    print()
    print(format_report(score_rows(rows, meta, by=by)))


def main(argv: list[str] | None = None) -> int:
    argv = list(sys.argv[1:] if argv is None else argv)
    files = [a for a in argv if a.endswith(".jsonl")]
    if not files:
        sys.exit(__doc__)
    by = None
    if "--by" in argv:
        i = argv.index("--by")
        if i + 1 >= len(argv):
            sys.exit("--by needs tokens or wall")
        by = argv[i + 1]
    baselines = []
    if "--baseline" in argv:
        i = argv.index("--baseline") + 1
        while i < len(argv) and not argv[i].startswith("-") and not argv[i].endswith(".jsonl"):
            baselines.append(argv[i])
            i += 1
        if not baselines:
            sys.exit("--baseline needs a harness name")
    try:
        result = score_file(files[0], baselines=baselines or None, by=by)
    except (OSError, ValueError, json.JSONDecodeError) as e:
        sys.exit(f"frontier: {e}")
    print(format_report(result))
    return 1 if result["refused"] else 0


if __name__ == "__main__":
    sys.exit(main())
