def with_retry(fetch, key, tries=3):
    """Call fetch(key) until it returns something other than None."""
    for _ in range(tries):
        value = fetch(key)
        if value is not None:
            return value
    return None
