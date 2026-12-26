- Full-screen mode (`awl --full`) sends only the rows that changed, after a scroll of the terminal's own when the text moved. It sent
  the whole window for every key and every piece of a reply, which a slow line (ssh from a phone, a busy uplink) showed seconds late.
  All rows are sent again when the terminal may have lost some: a new size or the signal of one (dtach, screen), Ctrl-Z and `fg`,
  output that Ctrl-C dropped, anything else that wrote there, and every 10 s while something changes.
