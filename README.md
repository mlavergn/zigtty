# zigtty

> Terminal plumbing for Zig: programs on pseudo-terminals, raw mode, and driving a terminal that runs somewhere else from this one.

## Overview

zigtty collects the terminal code that several Zig projects had each written for themselves. It does six things:

- **Runs a program on a pseudo-terminal** (`Pty`). The program sees a real terminal, so shells, editors and anything that checks `isatty` behave as they would in a terminal window. POSIX uses a forked session leader with the terminal as its controlling one (`PosixPty`); Windows uses ConPTY (`WindowsPty`).
- **Runs a CLI and keeps what it printed** (`PtySession`, `PtyLogin`). `PtySession` keeps a program's output twice: as raw bytes, in a bounded ring that a reader resumes from an offset (`rawSinceOwned`), for a consumer with its own emulator; and as a screen (`VtScreen`, fed by `VtDecoder`) for one without. A `VtScreen` made with `initWithOptions(allocator, columns, rows, .{ .mode = .terminal, .scrollback_limit = n })` is a full terminal's screen: colours and attributes per cell, a history, the alternate screen, scroll regions, wide characters, DEC line drawing, insert mode, tab stops, synchronized output, the working directory (OSC 7), and the replies programs wait for (ziggui's `TerminalView` draws one). It also sends prompts (bracketed paste for multi-line text), keys, resizes, and `terminate`: asked to end, a grace period, then killed, together with whatever it started (SIGTERM and SIGKILL to its session on POSIX; on Windows its console closed, then its job ended). `PtyLogin` runs a CLI's sign-in, keeps its output as plain text (a line redrawn after a carriage return kept as it ends), reads a URL or a code out of it, types a pasted code back (one line, its control bytes dropped), and reports how it ended. Both run on macOS, Linux and Windows (ConPTY).
- **Puts this terminal in raw mode** (`RawTerminal`). It uses termios on macOS and Linux, and VT input and output in UTF-8 on Windows. There are three modes (`RawMode`): `.full` passes every key through unechoed (Ctrl-C included) and output untouched, `.keys` reads keys one at a time for a line editor (every control key included: Ctrl-S, Ctrl-Q and Ctrl-V too) while `\n` still starts a new line, and `.secret` turns off echo for a password. The size can be read, and `deinit` puts everything back. So do SIGTERM, SIGHUP, SIGINT and SIGQUIT, before they take effect, so a killed program never leaves the terminal raw.
- **Reads this terminal from a loop** (`LocalTerminal`). Stdin may be a terminal or a pipe: it reads with a timeout either way, reports the size (80x24 when there is none), switches raw modes on demand, and names keys (`readKey`, through `KeyDecoder`: arrows, word motion, Enter, Backspace, Ctrl-C, Ctrl-D).
- **Drives a terminal that lives elsewhere** (`TtyClient`): a local pseudo-terminal, or a shell on another machine reached over any transport. Keys and size changes go out through a `TtyRemote`, and output comes back through a `TtySink`. `Return ~ .` detaches, as in `ssh` (`TtyEscape`).
- **Talks to serial devices** (`SerialPort`): a USB-serial adapter, a board's bridge, or the tty a paired Bluetooth device gets. Raw at any rate (termios by name, `IOSSIOSPEED` past 230400 on macOS, or no rate for a Bluetooth link), opened without waiting for carrier, flushed on open. Three reads: `readAvailable` never waits and fails with `error.EndOfStream` once the device has gone (unplugged, hung up), `read` waits up to a timeout and reports the end, `readFor` listens out a window. `writeTyped` sends a typed Return as the device's line ending (`SerialOptions.line_ending`: CR, CR LF or LF), which its adopter names. A write gives up on a device that takes nothing for `SerialOptions.write_timeout_ms`. `findUsb` guesses the adapter. macOS and Linux.
- **Keeps log records for a pane** (`LogRing`): point `std_options.logFn` at `LogRing.logFn` and `install` a ring, and `std.log` records go to a fixed ring of the newest 256 (each cut at its first newline, or at 240 bytes on a character boundary) instead of stderr, for a full-screen TUI or a windowed app to draw. zigtui re-exports it for its log pane.

It started as the remote-terminal code of [zigupdater](https://github.com/mlavergn/zigupdater)'s developer link, where it carries a shell from a target machine to a developer's machine. Run on Windows 11 x64 (ConPTY) and Linux arm64. `LocalTerminal`, the raw modes, the signal handling and the key decoder came from [zigadb](https://github.com/mlavergn/zigadb)'s interactive shell and [zigrepl](https://github.com/mlavergn/zigrepl)'s line editor. `SerialPort` merges the serial ports of zigawr6843 (a radar board's 921600 data port), zigbt (Bluetooth serial links) and zigum980 (a GNSS receiver's baud sweep). All of these now use zigtty.

## Requirements

- Zig 0.17.1
- macOS (Apple Silicon), Linux (arm64, x86_64), Windows 10 1809 or later (x64, arm64)
- macOS links libc (`grantpt`, `unlockpt`, `ptsname_r`; it opens `/dev/ptmx` itself). Linux and Windows need no system libraries.

## Setup

```sh
git clone git@github.com:mlavergn/zigtty.git
cd zigtty
make validate   # clean, format, lint, build, test
make cli        # the demo CLI alone: zig-out/bin/zigtty
```

The first `zig build` may print "cloned missing dependencies; re-run zig build" and exit 1. That is expected; run it again.

To use it from another project, add it to `build.zig.zon`:

```zig
.zigtty = .{
    .path = "../zigtty",
    .clone = "git@github.com:mlavergn/zigtty.git",
},
```

Then import the module in `build.zig`:

```zig
const zigtty = b.dependency("zigtty", .{ .target = target, .optimize = optimize }).module("zigtty");
module.addImport("zigtty", zigtty);
```

## Configuration

None. The library reads nothing from the environment on its own: callers pass the environment a program inherits, and its `TERM`.

## Usage

The demo CLI, `zig-out/bin/zigtty`, shows each part at work:

```sh
zigtty                          # your shell on a pseudo-terminal here; Return ~ . leaves
zigtty -- top                   # a command instead (exits with its status)
zigtty serial                   # a serial console: the first USB-serial adapter at 115200
zigtty serial /dev/ttyUSB0 921600
zigtty screen -- top -l 1       # run a program unseen, print its screen as text
zigtty screen --wait 3000 -- vim -u NONE /etc/hosts
zigtty keys                     # each key typed: its bytes and what it decodes to
zigtty -v ...                   # with debug logs (stderr, CRLF-ended so raw mode stays tidy)
```

`make run ARGS="serial"` runs it through the build. A subcommand's name wins over a program of the same name: `zigtty -- screen` runs GNU screen.

In a program, open the remote terminal with the client's size and sink, then attach. Here the "remote" is a local `Pty`; for a shell on another machine, the transport does the same job:

```zig
const zigtty = @import("zigtty");

var client = try zigtty.TtyClient.init(io);          // raw mode, if there is a terminal
defer client.deinit();

var pty = try zigtty.Pty.spawn(allocator, io, environ, null, client.size(), "xterm-256color");
defer pty.deinit();
pty.watch();                                           // Windows: close the console when the shell exits

// A worker reads `pty` into `client.sink()` (`write`, then `exit(pty.wait())`).
// `remote` is a `TtyRemote` that writes keys to `pty` and resizes it.
const code = try client.attach(remote);                // until the shell exits or `~.`
```

`cli/client.zig` (`LocalSession`) is the complete version of this example.

`TtyClient` reads keys while a worker delivers output. A program that does both on one thread, like zigadb's device shell, uses `LocalTerminal` instead:

```zig
var terminal = try zigtty.LocalTerminal.init(io);   // inspects stdin; nothing changes yet
defer terminal.deinit();                              // puts the terminal back
terminal.enterRaw(.full);                             // a no-op for a pipe

var input: [4096]u8 = undefined;
while (running) {
    // ... deliver output, then check terminal.size() for a resize ...
    const count = try terminal.read(&input, 0) orelse continue;   // null: nothing typed yet
    if (count == 0) break;                                         // end of input
    try send(input[0..count]);
}
```

A line editor uses `.keys` mode and `readKey`; zigrepl's `Repl` is the example.

## Architecture

```
src/
  module.zig            barrel: the groups as namespaces, and every public type by name
  pty/                  programs on pseudo-terminals
    pty.zig             Pty: spawn a program or the login shell on a pseudo-terminal
    pty_posix.zig       PosixPty: fork, setsid, controlling terminal, exec (macOS, Linux)
    pty_windows.zig     WindowsPty: ConPTY, pipes, job, exit watch (Windows)
    pty_session.zig     PtySession (+ PtySessionOptions, PtyRawSlice): a CLI, its raw output and its screen
    pty_login.zig       PtyLogin (+ PtyLoginEnd): a CLI's sign-in, as plain text
  vt/                   terminal output: pure parsing, no system calls
    vt_decoder.zig      VtDecoder (+ VtEvent, VtCsi, VtOsc, VtIntermediateEscape): terminal output to events
    vt_screen.zig       VtScreen: the grid those events paint, as a capture or a terminal
    vt_screen_options.zig  VtScreenOptions, VtScreenMode (vt_screen_mode.zig): what a screen models
    vt_style.zig        VtStyle, VtColor (vt_color.zig): a cell's colours and attributes
    vt_line.zig         VtLine: one history or visible line, characters and styles
    vt_cursor_shape.zig VtCursorShape, VtMouseTracking (vt_mouse_tracking.zig): modes a program sets
  tty/                  this process's own terminal, and driving one elsewhere
    raw_terminal.zig    RawTerminal, RawMode: this terminal in raw mode, signal-safe
    terminal_size.zig   TerminalSize
    terminal_attributes.zig  TerminalAttributes: a terminal's termios (Linux: the kernel's own ioctls)
    local_terminal.zig  LocalTerminal: stdin, terminal or pipe, raw on demand, keys
    key_decoder.zig     KeyDecoder, Key, KeyEvent: bytes to keys for a line editor
    tty_client.zig      TtyClient, TtyRemote: drive a terminal elsewhere from this one
    tty_escape.zig      TtyEscape, EscapedInput: `~.` detach at the start of a line
    tty_sink.zig        TtySink: where a terminal's output goes
  serial/               serial devices (macOS, Linux)
    serial_port.zig     SerialPort (+ SerialOptions, SerialLineEnding): a device in raw mode at any rate
  logging/              std.log records kept in memory
    log_ring.zig        LogRing (+ LogRecord): the newest records, for a TUI's or a GUI's log pane
cli/                    the demo
  client.zig            Client (dispatch) and the shell: a Pty in this terminal through TtyClient
  serial_console.zig    zigtty serial: SerialPort through TtyClient
  screen_capture.zig    zigtty screen: PtySession and its VtScreen
  key_inspector.zig     zigtty keys: LocalTerminal and KeyDecoder
  cli_args.zig          the command line; cli_log.zig the logger
```

Data flow: typed keys go from `RawTerminal` through `TtyEscape` to `TtyRemote.input`. Output goes from the remote program into `TtySink.write`, which writes to this terminal from whichever thread delivered it. Exit statuses arrive through `TtySink.exit`.

## Terminal code across the projects

zigtty is meant to replace these copies. A survey of the `zig*` projects in `mlavergn/` found the following.

**Pseudo-terminals: running a program on a PTY**

| Project | Files | What it does |
|---|---|---|
| zigupdater | `src/tty/pty*.zig` | The origin of `Pty`, `PosixPty` and `WindowsPty`. The only implementation with Windows ConPTY. |
| zigvaxis | `src/widgets/terminal/Pty.zig`, `Command.zig` | `posix_openpt`, `grantpt`, `unlockpt`, `ptsname` and macOS's own `ioctl`, for the embedded-terminal widget. |

**Raw mode: this terminal**

| Project | Files | What it does |
|---|---|---|
| zigvaxis | `src/tty.zig` | termios, plus Windows console modes and console input (`ReadConsoleInput`, `WriteConsoleInput`). |

**Serial ports through termios** (all folded into `SerialPort`; each project now uses zigtty)

| Project | Files |
|---|---|
| zigawr6843 | `src/serial.zig` (the radar evaluation board's two ports; its rates are now `Session.cli_baud`/`data_baud`) |
| zigbt | `src/serial.zig` (Bluetooth serial ports) |
| zigum980 | `src/serial.zig` (custom baud rates through macOS's own `ioctl`; its sweep is now `Um980.bauds`) |

**Only a "stdout is a terminal" check** (nothing to move): zigprompt, zigunoq, zignanogpt and zigum980 `cli/probe.zig`.

Before this library, opening a PTY and making the child a session leader with that terminal as its controlling one was written in zigupdater and zigvaxis; zigupdater now uses zigtty. Raw mode was written three times; zigrepl's and zigadb's copies are now gone, leaving zigvaxis's.

## License

MIT. See `LICENSE`.
