- Full access pushes without asking, within limits: to branches of the project's own repository, and `gh pr create` there. The default branch, force
  pushes, deleting a branch, tags, other repositories and changes of `.github/workflows` are refused. awl judges the push itself, so a hook or a
  script gets no further ([docs/safety.md](docs/safety.md)). One line names each branch that was pushed, or
  may have been when the host's answer did not arrive. With `/approve safe` on, what needs the login asks in Full access too.
- The session record and `awl log` say whether a yes or Full access lent the git login.
