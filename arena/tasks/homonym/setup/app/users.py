from store.api import fetch, save


def get_user(uid):
    return fetch("user:" + uid, {})


def rename_user(uid, name):
    user = dict(fetch("user:" + uid, {}))
    user["name"] = name
    return save("user:" + uid, user)
