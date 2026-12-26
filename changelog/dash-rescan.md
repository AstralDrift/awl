- The agents view reads only the session that was written to. While agents ran, every write of theirs made it read the start of
  every session file again, so with thousands of sessions it kept a processor busy and keys could wait. The text beside the list is
  laid out again when it changes, not at every step of the spinner.
