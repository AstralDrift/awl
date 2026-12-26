- `fetch` follows a relative redirect from a page whose address has a `/` after its `?`, and one that is only `?page=2`, to the
  right page, and takes an address with a `?` right after the host (#358).
- `fetch` says that a page did not fit in `/tmp`, where it named an empty or cut file with the page's full size, and that a
  page over 8 MB was cut (#358).
- `fetch` keeps the text of a web page after a bare `<`, as in `a < b` (#358).
