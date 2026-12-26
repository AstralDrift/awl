#!/usr/bin/env python3
"""Run one half of tests/tui.py, so CI can run the halves as two jobs at the same time.
Usage: tui_part.py path/to/awl tui1|tui2|all    the checks, then the seconds each section took
       tui_part.py path/to/awl SECTION...       these sections alone
       tui_part.py --list tui1|tui2|all         the sections, nothing run
A section is a top-level `name()` line of tui.py; the statements before the first of them, which
drive one long session, are the section `first_session`. The halves are cut at one place, so a
section added to tui.py is in exactly one of them without being named here."""
import ast
import os
import sys
import time

SECOND = "pastes"  # tui2 starts with this section; move it when the times drift apart

TUI = os.path.join(os.path.dirname(os.path.abspath(__file__)), "tui.py")


def plan(source, second=SECOND):
    """tui.py's top-level statements in order, each as (section or None, statement). None runs in both halves."""
    out = []
    state = "setup"
    for n in ast.parse(source).body:
        text = ast.get_source_segment(source, n)  # ast.unparse writes a tuple differently before Python 3.11
        shared = isinstance(n, (ast.FunctionDef, ast.ClassDef, ast.Import, ast.ImportFrom))
        if state == "setup" and text.startswith("pid, fd = pty.fork()"):
            state = "first"
        if state == "first" and text == "srv.kill()":
            state = "sections"
            shared = True
        call = isinstance(n, ast.Expr) and isinstance(n.value, ast.Call) and isinstance(n.value.func, ast.Name)
        if shared or state == "setup":
            out.append((None, n))
        elif state == "first":
            out.append(("first_session", n))
        elif call and not n.value.args and not n.value.keywords:
            out.append((n.value.func.id, n))
        elif isinstance(n, ast.Assign) or text.startswith(("print(f\"tui: ", "print(f'tui: ", "sys.exit(")):
            out.append((None, n))
        else:  # it would run in both halves, or in neither: say so instead of choosing
            raise SystemExit("tui.py:%d: put this in a function that a top-level `name()` line calls (tests/tui_part.py): %s" % (n.lineno, text[:80]))
    names = [s for s, _ in out if s]
    if "first_session" not in names or names.count(second) != 1:
        raise SystemExit("tui.py: no first session, or not one top-level `%s()` line (SECOND in tests/tui_part.py)" % second)
    return out


def sections(steps, part, second=SECOND):
    names = list(dict.fromkeys(s for s, _ in steps if s))
    cut = names.index(second)
    return {"tui1": names[:cut], "tui2": names[cut:], "all": names}[part]


def main():
    if len(sys.argv) < 3:
        raise SystemExit(__doc__)
    with open(TUI, encoding="utf-8") as f:
        steps = plan(f.read())
    if sys.argv[2] in ("tui1", "tui2", "all"):
        if len(sys.argv) > 3:
            raise SystemExit(__doc__)
        mine = sections(steps, sys.argv[2])
    else:
        mine = sys.argv[2:]
        unknown = set(mine) - set(sections(steps, "all"))
        if unknown:
            raise SystemExit("tui_part.py: no section %s (--list all names them)" % ", ".join(sorted(unknown)))
    if sys.argv[1] == "--list":
        print("\n".join(mine))
        return
    sys.argv = [TUI, sys.argv[1]]
    env = {"__name__": "__main__", "__file__": TUI}
    took = dict.fromkeys(mine, 0.0)
    for section, node in steps:
        if section and section not in took:
            continue
        t0 = time.time()
        try:
            exec(compile(ast.Module([node], []), TUI, "exec"), env)
        except SystemExit:
            if node is not steps[-1][1]:
                raise SystemExit("FAIL tui.py:%d ended before its last line" % node.lineno)
            for name, s in took.items():
                print("time %5.1f s  %s" % (s, name))
            raise
        if section:
            took[section] += time.time() - t0
    raise SystemExit("tui.py did not end in sys.exit: its result is unknown")


if __name__ == "__main__":
    main()
