- A name server that does not answer no longer holds up the start for 2 seconds: the next one in resolv.conf is asked after half a
  second. A lost DNS packet is sent again after a second; with one name server, awl ended with "cannot resolve".
