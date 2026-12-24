# Pasting into the prompt

awl does not read the clipboard. The terminal does, and sends the text as input. Paste with
Ctrl-Shift-V or Shift-Insert (on Omarchy also Super-V, which presses Ctrl-Shift-V). **Ctrl-V does not
paste text in kitty, foot or ghostty**: it reaches awl as a key with no text. awl reads the clipboard
then only for an image (`wl-paste` or `xclip`) and attaches it as `[image N]`; with no image there, it
answers with the keys that paste text. awl asks for
*bracketed paste* (`ESC[?2004h`), so the terminal wraps it: `ESC[200~` text `ESC[201~`.

## What awl does with it

- Everything between the markers is text, to its last byte. A pasted newline (CR, LF or CRLF) is a newline of the
  prompt and never sends; a tab is a tab; other control bytes (Ctrl-C, Ctrl-D, backspace, …) are
  dropped; an escape sequence in the text loses its Esc and stays as characters. A line that starts
  with `/` or `!` is not run. Only Enter, pressed after the paste, sends.
- The same holds while the model or a `!command` works (the text goes to the draft under the output, or to the next
  prompt), at an approval question (no pasted `y` answers it; the text waits in the draft, and awl says so), in a picker (the
  text filters, nothing is picked) and in the agents view (no letter of it is a key).
- The markers may arrive cut anywhere across reads, any time apart. A paste that is still arriving
  when a turn ends continues in the prompt.
- A paste whose end marker never comes (a lost connection, a multiplexer that drops it) stays open, and what
  you type goes into it. Press Ctrl-C twice, with nothing else between: the first is taken as a byte of the
  paste, the second ends it and is the key Ctrl-C (it stops the turn, or clears the line). One alone does not,
  as a pasted Ctrl-C can arrive by itself too. A Ctrl-C after a finished paste works at once.
- To tell a pressed Ctrl-C from a pasted one, awl reads the keys itself the moment they arrive
  (`src/terminal.zig`), whatever it is waiting for. In a turn, Ctrl-C and Ctrl-Z also drop the output a
  slow terminal has not taken yet, as the kernel does for other programs (not after `stty noflsh`).
  Where it cannot open the terminal a second time (a terminal of another user, not the session's own),
  the kernel makes Ctrl-C a signal as it does for other programs, and a pasted Ctrl-C byte then stops a turn.
- Up to 4 MiB; more is dropped with a notice. A paste taller than the screen shows as a window
  around the cursor; Ctrl-G opens it whole in `$EDITOR`.
- Without markers (a terminal with no bracketed paste, tmux `paste-buffer` without `-p`): Enter or
  Tab with more input right behind it (same read, or within 8 ms) is taken as pasted, so the lines
  stay one text. The **last** newline of such a paste cannot be told from Enter and sends.

## What it cannot do

- **Between Ctrl-Z with `fg` and the end of that turn**, pastes have no markers: the shell turned them
  off. awl asks for them again at the next prompt.
- **Middle click in `awl --full`.** Full screen asks for mouse reports (the wheel scrolls), so the
  terminal hands the click to awl instead of pasting. Hold Shift while clicking (kitty:
  `paste_selection_grabbed shift+middle`), or paste with the keyboard. awl says so when it sees the click.
- **Text without markers in a picker or the agents view** is keys there, as if typed (only its
  newlines are held back, all but the last).
- **Input from before awl's first prompt.** For a moment at startup the terminal is not yet raw,
  and the kernel turns an Enter typed then into a newline.
- **Esc arriving more than 30 ms before the `[200~` of its own marker** (a stalled connection):
  the Esc is taken as the key. What follows is still a paste.
- No keyboard protocol is switched on (no `CSI > u`, no modifyOtherKeys), so Ctrl-Shift-V never
  reaches awl as a key when the terminal binds it to paste.

## If pasting does not work: capture what the terminal sends

1. In the terminal where it fails (and inside tmux, if that is where it fails):
   `AWL_DEBUG_KEYS=/tmp/awl-keys.log awl` (add `--full` if that is how you run it).
2. At the empty prompt, type `a` and wait a second.
3. Paste once, the way that fails (Ctrl-Shift-V, Shift-Insert, Super-V or middle click). Use a short
   text of two lines with nothing private in it. Wait a second.
4. Type `z`, then Ctrl-U, then Ctrl-D to quit. Nothing was sent to a model.
5. `scripts/paste-diagnose.py /tmp/awl-keys.log` prints which sequences arrived (paste markers,
   keyboard-protocol keys, mouse and focus reports) and what that means. Attach its output and the
   log to the issue; the log holds exactly what was typed and pasted, escaped (`\e` is Esc).
