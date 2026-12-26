- awl starts faster when there are many saved sessions, and so do `awl -c` and `/resume`: they open the newest session files first
  and stop when they have enough, where they read the start of every file. With 3000 sessions a start took 36 ms, now 6, or 13 in a
  folder that has none of them.
