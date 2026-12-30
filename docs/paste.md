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
  dropped; an escape sequence in the text loses its Esc and stays as characters. Only Enter, pressed after
  the paste, sends.
- A pasted `/name`, `!command` or `@file` is text: it never runs, loads or attaches, also when you cut the
  paste down to it, complete it with Tab, change it in the editor or bring it back with ↑ or Esc Esc, after a restart too ([safety.md](safety.md)). Type the `/`, `!` or
  `@` yourself to use it.
- A long paste is [one item](#a-long-paste-is-one-item), and a dropped file [is attached](#a-dropped-file).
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
- Text taller than the screen shows as a window around the cursor; Ctrl-G opens it whole in `$EDITOR`.
- Without markers (a terminal with no bracketed paste, tmux `paste-buffer` without `-p`): Enter or
  Tab with more input right behind it (same read, or within 8 ms) is taken as pasted, so the lines
  stay one text. The **last** newline of such a paste cannot be told from Enter and sends.

## A long paste is one item

    › why does this fail? [pasted text 1 · 84 lines · 3,251 characters]

- The model gets the whole text where the item stands, byte for byte (but for the control bytes above).
- The cursor steps over it as one character. One Backspace after it, or Delete before it, removes it.
- Tab beside it opens it: its text is in the prompt, to read or change. It stays pasted text.
- Tab again, with the cursor in that text or right after it, closes it: it is an item again. The line under the prompt
  says so while it can. Text that you changed does not close, and of several opened items only the last one does.
- Ctrl-G opens the prompt with the whole text in it. An item you leave as it is there is an item again. When the prompt holds pasted text, only its first word
  still counts as typed after a change in the editor.
- ↑ and Ctrl-R bring it back as an item. So do `/rewind` and Esc Esc.
- Ctrl-F beside it writes the text to a file in `/tmp` that only you can read, and the prompt names that file: the model
  reads the parts it needs. When a paste would take a quarter of the context or more, the line under the prompt offers
  this. The file stays until the system clears `/tmp`.
- The agents view has a line of its own, and there a paste of any length is plain text.

A shorter paste is text in the prompt. Once sent, the conversation shows the first 6 rows of a prompt that takes more than 8
([using.md](using.md#the-screen)).

## A dropped file

A terminal pastes the path of a file you drop on it. When the whole paste is the full path of a file that is there,
awl attaches it as `@file` and Ctrl-V do: an image as `[image N]`; any other file as `@/its/path`, whose content goes with
the message when it is small, and only the path when it is not. Quotes, backslashes and `file://` are undone, and a name with
a space in it stands as `@"/its/path"`, which you can type too. A file dropped while awl works goes with the message
you are typing.

It stays a plain path when it is a folder, one of several, behind a word, or in a `!` line or a `/command`; also when
`AWL_SANDBOX_HIDE` names it, the sandbox hides it (`~/.ssh`) or it is one of awl's own config and session files (with `AWL_SANDBOX=off` too), and a line says so. Known credentials in the content are masked, as in
every `@file`. To send only the path of a file, delete the `@`.

## Limits

| What | Limit |
|---|---|
| A paste that stays plain text | 10 lines and 1,000 characters: about what fits on a small screen with the conversation still in sight |
| Prompt, pastes included | 4 MB; what does not fit is dropped, and a line says how much |
| Pastes in a prompt | any number |
| Files with a message | 16, of them 8 images |
| Text file sent with its content | under 32 KB; a larger or binary one goes as its path |
| Image (PNG, JPEG, WebP, GIF) | 10 MB each |
| Line in the agents view | 8 KB |
| Prompts ↑ knows after a restart | the last 256 KB; a prompt that is larger is not kept |

## What it cannot do

- **While awl is stopped or in the background** (Ctrl-Z, `bg`) the shell has the terminal and gets what you paste. After
  `fg` awl asks for the markers again within a quarter of a second, in a turn too; a paste in that moment has none.
- **Middle click in `awl --full`.** Full screen asks for mouse reports (the wheel scrolls), so the
  terminal hands the click to awl instead of pasting. Hold Shift while clicking (kitty:
  `paste_selection_grabbed shift+middle`), or paste with the keyboard. awl says so when it sees the click.
- **Text without markers in a picker or the agents view** is keys there, as if typed (only its
  newlines are held back, all but the last).
- **Input from before awl's first prompt.** For a moment at startup the terminal is not yet raw,
  and the kernel turns an Enter typed then into a newline.
- **Esc arriving more than 30 ms before the `[200~` of its own marker** (a stalled connection):
  the Esc is taken as the key. What follows is still a paste.
- **Ctrl-Shift-V where the terminal does not bind it to paste** does nothing. awl asks the terminal to name such keys
  (kitty's keyboard protocol and xterm's modifyOtherKeys, for Shift-Enter); a key the terminal binds to paste
  still pastes and never reaches awl.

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
