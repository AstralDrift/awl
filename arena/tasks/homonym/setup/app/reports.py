from store.api import fetch, keys, save


def stock_report():
    rows = [(k.split(":", 1)[1], fetch(k)) for k in keys("stock:")]
    return save("report:stock", rows)
