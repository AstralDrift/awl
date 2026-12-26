- `/undo` of a turn whose command changed a `.gitignore` no longer takes seconds in a project with thousands of ignored files that lie
  beside tracked ones (`*.o`, `data/*`): with 40,000 of them the screen stood still for about 10 seconds.
