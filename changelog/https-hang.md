- Over HTTPS, a request of more than 16 KB could lose its last bytes, up to 44 of them, and awl then waited for an answer that never came: about
  one such request in 380. Zig's TLS client drops what does not fit when it is flushed; awl no longer gives it more than one record holds.
  This held for model requests, and for a `git push` with awl's login.
