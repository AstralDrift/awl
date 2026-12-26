- The first command in a folder waits less for the record that `/undo` keeps: awl copies what the project's git packs hold already and does not
  compress it again (20,000 files: about 1.1 s, it was 3 s). With 100,000 files, and sometimes with 20,000 not read lately, that record
  went over its 5 s, and `/undo` of commands was off for a day; now it is more often in time.
