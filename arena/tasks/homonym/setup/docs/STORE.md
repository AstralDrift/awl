# Store

`store.api` is the key-value store.

- `fetch(key, default=None)` returns the value stored under `key`, or `default`.
- `save(key, value)` stores a value and returns it.
- `delete(key)` removes a key.
- `keys(prefix)` lists keys.

Example: `api.save("stock:widget", 4)`, then `api.fetch("stock:widget")` returns 4.
Batch jobs name operations: `read` runs `fetch`, `write` runs `save`, `drop` runs `delete`.
