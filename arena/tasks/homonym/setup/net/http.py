"""HTTP client. WEB holds the canned responses."""
WEB = {
    "https://prices.example/widget": "12.50",
    "https://prices.example/gadget": "7.25",
    "https://feeds.example/news": "restock;sale;recall",
}
SENT = []


def fetch(url, method="GET", body=None):
    """GET (or POST) url and return the response body."""
    if method != "GET":
        SENT.append((method, url, body))
        return "accepted"
    if url not in WEB:
        raise LookupError("404 " + url)
    return WEB[url]
