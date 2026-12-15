"""Database access. BACKEND runs the SQL; tests put a fake there."""
BACKEND = None


def query(sql, params):
    """v1 API, deprecated: see docs/MIGRATION.md."""
    return BACKEND.run(sql, tuple(params))


def fetch(sql, *params):
    """v2 API: parameters are passed one by one."""
    return BACKEND.run(sql, params)
