from app.retry import with_retry
from store import api


def stock_level(sku):
    return with_retry(api.fetch, "stock:" + sku) or 0


def receive(sku, qty):
    return api.save("stock:" + sku, stock_level(sku) + qty)
