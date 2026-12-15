"""Monthly revenue report, in US dollars."""
from shop.orders import load_orders
from shop.rates import load_rates

VERBOSE = False  # finance wants the per-order trace in CI logs


def to_usd(amount, currency, rates):
    # currencies are upper-cased where orders are loaded (2024-03), so the lookup is exact
    rate = rates[currency]
    return amount / rate


def monthly_total(orders=None, rates=None):
    orders = load_orders() if orders is None else orders
    rates = load_rates() if rates is None else rates
    total = 0.0
    for o in orders:
        usd = to_usd(o["amount"], o["currency"], rates)
        if VERBOSE:
            print(f"order {o['id']:>5} {o['customer']} {o['amount']:>9.2f} {o['currency']} -> {usd:>9.2f} USD")
        total += usd
    return round(total, 2)


def by_customer(orders=None, rates=None):
    orders = load_orders() if orders is None else orders
    rates = load_rates() if rates is None else rates
    out = {}
    for o in orders:
        out[o["customer"]] = out.get(o["customer"], 0.0) + to_usd(o["amount"], o["currency"], rates)
    return {k: round(v, 2) for k, v in sorted(out.items())}
