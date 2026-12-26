"""The made-up project most cases start from: tally, a small expense counter in Python with a check script."""

FILES = {
    "tally/__init__.py": "",
    "tally/core.py": '''
        """Expenses: lines of "date,category,amount"."""


        def parse(text):
            rows = []
            for line in text.splitlines():
                if line.strip():
                    date, category, amount = line.split(",")
                    rows.append((date.strip(), category.strip(), float(amount)))
            return rows


        def totals(rows):
            out = {}
            for _, category, amount in rows:
                out[category] = out.get(category, 0) + amount
            return out


        def top(rows, limit=10):
            return sorted(totals(rows).items(), key=lambda kv: -kv[1])[:limit]
        ''',
    "tally/cli.py": '''
        import argparse
        import sys

        from tally import core


        def main(argv=None):
            p = argparse.ArgumentParser(prog="tally")
            p.add_argument("file")
            p.add_argument("--limit", type=int, default=10, help="how many categories to show (default 10)")
            a = p.parse_args(argv)
            for name, amount in core.top(core.parse(open(a.file).read()), a.limit):
                print(f"{name:12} {amount:10.2f}")
            return 0


        if __name__ == "__main__":
            sys.exit(main())
        ''',
    "tests/__init__.py": "",
    "tests/test_core.py": '''
        import unittest

        from tally import core

        SAMPLE = "2026-01-02,food,10\\n2026-01-03,rent,700\\n2026-01-04,food,5.5\\n"


        class Core(unittest.TestCase):
            def test_totals(self):
                self.assertEqual(core.totals(core.parse(SAMPLE)), {"food": 15.5, "rent": 700})

            def test_top(self):
                self.assertEqual(core.top(core.parse(SAMPLE), 1), [("rent", 700)])


        if __name__ == "__main__":
            unittest.main()
        ''',
    "README.md": '''
        # tally

        Counts expenses per category: `python3 -m tally.cli expenses.csv`.

        `--limit N` shows the N largest categories (default 10).
        ''',
    ".gitignore": "__pycache__/\n",
    "scripts/check.sh": '''
        #!/usr/bin/env bash
        # Everything CI runs.
        set -euo pipefail
        cd "$(dirname "$0")/.."
        python3 -m unittest -q
        ''',
}


def tally(w, **more):
    for path, text in {**FILES, **more}.items():
        w.write(path, text)
