import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from app import audit, orders, prices, stock, sync, users  # noqa: E402
from net import http  # noqa: E402
from store import api  # noqa: E402
from store.api import fetch  # noqa: E402


class App(unittest.TestCase):
    def setUp(self):
        api.DB.clear()

    def test_prices(self):
        prices.refresh("widget")
        self.assertEqual(fetch("price:widget"), 12.5)
        self.assertEqual(http.fetch("https://prices.example/gadget"), "7.25")

    def test_orders(self):
        api.save("price:widget", 2.0)
        orders.place("o1", [("widget", 3)])
        self.assertEqual(orders.order_total("o1"), 6.0)

    def test_sync(self):
        self.assertEqual(sync.pull("gadget"), (None, 7.25))
        self.assertEqual(sync.pull("gadget"), (7.25, 7.25))

    def test_users_and_stock(self):
        users.rename_user("u1", "Ada")
        self.assertEqual(users.get_user("u1"), {"name": "Ada"})
        stock.receive("widget", 5)
        self.assertEqual(stock.stock_level("widget"), 5)

    def test_audit(self):
        a = audit.Auditor()
        for e in "abcd":
            a.record(e)
        self.assertEqual(a.fetch(2), ["c", "d"])
