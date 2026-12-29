- **`/undo` no longer passes over a turn whose commands awl did not record.** After a background job, a command in your home folder or a
  snapshot that failed, it undid an earlier turn that you may have wanted to keep. Now the first `/undo` changes nothing and says why, and
  the next one goes on to the turn before; `/rewind` names such commands too ([docs/safety.md](docs/safety.md)). The same holds after a
  write over a file too big to keep, and after a command that made, changed or removed a file over 16 MB: awl names the file. When git fails at `/undo` twice, awl gives that turn up and no longer undoes an earlier one in its place.
  It still cannot see a change to an ignored file. So when the turn that `/undo` undid was not the last one, it says so and shows you the start of its prompt.
- `/undo` says "nothing to undo" only when that is so, no longer when git failed or no copy could be made.
- **One git error no longer ends the recording of commands for the rest of the session**, as next to a build that makes and removes files. awl tries again
  with the next command, stops after three failures in a row, and says when it stops and why. With `AWL_CHANGES=on` the command's result says when awl could not see what changed.
- awl takes no more snapshots for `/undo` when the disk is almost full or a folder's store is over 2 GB, and says so. Before, they went on until
  the disk was full.
- `/new`, `/resume` and opening or forking another session in the agents view stop and say so when a full disk holds back the end of the
  conversation, which they dropped before; the same again at once leaves without it.
- `write` refuses a named pipe instead of putting an ordinary file in its place, and `awl -p` keeps no old text of the files it
  writes in memory.
