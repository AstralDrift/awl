from store.api import (
    delete,
    fetch,
    save,
)


def set_avatar(uid, url):
    return save("avatar:" + uid, url)


def avatar(uid):
    return fetch("avatar:" + uid, "default.png")


def forget(uid):
    delete("avatar:" + uid)
    return fetch("avatar:" + uid) is None
