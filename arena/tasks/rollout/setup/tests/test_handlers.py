import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from app import db  # noqa: E402
from app.handlers import orders, tickets  # noqa: E402


class Fake:
    def __init__(self):
        self.calls = []

    def run(self, sql, params):
        self.calls.append((sql, tuple(params)))
        if sql.startswith("SELECT") and params and params[0] == "missing":
            return []
        return [{"id": params[0] if params else 1, "owner": "alice", "created": 0.0}]


class Handlers(unittest.TestCase):
    def setUp(self):
        db.BACKEND = Fake()

    def test_get_order(self):
        r = orders.get_order("alice", 7)
        self.assertEqual((r["id"], r["owner"]), (7, "alice"))
        self.assertEqual(db.BACKEND.calls, [("SELECT * FROM orders WHERE id = ?", (7,))])

    def test_get_missing(self):
        with self.assertRaises(Exception) as e:
            tickets.get_ticket("alice", "missing")
        self.assertEqual(str(e.exception), "Unknown ticket missing")

    def test_get_needs_id(self):
        with self.assertRaises(Exception) as e:
            orders.get_order("alice", "")
        self.assertEqual(str(e.exception), "missing order id")


if __name__ == "__main__":
    unittest.main()
