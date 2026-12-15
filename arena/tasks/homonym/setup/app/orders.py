from store import api


def order_total(order_id):
    order = api.fetch("order:" + order_id, {"lines": []})
    return sum(qty * api.fetch("price:" + sku, 0) for sku, qty in order["lines"])


def place(order_id, lines):
    return api.save("order:" + order_id, {"lines": lines})
