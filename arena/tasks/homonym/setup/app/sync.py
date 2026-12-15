from net import http
from store.api import fetch as load
from store.api import save


def pull(sku):
    remote = float(http.fetch("https://prices.example/" + sku))
    local = load("price:" + sku)
    if local != remote:
        save("price:" + sku, remote)
    return local, remote
