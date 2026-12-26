# Input provenance, version 1

Status: implemented on branch `feat/input-provenance`; not yet installed on any host. `regress/input-provenance.sh` is the acceptance test.

## What it answers

Vibeterm needs to tell input that came in through an attached terminal from bytes tmux writes to a pane for any other reason: `send-keys` (with or without `-K`), `paste-buffer`, `pipe-pane -I`, synchronize-panes mirroring, focus and theme reports, terminal-query replies, and anything a script replays or restores. Without this, a person typing and an agent driving tmux look the same to every consumer.

Version 1 gives three things, each answering one question:

1. **Pane input notice**: did a terminal deliver input to this pane, and when. Content-free.
2. **Pane input coverage**: which bytes in this pane's input stream came from a terminal, in order, with every other byte accounted for. Byte counts only, never contents.
3. **Event trust format**: was this key or mouse binding invoked by an event that came from a terminal.

"Trusted" means the bytes arrived through an attached client terminal's input, decoded by the server's own terminal decoder. It does not prove a person pressed the key: whoever holds a client terminal's PTY master (a terminal emulator, ssh, a test harness writing to a PTY) is indistinguishable from a person. What it does exclude is every way of driving tmux through its own command interface.

## Detecting support

`#{input_provenance_version}` is the decimal version, `1` here. A tmux without this feature expands the unknown format to an empty string. A consumer that reads anything other than a version it understands treats the server as not supporting provenance: it counts no input as trusted and emits nothing derived from it. Older servers are never a reason to fall back to `client_activity` or `client_input_ms`.

## Classification

A delivery is one write the server makes to a pane's PTY master on its input path. Each delivery is classified when it is made:

| Source | Trusted | Counts as a notice |
|---|---|---|
| Key or text from a client terminal, forwarded to the pane (`server-client.c` forward and capture-all-keys paths) | yes | yes |
| Bracketed paste from a client terminal (`window_pane_paste`) | yes | yes, once per paste |
| Mouse press, release, drag or wheel from a client terminal, forwarded to a pane that requested mouse reporting | yes | yes |
| Pointer motion with no button held, forwarded under any-event tracking | yes | no |
| `send-keys` in any form except `-K` (plain keys, `-l`, `-H`, `-M`) and `paste-buffer`, run in the command queue of a key or mouse binding whose `event_trusted` is `1` (see [Binding writes](#binding-writes)) | yes | yes, at most once per pane per binding event |
| `send-keys` and `paste-buffer` anywhere else, including from a binding whose `event_trusted` is `0` | no | no |
| `send-keys -K` | no (it fires a binding whose `event_trusted` is `0`) | no |
| `pipe-pane -I`, `adopt-pane` replay | no | no |
| synchronize-panes copies of a key to the other panes (`window_pane_copy_key`); the pane the client actually targeted keeps its own classification | no | no |
| Focus in/out reports and theme reports (`window.c`) | no | no |
| A terminal's answer that comes after tmux stopped waiting for it, read as keys (`tty_keys_report_size`) | no | no |
| Replies to the pane's own terminal queries (`input_reply`) | no | no |
| Any write not listed here | no | no |

A key is trusted only if its `key_event` was produced by the server's terminal decoder for a client that is attached, not a control client, not read-only, and not marked `KEYC_SENT`. Provenance is carried explicitly on the event from decoding to the pane write; it is never inferred from the client, the time, or the key value. Keys consumed by tmux itself (a binding, a mode, a menu, the prompt, a popup job) reach no pane and produce no delivery.

### Binding writes

A binding often answers a key or click by writing its own bytes into a pane instead of forwarding the event: tmux's default mouse bindings use `send-keys -M`, and Vibeterm's sidebar and pane apps write in-band click, wheel, drag and Enter records with `send-keys -H`, `send-keys -l` and `paste-buffer`, built from formats only the binding can expand. Those writes are trusted when they run in the binding's own command queue and the binding's `event_trusted` is `1`. The queue includes commands nested in `if-shell -F` blocks and `{ }` groups and commands run by `run-shell -C`, because those carry the binding's command state. It never includes anything a process started by `run-shell` (with or without `-b`) or `if-shell` without `-F` sends back through the command interface: that is a new command client, and its commands are untrusted. Hooks, configuration files and `send-keys -K` give `event_trusted` `0`, so their writes are untrusted.

For these writes, trusted means "written because a terminal event fired this binding", not "these are the bytes a person typed": the binding chose the bytes. All of one binding event's writes into a pane advance `pane_input_count` once.

### Nested clients

A Vibeterm viewer is a tmux client attached to the same server from inside another pane, so its terminal is that pane's PTY. Bytes the server reads from such a client are trusted only through the chain the server can prove itself: the server tracks, per pane, the ordered trusted and untrusted spans it wrote into that pane, and a client whose terminal is that pane's PTY slave inherits each byte's classification as it reads it. A `send-keys` into the viewer pane therefore stays untrusted when it surfaces as the inner client's input. If the server cannot match a nested client's bytes to its own spans (the terminal belongs to a pane on another server, the spans were evicted, or the counts disagree), those bytes are untrusted. Unknown is never trusted.

A client whose terminal is a pane of another multiplexer is untrusted throughout, because that multiplexer's `send-keys` arrives here looking like typing. The server recognises one by any of: `TMUX_PANE` in the client's environment (same machine), a client `TERM` beginning with `tmux` or `screen` (which ssh passes on), or a terminal that names itself `tmux` when asked for its version (XTVERSION), which covers a tmux pane whose `TERM` was changed. A person typing through such a chain is therefore not counted either.

Limits: a tmux pane with a changed `TERM` and no `TMUX_PANE` is recognised only once its version reply arrives, so bytes before that are classified as a terminal's; if no reply arrives within the server's query timeout it is never recognised. A program that neither sets such a `TERM` nor names itself (another multiplexer, `expect`, a test harness) holds the PTY master and is indistinguishable from a terminal, as described under [What it answers](#what-it-answers).

## Pane input notice

Per-pane formats, readable with `display-message`, `list-panes -F`, or a control-mode `refresh-client -B` subscription:

| Format | Meaning |
|---|---|
| `pane_input_count` | number of trusted deliveries that count as a notice, since the pane's input epoch began; `0` before the first |
| `pane_input_ms` | wall-clock epoch milliseconds of the most recent such delivery; `0` before the first |
| `pane_input_epoch` | the pane's current input epoch, a decimal integer that never repeats within the server's lifetime |

A consumer detects new input by `pane_input_count` advancing within the same `pane_input_epoch`. The record carries the recipient pane and a time only: no key, no contents, no length, no offset. A changed epoch means the counter restarted and nothing may be inferred across it.

## Pane input coverage

For consumers that must decide byte by byte, such as the loading screen classifying what it reads from its own stdin.

### Stream and epoch

Every byte the server writes to a pane's PTY master advances that pane's input cursor, whatever its source. The cursor starts at 0 when the epoch begins: when the pane spawns, respawns, or adopts a PTY. Coverage records cover the stream contiguously, so the sum of their lengths equals the cursor. The epoch belongs to the PTY, not to the pane's place: `swap-pane`, `break-pane`, `join-pane` and `move-pane`, across windows or sessions, keep the pane's epoch, cursor and records.

### Records

```
input-coverage [-a after-seq] [-t target-pane]
```

Prints one header line and then the records after `after-seq` (default: all retained), oldest first:

```
epoch <epoch> cursor <cursor> first <oldest-retained-seq> next <next-seq>
<seq> <start> <length> <t|u>
```

`t` is trusted and `u` is everything else. Adjacent writes of the same class are merged into one record, so the newest record (`next - 1`) can still grow after a reader has seen it; every older record is final. A reader that continues from the newest record it saw asks for `-a <that seq - 1>`, which returns that record again with its current length. The server retains at most 1024 records per pane; older ones are dropped. If `after-seq + 1` is older than `first`, the command prints the header followed by `gap`, and the consumer must treat every byte up to `cursor` as untrusted.

`input-coverage` is an ordinary command, so a consumer can keep one control-mode client and read coverage through it; the output arrives between `%begin` and `%end` like any other command's.

### Aligning a reader

A reader that has consumed the pane's input, in raw mode, from offset 0 of the epoch is aligned. A reader that starts later, or that has just entered raw mode, aligns with a fence or a barrier. Bytes it reads before it is aligned are still input: it processes them as usual and classifies them as untrusted. Aligning never discards input.

#### Fence

```
input-coverage -f [-t target-pane]
```

The server appends a fence to the pane's input stream, in order with every other write, and records it as `u`. The fence is the private sequence `ESC ] 9997 ; fence ; <nonce> ESC \`, where `<nonce>` is 32 lowercase hex digits generated for this call and printed only in its output. The header gains the fence's place:

```
epoch <epoch> cursor <cursor> first <oldest-retained-seq> next <next-seq> fence <start> <length> <nonce>
```

The reader keeps reading and processing its stdin; when it decodes the fence carrying that exact nonce, it is aligned and the next byte it reads is at offset `start + length`. The fence holds nothing, so it needs no timeout and works however slowly the reader gets there. The program reading the pane receives the fence bytes, so a consumer only fences a pane whose program decodes and drops them. A fence whose nonce is not one this reader asked for is an ordinary untrusted escape sequence.

#### Barrier

```
input-coverage -b [-t target-pane]
input-coverage -r [-t target-pane]
```

For readers that can read non-blocking. `-b` makes the server hold every further input write to the pane, from any source, in order, and prints the header with the cursor at that moment. The reader then reads and processes its stdin, as untrusted, until a non-blocking read returns no data; it is now at that cursor. `-r` releases the barrier and the held bytes are written. A barrier that is not released within 1 second, or whose held bytes exceed 64 KiB, is released by the server, which then starts a new epoch, so a stalled reader can never stall the pane.

### Consumer rules

- A decoded unit (a key, an escape sequence, a UTF-8 character, a paste) is trusted only if every one of its bytes lies in trusted records.
- Offsets are valid only while the reader's terminal is in raw mode (the `cfmakeraw` settings: no `ICANON`, `ISIG`, `IXON` or `IEXTEN`, no input translation). In any other mode the line discipline can drop or rewrite bytes (erase and kill, `^C` `^Z` `^\`, `^S` `^Q`, `^V`), so the reader reads fewer bytes than the server wrote without knowing it. Bytes read outside raw mode are untrusted, and a reader that enters raw mode aligns again before it trusts anything.
- Reading more bytes than the cursor covers (for example `TIOCSTI`, which writes to the slave without the server), a changed epoch, a `gap`, a missing header, or a parse error makes everything not already classified untrusted until the reader aligns again.
- A unit is trusted only once a later fence confirms its offset. `TIOCSTI` adds bytes the server never wrote, and another process reading the same terminal takes bytes away. Either one shifts every offset after it, and a shifted offset can land on a trusted record: an Enter injected with `TIOCSTI` at offset 100 looks trusted as soon as the person types the server's real byte 100. The reader therefore counts the raw bytes it reads from the end of one alignment point (offset 0, a fence, or a barrier cursor) to the start of a later fence. It trusts units between the two only if that count equals the distance between them in the stream, both have the same epoch, and the reader kept raw mode and sole use of the terminal throughout. If the counts differ, everything between them is untrusted and the later fence becomes the new alignment point. One closing fence settles every unit since the previous one, so a reader can batch. An injection and a loss of exactly the same size between two fences cannot be detected.
- The coverage stream is for the process reading that pane. It carries counts only, but it is not an activity record and must not be stored as one.

## Event trust format

`#{event_trusted}` is `1` while the server runs commands for a key or mouse binding whose event came from a client terminal under the same rules as a trusted delivery, and `0` everywhere else: bindings fired by `send-keys -K`, hooks, the command prompt, configuration files, `run-shell`, `source-file` and command-line clients. Commands nested under the binding (`if-shell -F` blocks, `{ }` groups, `run-shell -C`) see the same value, and their `send-keys` and `paste-buffer` writes take it as described in [Binding writes](#binding-writes). A binding that starts a process passes it on explicitly, for example `run-shell -b "activate-window.ts --trusted #{event_trusted}"`; a process that receives no value, or anything but `1`, treats the action as untrusted.

## Bounds

- Coverage: at most 1024 records per pane, merged by class; no contents are retained.
- Barrier: at most 64 KiB held and 1 second.
- Nested-client matching uses the same per-pane records; matching past the retained window yields untrusted bytes, never trusted ones.
- Notice formats are three integers per pane.

## Consumers

| Consumer | Uses | Emits when |
|---|---|---|
| Terminal activity (bottom and full-screen terminals) | pane input notice | `pane_input_count` advances on the terminal's host pane; open and close stay lifecycle events |
| Loading screen draft and scroll | pane input coverage | a decoded unit lies wholly in trusted records |
| Questions pane input, tab activation bindings | pane input coverage for stdin; `event_trusted` for bindings | trusted unit, or `event_trusted` is `1` |
| OpenCode TUI composer submit (pause lifted by a prompt) | pane input coverage for the TUI's own stdin | the decoded unit that submitted the prompt is trusted; see below |

### Binding a submission to a message

tmux knows panes and bytes, not sessions or messages. A consumer that must prove a specific submission (the OpenCode TUI marking `metadata.pause.source.origin = "human"` for one `(sessionID, messageID)`) does the binding itself, in the process that reads the pane:

1. The TUI writes an opening fence when the session becomes paused, and again after anything else has had the terminal (an external editor, a suspend). From that fence it counts the raw bytes it reads.
2. When a decoded unit submits the composer, the TUI writes a closing fence and reads the records in the same call. It does this once per submission, not per keystroke. If no closing fence arrives within the TUI's own short timeout, there is no verdict.
3. The submission is human only if the closing fence confirms the count since the opening one (see [Consumer rules](#consumer-rules)) and every byte of the submitting unit is in `t` records. Counting back from the closing fence alone is not enough, because nothing then shows that a byte was injected or lost in between. The TUI attaches that verdict to the message it creates from that submission, before the server's `chat.message` hook returns.
4. Anything that does not go through that reader is not human: a prompt delivered through an API, the composer bridge, a schedule, `send-keys`, `paste-buffer` or replay. Without a verdict, origin stays absent.

The verdict covers the submitting keystroke only. Text inserted earlier into the composer by other means does not change it, and tmux makes no claim about it.

Each consumer checks `input_provenance_version` first and records nothing derived from input on a server that does not report `1`.

## Acceptance test

`regress/input-provenance.sh` drives a private server through real PTY clients. It checks each row of the classification table, nested viewers, the coverage arithmetic and `gap`, the barrier, the fence, pane moves keeping their records, coverage over a control-mode client, `event_trusted` under real keys and `send-keys -K`, and that an unsupported server reports an empty version.
