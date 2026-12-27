- With `AWL_SANDBOX=docker`, a command with more than about 256 MB of input lost the rest and ended as if all had arrived. All of it
  now arrives, and a command that leaves more than 256 MB unread is ended with an error that says so.
- The warning about hidden files that git tracks ends a shortened list with `, ...` after a whole name.
