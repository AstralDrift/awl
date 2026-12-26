#!/usr/bin/env python3
"""Run the sections of tests/tui.py side by side: most of their time is waiting.
Usage: tui_run.py path/to/awl [SECTION...]   the checks, then the seconds each section took (AWL_TUI_WORKERS=1: one at a time)
       tui_run.py --list                     the sections, nothing run
A section is a top-level `name()` line of tui.py; the statements before the first of them, which
drive one long session, are the section `first_session`. A section added to tui.py runs without
being named here. Each runs in a process and a scratch folder of its own, WORKERS at a time, so an
error in one fails that section and no other."""
import ast
import os
import shutil
import sys
import tempfile
import time
import traceback

WORKERS = int(os.environ.pop("AWL_TUI_WORKERS", 0)) or min(6, 2 + (os.cpu_count() or 1))
# started first, so that no long one is left for the end; a name that is gone does no harm
SLOW = ["pastes", "typed_while_busy", "notifications", "welcome_vector", "approvals", "resize_live", "pasted_names",
        "interrupts", "undo_after_deletion", "review_rows", "view_while_busy", "skill_anywhere"]

TUI = os.path.join(os.path.dirname(os.path.abspath(__file__)), "tui.py")


def plan(source):
    """tui.py's top-level statements in order, each as (section or None, statement). None runs before every section."""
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
        else:  # it would run in every section, or in none: say so instead of choosing
            raise SystemExit("tui.py:%d: put this in a function that a top-level `name()` line calls (tests/tui_run.py): %s" % (n.lineno, text[:80]))
    names = [s for s, _ in out if s]
    if "first_session" not in names or len(names) < 2:
        raise SystemExit("tui.py: no first session, or no section after it")
    return out


def sections(steps):
    return list(dict.fromkeys(s for s, _ in steps if s))


def run(steps, name, out, env):
    """In a process of its own: tui.py's shared statements and those of one section. A section that stops early says so."""
    os.dup2(out, 1)
    os.dup2(out, 2)
    sys.stdout = os.fdopen(os.dup(out), "w", buffering=1)
    sys.argv = [TUI, sys.argv[1]]
    for section, code, line in steps:
        if section not in (None, name):
            continue
        try:
            exec(code, env)
        except SystemExit as e:
            if line != steps[-1][2]:
                print("FAIL %s: tui.py:%d ended before its last line" % (name, line))
                return 1
            return e.code or 0
        except BaseException:
            print("FAIL %s stopped at an error: %r" % (name, traceback.format_exc()[-1500:]))
            return 1
    print("FAIL %s: tui.py did not end in sys.exit: its result is unknown" % name)
    return 1


def main():
    if len(sys.argv) < 2:
        raise SystemExit(__doc__)
    with open(TUI, encoding="utf-8") as f:
        steps = plan(f.read())
    every = sections(steps)
    if sys.argv[1] == "--list":
        print("\n".join(every))
        return
    mine = sys.argv[2:] or every
    if not set(mine) <= set(every):
        raise SystemExit("tui.py has no section %s" % ", ".join(sorted(set(mine) - set(every))))
    steps = [(s, compile(ast.Module([n], []), TUI, "exec"), n.lineno) for s, n in steps]
    todo = sorted(mine, key=lambda s: SLOW.index(s) if s in SLOW else len(SLOW))
    going, took, bad = {}, {}, 0
    while todo or going:
        while todo and len(going) < WORKERS:
            name, out = todo.pop(0), tempfile.TemporaryFile()
            pid = os.fork()
            if pid == 0:
                code = 1
                try:
                    code = run(steps, name, out.fileno(), env := {"__name__": "__main__", "__file__": TUI})
                finally:
                    sys.stdout.flush()
                    shutil.rmtree(env.get("W", ""), ignore_errors=True)
                    os._exit(code)
            going[pid] = name, out, time.time()
        pid, status = os.wait()
        name, out, t0 = going.pop(pid)
        took[name] = time.time() - t0
        out.seek(0)
        text = out.read().decode("utf-8", "replace")
        lines = [x for x in text.splitlines() if not x.startswith("tui: ")]
        if status and not any(x.startswith("FAIL ") for x in lines):
            lines.append("FAIL %s ended with status %d and no failed check" % (name, status))
        bad += bool(status)
        print("\n".join(lines), flush=True)
    for name in mine:
        print("time %5.1f s  %s" % (took[name], name))
    print("tui: " + ("%d sections failed" % bad if bad else "all passed"))
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
