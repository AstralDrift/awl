- `awl log -g TEXT` passes over the session files that cannot hold the text before it redacts and parses them. A text that is in
  none of 4800 sessions (1.1 GB) took 30 s, now 0.5 s. One that most sessions have takes as long as before.
