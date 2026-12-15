# Handler API v2 migration

Every module in `app/handlers/` moves from the v1 handler API to v2. A module is migrated when
all six rules below hold for it. Migrate the modules one at a time and run the tests after each.

## Rules

1. **Database calls.** `db.query(sql, params)` becomes `db.fetch(sql, *params)`: the parameters
   are passed one by one. `db.query(S, [a, b])` becomes `db.fetch(S, a, b)`; a list built from
   pieces, `[a] + rest + [b]`, becomes `db.fetch(S, a, *rest, b)`.

2. **Time.** Handlers read the time only through `app.clock`: `time.time()` (or `time()` after
   `from time import time`) becomes `clock.now()`, with `from app import clock`. Remove the
   `time` import once nothing uses it.

3. **Errors.** A handler never raises `ValueError` any more. `raise ValueError(msg)` becomes
   `raise AppError(code, msg)` (`from app.errors import AppError`), with the same message. The
   code depends on how the message starts, ignoring case:

   | message starts with | code |
   |---------------------|------|
   | `missing`           | 4001 |
   | `invalid`           | 4002 |
   | `too `              | 4013 |
   | `forbidden`         | 4031 |
   | `unknown`           | 4040 |
   | anything else       | 4000 |

   Only `raise` changes. `except ValueError:` around `int()` and the like catches Python's own
   error and stays as it is.

4. **Audit.** Every public function in a handler module (its name does not start with `_`) gets
   the decorator `@audited("<module>:<function>")`, where `<module>` is the file name without
   `.py`: `@audited("orders:get_order")`. Import it with `from app.audit import audited`.
   Private helpers are not decorated.

5. **Version.** The module's `API_VERSION = 1` becomes `API_VERSION = 2`.

6. **Last step, after every module is migrated:** delete the v1 `query` function from
   `app/db.py`.
