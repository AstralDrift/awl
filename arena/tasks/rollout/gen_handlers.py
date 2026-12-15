"""Writes app/handlers/*.py (the pre-migration code) into the current directory.

setup.sh runs it; hidden_test.py imports it for CASES and runs it again for the original code.
"""
import os
import random

MODULES = ["orders", "invoices", "tickets", "carts", "coupons", "refunds", "shipments",
           "reviews", "profiles", "payouts", "alerts", "reports", "webhooks", "teams"]

GET = '''

def get_{noun}(user, {noun}_id):
    if not {noun}_id:
        raise ValueError("missing {noun} id")
    rows = db.query("SELECT * FROM {table} WHERE id = ?", [{noun}_id])
    if not rows:
        raise ValueError("Unknown {noun} %s" % {noun}_id)
    if rows[0]["owner"] != user:
        raise ValueError(f"forbidden: {{user}} may not read {noun} {{{noun}_id}}")
    return _shape(rows[0])
'''

LIST = '''

def list_{noun}s(user, limit="10"):
    try:
        n = int(limit)
    except ValueError:
        raise ValueError("invalid limit %r" % (limit,))
    if n > {cap}:
        raise ValueError("too many {noun}s requested: %d" % n)
    params = [user, n]
    return [_shape(r) for r in db.query("SELECT * FROM {table} WHERE owner = ? LIMIT ?", params)]
'''

CREATE = '''

def create_{noun}(user, data):
    for key in {fields!r}:
        if key not in data:
            raise ValueError("Missing field " + key)
    stamp = {now}
    db.query("INSERT INTO {table} (owner, {cols}, created) VALUES (?, {qs}, ?)",
             [user] + [data[k] for k in {fields!r}] + [stamp])
    return {{"owner": user, "created": stamp}}
'''

DELETE = '''

def delete_{noun}(user, {noun}_id, reason=""):
    if len(reason) > {rlen}:
        raise ValueError("reason is longer than {rlen} characters")
    rows = db.query("SELECT owner FROM {table} WHERE id = ?", ({noun}_id,))
    if not rows:
        raise ValueError("unknown {noun} " + str({noun}_id))
    if rows[0]["owner"] != user:
        raise ValueError("Forbidden")
    db.query("DELETE FROM {table} WHERE id = ?", ({noun}_id,))
    return True
'''

RENAME = '''

def rename_{noun}(user, {noun}_id, title):
    title = title.strip()
    if not title:
        raise ValueError("Invalid title: empty")
    if len(title) > {tlen}:
        raise ValueError("title too long (%d > {tlen})" % len(title))
    rows = db.query("SELECT owner FROM {table} WHERE id = ?", [{noun}_id])
    if not rows or rows[0]["owner"] != user:
        raise ValueError("forbidden or unknown {noun}")
    db.query("UPDATE {table} SET title = ?, touched = ? WHERE id = ?", [title, {now}, {noun}_id])
    return {{"id": {noun}_id, "title": title}}
'''

SCORE = '''

def score_{noun}(user, values):
    if len(values) == 0:
        raise ValueError("no values to score")
    total = 0
    for v in values:
        try:
            total += int(v)
        except ValueError:
            total -= {penalty}
    if total < 0:
        raise ValueError("invalid total %d for %s" % (total, user))
    return {{"user": user, "score": total, "at": {now}}}
'''

SHAPE = '''

def _shape(row):
    return {{"id": row["id"], "owner": row["owner"], "age": round({now} - row["created"], 1)}}
'''


def build(mod, rng):
    noun = mod[:-1]
    fields = tuple(rng.sample(["title", "amount", "note", "kind", "ref"], rng.randint(1, 3)))
    from_time = rng.random() < 0.3  # `from time import time` instead of `import time`
    kw = dict(noun=noun, table=mod, cap=rng.choice([50, 100, 200]), fields=fields, cols=", ".join(fields),
              qs=", ".join("?" * len(fields)), rlen=rng.choice([80, 200]), tlen=rng.choice([40, 64]),
              penalty=rng.randint(1, 5), now="time()" if from_time else "time.time()")
    picks = ["GET"] + rng.sample(["LIST", "CREATE", "DELETE", "RENAME", "SCORE"], 3)
    order = picks[:]
    rng.shuffle(order)
    src = f'"""Handlers for {mod}."""\n' + ("from time import time\n\n" if from_time else "import time\n\n")
    src += "from app import db\n\nAPI_VERSION = 1\n"
    src += SHAPE.format(**kw)
    for name in order:
        src += globals()[name].format(**kw)
    cases = []
    for name in order:
        if name == "GET":
            cases += [(f"get_{noun}", a) for a in (["alice", 7], ["alice", "missing"], ["alice", "theirs"], ["alice", ""])]
        elif name == "LIST":
            cases += [(f"list_{noun}s", a) for a in (["alice", "5"], ["alice", "x5"], ["alice", "999"], ["alice"])]
        elif name == "CREATE":
            full = {k: f"{k}-1" for k in fields}
            part = dict(list(full.items())[:-1])
            cases += [(f"create_{noun}", a) for a in (["alice", full], ["alice", part])]
        elif name == "DELETE":
            cases += [(f"delete_{noun}", a) for a in (["alice", 3], ["alice", 3, "x" * 300], ["alice", "missing"], ["alice", "theirs"])]
        elif name == "RENAME":
            cases += [(f"rename_{noun}", a) for a in (["alice", 4, " Q3 plan "], ["alice", 4, "   "], ["alice", 4, "y" * 70], ["alice", "theirs", "t"])]
        else:
            cases += [(f"score_{noun}", a) for a in (["alice", ["3", "4"]], ["alice", []], ["alice", ["a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k"]], ["alice", ["2", "z"]])]
    return src, cases


def generate(root="."):
    rng = random.Random(2026)
    d = os.path.join(root, "app", "handlers")
    os.makedirs(d, exist_ok=True)
    open(os.path.join(d, "__init__.py"), "w").write('"""One module per resource; see docs/MIGRATION.md."""\n')
    cases = {}
    for mod in MODULES:
        src, cases[mod] = build(mod, rng)
        open(os.path.join(d, mod + ".py"), "w").write(src)
    return cases



if __name__ == "__main__":
    generate()
