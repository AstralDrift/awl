from net.http import fetch as get_url


def headlines(name):
    return get_url("https://feeds.example/" + name).split(";")
