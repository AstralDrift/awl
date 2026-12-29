- Once the reply has begun, `AWL_TIMEOUT` also ends a request whose server sends keep-alives or empty pieces without a pause between them.
  Before that they still count as data, since a long prompt can take longer; `AWL_DEADLINE` then ends the request, `AWL_TIMEOUT` seconds after
  it, now also when they come without a pause ([docs/settings.md](docs/settings.md)).
- TLS records without content no longer count as data, and a TLS handshake, the reply's headers and what follows its last piece each get
  `AWL_TIMEOUT` as a whole. A server that sent one of these without end held awl for as long.
