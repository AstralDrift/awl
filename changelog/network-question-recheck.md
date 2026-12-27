- A yes to a network command holds for the files it names as they were when awl asked. If a background job or anything else changed
  `fetch.sh` while the question about `sh fetch.sh` stood, nothing runs: awl names the file and asks again. While a background job
  that awl knows of runs, the question says that it can change that file ([docs/safety.md](docs/safety.md)).
