- A command that ends with `setsid PROG`: awl waits for PROG, gives its exit code, and stops it like any other program (the
  command awl names, `x`, Ctrl-C, the end of a run). It returned at once with exit code 0, and nothing stopped PROG.
  `setsid PROG &` still detaches. A program that calls `setsid` itself works as a command's only program.
