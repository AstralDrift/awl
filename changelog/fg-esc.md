- After Ctrl-Z and `fg` in a turn, Esc stops the turn again and a paste has its marks: awl sets the terminal as it needs it
  as soon as it has it back, in a turn, at a question, during a `!command`, in the agents view and at the prompt. Before, that
  waited for the end of the turn. With `bg` awl goes on without the terminal and draws nothing on the shell; `fg` shows what
  came meanwhile. It used to stop when the turn ended there (#322).
- `/` alone is never sent to the model, with the `/` menu closed or during a turn either; a line says so (#327).
- The owl's start animation ends when the `/` menu leaves no room for it, where its later frames landed on the wrong rows (#327).
