#!/usr/bin/env python3
"""The files of changelog/, one per change, and CHANGELOG.md.
Usage: scripts/changelog.py --check   every file is entries that can go in; exit 1 if not
       scripts/changelog.py vX.Y.Z    moves what is under `## Unreleased` and then the files, by name, into that
                                      version's section, and deletes the files. Refuses a version that has its tag."""
import glob
import os
import re
import subprocess
import sys

LOG = "CHANGELOG.md"
TOP = "## Unreleased\n"


def files():
    return sorted(f for f in glob.glob("changelog/*") + glob.glob("changelog/.[!.]*") if f != "changelog/README.md")


def problem(f):
    """Why this file cannot go into the changelog, or None."""
    if not f.endswith(".md") or not os.path.isfile(f):
        return "want a file NAME.md"
    with open(f, encoding="utf-8") as h:
        text = h.read()
    if not text.startswith("- "):
        return "want `- ` and the text of an entry first"
    for n, line in enumerate(text.splitlines(), 1):
        if line and not line.startswith(("- ", "  ")):
            return "line %d: want `- ` for an entry or two spaces for its next line" % n
    return None


def fold(log, version, entries):
    """CHANGELOG.md's text with its unreleased entries and these in the version's section."""
    if log.count("\n" + TOP) != 1:
        raise SystemExit("%s: want one line `%s`" % (LOG, TOP.strip()))
    head, rest = log.split("\n" + TOP)
    cut = re.search(r"(?m)^## ", rest)
    waiting, older = (rest[: cut.start()], rest[cut.start() :]) if cut else (rest, "")
    new = "\n".join(e.strip("\n") for e in [waiting] + entries if e.strip())
    if not new:
        raise SystemExit("nothing to move: no entry under `%s` and no file in changelog/" % TOP.strip())
    first, _, below = older.partition("\n")
    if re.match(r"## %s( |$)" % re.escape(version), first):
        older = below.lstrip("\n")  # its section is there, not tagged yet: these go first in it
    elif re.search(r"(?m)^## %s( |$)" % re.escape(version), older):
        raise SystemExit("%s: %s has a section below a newer one" % (LOG, version))
    else:
        first, older = "## " + version, older and "\n" + older
    return "%s\n%s\n%s\n\n%s\n%s" % (head, TOP, first, new, older)


def main():
    if len(sys.argv) != 2 or not re.fullmatch(r"--check|v\d+\.\d+\.\d+", sys.argv[1]):
        raise SystemExit(__doc__)
    os.chdir(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
    bad = ["%s: %s" % (f, why) for f in files() for why in [problem(f)] if why]
    if bad:
        raise SystemExit("\n".join(bad))
    version = sys.argv[1]
    if version == "--check":
        return
    if subprocess.run(["git", "tag", "--list", version], check=True, capture_output=True, text=True).stdout.strip():
        raise SystemExit("%s has its tag: a released section does not change" % version)
    entries = []
    for f in files():
        with open(f, encoding="utf-8") as h:
            entries.append(h.read())
    with open(LOG, encoding="utf-8") as h:
        text = fold(h.read(), version, entries)
    with open(LOG, "w", encoding="utf-8") as h:
        h.write(text)
    for f in files():
        os.remove(f)
    print("%s: %d files moved into %s" % (LOG, len(entries), version))


if __name__ == "__main__":
    main()
