- A command is no longer refused with "the sandbox did not start: … Can't create file at …" when a socket goes away twice in a row
  while the sandbox starts: awl looks again and starts it anew, up to six times.
