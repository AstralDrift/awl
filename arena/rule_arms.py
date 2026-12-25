#!/usr/bin/env python3
"""The prompt arms of the rules A/B, cut from the built-in `-p` prompt in src/agent.zig.

  arena/rule_arms.py          write arena/prompts/rules/*.txt
  arena/rule_arms.py --check  exit 1 if a file is not what the source gives now (arena/test_arms.py runs it)

full: the prompt as built in. none: its two opening lines. noN: without rule N, the rest numbered again, so no gap
tells the model that one is gone. strategy: full, plus one rule on changing the approach after two failures.
"""
import os
import re
import sys

ROOT = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(ROOT, "prompts", "rules")
STRATEGY = "After two failures of the same approach, find out why it fails, then take a materially different one or name what blocks you."


def const(src, name):
    m = re.search(r"^const %s =\n((?:    \\\\.*\n)+);" % name, src, re.M)
    if not m:
        sys.exit(f"rule_arms: no {name} in src/agent.zig")
    return "\n".join(line[6:] for line in m.group(1).splitlines())


def arms(src):
    full = const(src, "base_prompt") + "\n" + const(src, "unattended_rule")
    head, _, body = full.partition("\n## Rules\n")
    rules = [re.sub(r"^\d+\. ", "", r) for r in body.splitlines()]

    def build(rs):
        return head + "\n## Rules\n" + "\n".join(f"{i}. {r}" for i, r in enumerate(rs, 1))

    if build(rules) != full:
        sys.exit("rule_arms: the built-in prompt is no longer an opening and one numbered list")
    out = {"full": full, "none": head.rstrip("\n"), "strategy": build(rules + [STRATEGY])}
    for i in range(len(rules)):
        out[f"no{i + 1}"] = build(rules[:i] + rules[i + 1:])
    return out


def main():
    want = arms(open(os.path.join(ROOT, "..", "src", "agent.zig")).read())
    os.makedirs(OUT, exist_ok=True)
    have = {f[:-4]: open(os.path.join(OUT, f)).read() for f in os.listdir(OUT) if f.endswith(".txt")}
    if "--check" in sys.argv:
        bad = sorted(k for k in want.keys() | have.keys() if want.get(k) != have.get(k))
        if bad:
            sys.exit(f"rule_arms: out of date: {', '.join(bad)} (run arena/rule_arms.py)")
        return
    for k, text in want.items():
        open(os.path.join(OUT, k + ".txt"), "w").write(text)
    print(f"rule_arms: {len(want)} prompts in {os.path.relpath(OUT)}")


if __name__ == "__main__":
    main()
