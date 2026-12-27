- `awl -p`: when the run added a Go test file (`_test.go`), the model is asked once, before the run ends, to give its tests and helpers names that
  another change is unlikely to add too (`TestSubject_Case`, `subjectHelper`). Two such names in one package break the build of all its tests
  ([docs/using.md](docs/using.md#names-in-new-go-tests)).
