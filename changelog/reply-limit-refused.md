- A server that refuses a request because prompt and `max_tokens` together pass the window no longer costs the context: awl
  asks once more with a lower limit, and starts a fresh context only when the prompt itself is too long. Dense text
  (base64, columns of digits) could bring a fresh context at nearly every step.
- A window that becomes smaller during a run is learned at the first prompt it refuses.
- A result that is cut a second time to fit keeps its last line, with the time and the context, whole.
