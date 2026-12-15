from net.http import fetch
from store.api import save

PRICE_URL = "https://prices.example/"


def refresh(sku):
    return save("price:" + sku, float(fetch(PRICE_URL + sku)))
