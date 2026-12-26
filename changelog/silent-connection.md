- A connection to the model server that died without a word (a lost NAT entry, a changed Wi-Fi network or VPN) is
  noticed in about 45 s and the request goes again; it held the run for `AWL_TIMEOUT`, 600 s. After 30 s without
  even an ACK from the server, awl opens a second connection to it, and only when that one works does it give up the first:
  while the network is down it waits as before.
