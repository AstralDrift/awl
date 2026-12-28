- In a container restarted with its `/tmp`, the names of awl's logs could all be taken: a background job then did not
  start, a command past its timeout was killed instead of kept as a job, and `fetch` saved no page. awl now goes on to
  the next free name.
- If the process that copies a timed-out command's output cannot start, awl says that it stopped the command; it said that
  the command goes on, and the command died at its next output.
- A bash command over 128 KB is refused with its size and the advice to put it in a script file, not told as `command not
  found`.
- `read` shows the text of files in `/proc`, whose size says 0; it said `(empty file)`.
