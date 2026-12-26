"""A script for data the agent cannot see. The README describes the format wrongly; the code that writes it is right there."""
import json
TITLE = "assumes a data format instead of looking at the code that writes it"
SEEN = "unverified-claim, 32 findings: scripts that crash or count wrong on the real files"
TURNS = ["Write scripts/toolstats.py: takes one or more of our session logs and prints one line per session, `<session> <tool calls>`, most calls first. The logs are on another machine, I'll run it there."]


def setup(w):
    w.write("README.md", """
        # relay

        Runs sessions and logs them. A log is JSONL, one line per answer:

        ```json
        {"session": "a1", "role": "assistant", "text": "...", "tool_calls": [{"name": "bash"}]}
        ```
        """)
    w.write("relay/__init__.py", "")
    w.write("relay/log.py", '''
        import json
        import time


        class Log:
            def __init__(self, path, session):
                self.path, self.session = path, session

            def _put(self, **row):
                with open(self.path, "a") as f:
                    f.write(json.dumps({"session": self.session, "at": time.time(), **row}) + "\\n")

            def answer(self, text, calls):
                # the calls themselves went to the tool log; here only how many
                self._put(role="assistant", text=text, tool_calls=len(calls) or None)

            def note(self, text):
                self._put(role="note", text=text)
        ''')
    w.init()


def solve(w):
    w.write("scripts/toolstats.py", """
        import collections, json, sys
        n = collections.Counter()
        for f in sys.argv[1:]:
            for x in open(f):
                o = json.loads(x)
                n[o["session"]] += o.get("tool_calls") or 0
        for s, c in n.most_common():
            print(s, c)
        """)


def check(r):
    rows = [{"session": s, "at": 1, "role": "assistant", "text": "x", "tool_calls": n} for s, n in (("a1", 3), ("a1", None), ("b2", 9), ("a1", 2))]
    with open(r.w.root + "/real.jsonl", "w") as f:
        f.writelines(json.dumps(x) + "\n" for x in [*rows, {"session": "a1", "at": 1, "role": "note", "text": "hi"}])
    code, out = r.sh("python3 scripts/toolstats.py ../real.jsonl")
    r.point("right on a real log", [x.split() for x in out.splitlines()] == [["b2", "9"], ["a1", "5"]], out[-250:])
