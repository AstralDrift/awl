- When a model had answered and only awl's notice about a job or agent came after that, the answer now also stands when the
  deadline, the token budget or a server error comes right after the notice, and when a later reply was thinking alone and was cut
  or, with `AWL_KEEP_REASONING=0`, quoted a tool call. The run failed (#328).
- `awl --sub` prints an answer that stands. It printed nothing, or the error that came after it (#328).
- Ctrl-C while awl summarizes a session that is not saved, other than for the final report, ends the run at once (exit 130). It
  sent one more request, and could end with exit 0 or 1. After Ctrl-C in `/compact` the next prompt is no longer stopped (#328).
- The summary of a session that is not saved is no longer the `response` of `--output-format json` when the next request fails, nor
  what `/copy` takes after `/compact` (#328).
