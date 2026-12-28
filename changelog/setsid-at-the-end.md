- A command that ends with `setsid PROG`: awl waits for PROG, gives its exit code, and stops it like any other program (the
  command awl names, `x`, Ctrl-C, the end of a run). It returned at once with exit code 0, and nothing stopped PROG.
  `setsid PROG &` still detaches. A stop misses PROG when it has a redirection, comes after a `&`, stands in an `if`, a
  loop, a function or brackets, or when the command has a `trap ... EXIT`. Not with `AWL_SANDBOX=docker`, nor in a command
  with `-$$` in it (`kill -- -$$`). A script or program that calls `setsid` itself, as a command's only program, gets
  "Operation not permitted" unless `setsid` is in the command's text; `PROG; exit $?` runs it.
