- **Ubuntu 24.04: the set-up step changes awl alone.** It had you load Ubuntu's profile for bubblewrap, which applies to every
  program that uses bubblewrap and can keep Flatpak apps from saving files. Now it is a profile for `/usr/local/bin/awl`,
  so awl goes there. `awl setup` prints the new steps. If you did the old ones, awl goes on working;
  [docs/ubuntu.md](docs/ubuntu.md#if-you-followed-this-page-before) says how to change over.
