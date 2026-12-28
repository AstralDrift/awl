- With `AWL_SANDBOX=docker`, a program that gets its input from awl (`read`'s PDF tools) could lose what came after about
  256 MB and end as if all had arrived. All of it now arrives, and one that leaves more than 256 MB unread is ended, so that `read`
  says that it could not read the file.
- The warning about hidden files that git tracks ends a shortened list with `, ...` after a whole name.
