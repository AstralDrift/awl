from store import api

read_item = api.fetch


def describe(sku):
    item = read_item("item:" + sku, {})
    return f"{sku}: {item.get('name', '?')} x{api.fetch('stock:' + sku, 0)}"
