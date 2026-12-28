- Stopping a background job, or a command past its timeout, now reaches everything in it, also what a `timeout` in the
  command runs: the command awl gives the model (now `pkill -s SESSION,PID`; `kill` where there is no such `pkill`),
  `x` in the ← view, Ctrl-C and the end of a run. The work went on while the model was told that the job had ended. A sandboxed job now
  gets SIGTERM and half a second to stop at the end of a run, as one without the sandbox does.
