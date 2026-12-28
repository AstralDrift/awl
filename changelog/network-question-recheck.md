- A yes to a network command holds for the files it names as they were when awl asked. If a background job or anything else changed
  `fetch.sh` after the question about `sh fetch.sh` was asked, nothing runs: awl names the file and asks again. It compares what is in the
  file too, not only size and times, and looks once more right before it starts the command's sandbox. A change after that look is not
  seen, and a background job can time one. While a background job that awl knows of runs, the question says that it can change that file
  ([docs/safety.md](docs/safety.md)).
