from net.http import fetch


def find_feed_items(name, word):
    return [x for x in fetch("https://feeds.example/" + name).split(";") if word in x]
