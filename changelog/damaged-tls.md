- A damaged certificate or record from an https server ends only that connection, not awl: a damaged certificate is a TLS error, after
  the handshake awl tries again as after a lost connection. fetch fails and the session goes on.
