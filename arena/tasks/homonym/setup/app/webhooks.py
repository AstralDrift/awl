from net import http


def notify(event):
    return http.fetch("https://hooks.example/inventory", method="POST", body=event)
