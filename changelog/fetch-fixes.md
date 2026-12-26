- `fetch` follows a relative redirect from a page whose address has a `/` after its `?`, and one that is only `?page=2`, to the
  right page, and takes an address with a `?` right after the host (#358).
- `fetch` says that a page did not fit in `/tmp`, where it named an empty or cut file with the page's full size, and that a
  page over 8 MB was cut (#358).
- `fetch` keeps the text of a web page after a bare `<`, as in `a < b` (#358).
- The `@` file picker lists every file, up to 20,000, and says when there are more; it left files out of the middle of a list over
  64 KB (#358).
- An advisor call that ran is no longer recorded as refused when a file attached to it is hidden, and one that could not start does
  not use up one of the prompt's calls (#358).
- Subagents and background agents get every environment variable, `AWL_URL` too, where there are over 1,000 of them (#358).
- A subagent's prompt that breaks off on stdin is an error, not sent as if it were whole (#358).
