- SIGINT and `AWL_DEADLINE` end an `awl -p` whose stdout or stderr is a full pipe that nobody reads. awl waited for good
  ([docs/embedding.md](docs/embedding.md)).
- `awl -p` started with stdin and stdout closed ends with exit 1, as nobody gets the answer. It could end with exit 0, and
  text for stdout or stderr could go into the session file or the connection to the model server.
