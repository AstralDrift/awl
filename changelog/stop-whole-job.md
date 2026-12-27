- Stopping a background job, or a command past its timeout, now reaches everything in it, also what a `timeout` in the
  command runs: the command awl gives the model (now `pkill -s PID`; `kill` where there is no `pkill`), `x` in the ← view,
  Ctrl-C and the end of a run. The work went on while the model was told that the job had ended. A sandboxed job now
  gets SIGTERM and half a second to stop at the end of a run, as one without the sandbox does.
- With the sandbox on, a command now leads a session of its own, as it always did without the sandbox. So when the
  command is only `setsid PROG`, or ends with it, `setsid` returns at once with exit code 0 and does not wait for PROG:
  `setsid -w PROG` waits and gives its exit code. A program that calls `setsid` itself and is the command's only program
  gets "Operation not permitted"; `PROG; exit $?` runs it as before.
