- **awl tells you when a newer release is out.** `/update` checks the release signature and SHA-256,
  installs the new awl and restarts it in the same conversation. From a shell, use `awl update` to install
  or `awl update --rollback` to restore the previous copy. `AWL_UPDATES=off` stops the daily check
  ([Updating awl](docs/using.md#updating-awl)).
