- Without the sandbox, a background job that ends while a command runs is gone for that command: a loop on `kill -0 PID` ends with the
  job. It went on until the command's own time limit, because awl collected ended jobs only between two calls.
- Without the sandbox, the system prompt says "host network" instead of "network on", which is also true where there is no DNS.
