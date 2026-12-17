# rtach

Terminal session persistence for Clauntty.

## Build

```bash
zig build                   # Build
zig build test              # Unit tests
zig build integration-test  # Functional tests (bun)
zig build cross             # Cross-compile all targets
```

## Files

- `src/main.zig` - CLI entry
- `src/master.zig` - Server: PTY, socket, event loop
- `src/client.zig` - Client: attach, raw terminal
- `src/protocol.zig` - Wire protocol
- `src/compression.zig` - zlib wrapper for terminal data compression
- `src/ringbuffer.zig` - Scrollback buffer
- `src/shell_integration.zig` - Shell integration scripts, and the startup-file wrappers in `~/.clauntty/shell-integration` (zsh: ZDOTDIR points there, so every zsh startup file needs a wrapper or the user's is skipped)
- `src/ws.zig` - `rtach ws`: workspaces, tabs and split layouts over sessions
- `src/picker.zig` - `rtach` with no arguments (or `clauntty` in a terminal): the workspaces and panes the app shows, for a laptop terminal. Enter attaches; the client returning (Ctrl+\ or the pane ending) comes back to the list after resetting the modes the program left on. `n`, `N` and `x` run `ws.call`, which tells the app to refresh but not to switch (each device keeps its own place). Tests: `tests/picker.test.ts`, in a Bun PTY.
- `src/spawnd.zig` - macOS LaunchAgent that starts masters in the desktop session
- `src/sys.zig` - Thin wrappers for fd, socket and process calls (Zig 0.16 removed most `std.posix` ones; files go through `std.Io`)

## Version Bumping

When releasing a new rtach version, update **both** files:

1. `src/main.zig` - Update `pub const version = "X.Y.Z"`
2. `../clauntty/Clauntty/Core/SSH/RtachDeployer.swift` - Update `static let expectedVersion = "X.Y.Z"`

The iOS app uses the version to determine when to redeploy the binary to remote servers.

## Protocol (v2.6)

- Magic: `RTCH` (0x48435452)
- Client→Server: `[type:1B][len:1B][payload]` (max 255B)
- Server→Client: `[type:1B][len:4B][payload]`
- Active claim: `[type=10][len=0]` (foreground client for commands)
- Input to the PTY (`push`, raw clients) goes through `Master.writePty`: a non-blocking write takes what the PTY has room for (about 1KB on macOS until the program reads), the rest queues (up to 1MB) and a libxev write on a `dup` of the PTY fd sends it as the PTY takes it (epoll allows one watcher per fd, and the PTY's read is always armed). Queued input doesn't survive a live upgrade. Tests: `tests/paste.test.ts` ("paste to a program that isn't reading yet").

### Terminal size

The master keeps each client's last `winch` size. The PTY takes the size of the client in use: the one that last claimed (`claim_active`), typed, or attached without ATTACH_FLAG_BACKGROUND. Being used marks every other client yielded (`takeUse`), so the size stays with it: when it pauses, detaches or disconnects, the size stays where it is, and it stays that client's (told `yours`, so a laptop switching back to the pane shows no "in use" pill), rather than going to a device that only shows the pane (a phone streaming it in its overview); another device takes it by being used. A `pause` yields too. The exception is a client left alone: the only attached, unpaused client gets its size. The app attaches with ATTACH_FLAG_BACKGROUND (`rtach --proxy --background`, since 2.32.0): loading a pane isn't using it. A `claim_active` with payload byte CLAIM_FLAG_COMMANDS_ONLY routes commands and workspace news to the client without being use (the phone at launch, in the foreground, switching windows); a plain claim (Tap to use here, the Mac app in front) is use. The proxy forwards claims as they are. Input that's only the client's terminal answering the program (`query_filter.onlyReplies`: cursor position, device attributes, mode, color and window reports, focus in/out) is passed on but isn't use: with two devices showing Claude Code, which asks after each redraw, each answer took the size and the pane flipped between them many times a second. Every client getting output gets a query and its terminal answers it, so only one client's answers (`onlyAnswers`: those replies without focus in/out) reach the program (`takeAnswer`, 2.44.1): the one that answered last, until it has been quiet for a second, paused or left, when the next to answer takes over. With two devices showing agy, it read one cursor position report and the other was typed at the prompt after it exited. Tests: `tests/answers.test.ts`. A client in use without a size yet (it claimed before its first winch) keeps the PTY's size until its winch and is told the size is its own, so it sends one. A client that sends `want_size` (type 12; the handshake has flag `1 << 1` when the master answers it) gets `pty_size` (response 7: rows u16, cols u16, flags u8 with bit 0 "yours") right away and whenever the PTY's size, or whether it's that client's, changes. The app then draws a pane a laptop is using at the laptop's size, scaled to fit, and says it's in use on another device; older clients never ask, because they don't skip unknown response types. The proxy forwards `want_size`. Tests: `tests/size-handoff.test.ts`.

### Session start

`-A` takes an exclusive `flock` on `<socket>.lock`, then connects to the socket. If a master answers, it attaches. Otherwise (no socket, or a stale one) it forks a master and holds the lock until the master signals, over a pipe, that it listens. The lock file is never removed (that would let two processes hold different "locks"). A master removes its socket and `.cmd` FIFO on exit only if the path still has the inode it created, and before the socket its `.state`, `.title` and `.log`. A master that crashes or is killed can't: `rtach sweep [--json]` (run by the app after `rtach upgrade`, once per host per launch) deletes what sessions with no master left, except their `.log`, which it keeps 7 days as the only record of why the session died. It skips sessions whose `-A` lock is held or whose files changed in the last minute (a master that's starting can look dead), and deletes a lock only while holding it. Tests: `tests/sweep.test.ts`. Tests: `tests/session-lock.test.ts`. `-a` (attach only) exits 3 when there's no session (no socket, or no master on it), so the app can tell a session that ended from a dropped connection. The app's workspace tabs attach with `-a`: with `-A`, a tab reconnecting just after its pane was closed (or its shell exited) re-created the session. Tests: `tests/attach-missing.test.ts`. When a session ends (its shell exits, or the master is stopped), the master sends `ended` (a command frame) to every framed client before closing them, so the app ends the window at once instead of reconnecting to find no session. A live upgrade doesn't send it. Tests: `tests/ended.test.ts`.

### Workspaces (`rtach ws`)

A pane is an ordinary session. `~/.clauntty/workspaces/<id>.json` groups panes: `{id, name, cwd, tabs: [{id, name, layout}]}`, where `layout` is a pane id or `{"split":"h|v","ratio","a","b"}` and a tab's panes are its leaves in order. `workspaces/order` is a JSON array of ids: `list` and the picker follow it, then any it doesn't have, oldest first; every save rewrites it. `ws new` goes after `--after WS`, else the current pane's workspace, else last; `ws reorder WS [--before OTHER]` moves one. `ws resize PANE OTHER RATIO` sets the split between two panes (the smallest holding both), PANE's side getting RATIO (kept 0.1–0.9); the Mac app's divider sends it. `ws move PANE OTHER --left|--right|--up|--down` takes PANE out (its sibling taking its place) and splits OTHER in half, PANE on that side; OTHER can be in another tab or workspace, and a tab or workspace left empty goes. The Mac app sends it when a pane is dragged by its title. Changes go through `rtach ws new|tab|split|close|end|add|move|rename|reorder|resize|list [--json]`, under one flock on `workspaces/.lock`, with temp file plus rename. PANE arguments default to `$RTACH_SESSION_ID` (set in every session, with `RTACH_SOCKET`), else the pane the app shows (`~/.clauntty/active`), so an agent outside rtach can act on what the user is looking at. New panes start in the workspace's `cwd` (the git root for `ws new`) by running this binary's `-n`, so they go through spawnd. A new pane doesn't get its caller's environment, only what a session the app opens over SSH would have: `pane_env` in `ws.zig` (HOME, USER, SHELL, TERM, the locale, …), the system's default PATH, then the shell's startup files. With the caller's whole environment, a pane an agent opened (`clauntty ws new -- claude`) belonged to that agent: a Claude there inherited `CLAUDECODE` and `CLAUDE_CODE_SESSION_ID` and took itself for the agent's child (no transcript, the parent's messaging socket). Don't start them with `std.process.run`: its children get the Io's environment, which is empty. `new|tab|split ... -- CMD` puts CMD in the pane's `CLAUNTTY_RUN`; the shell integration (bash, zsh, fish; others are refused) runs it at the first prompt (zsh: typed and accepted in ZLE) and unsets it, so the shell stays when it ends. A master clears `CLAUNTTY_SHELL_INTEGRATION` for its shell, which a pane started from another pane inherits. It sets `SSH_TTY` to the session's own PTY: the devices using a pane are elsewhere, and programs that copy through the terminal (OSC 52) only under SSH (Codex, Neovim) otherwise copied to the host's clipboard alone; a pane from `ws` had no SSH variables (2.35.0). `clauntty ws` is `rtach ws` (`ws.run`). A master that exits takes its pane out (`ws.paneEnded`); `list` drops panes whose master doesn't answer. A tab's last pane takes the tab, a workspace's last tab the workspace. Changes send `workspace;<ws>/<pane>` (or `workspace;`) through `cli.notify` to the session the app shows on this machine (active pointer), else this session's pipe; the app refreshes and shows the new pane. `--quiet` only tells the app to refresh, not to show the new pane (before 2.32.5 it told it nothing, so a workspace an agent made with `--quiet` didn't appear). The app's own `ws` commands pass `--quiet`, except `reorder` and `resize`. The app makes every tab a workspace: a new tab is `ws new`, Close is `ws end`, and sessions in no workspace are adopted with `ws add`. Tests: `tests/workspaces.test.ts`, each with its own HOME under /tmp (socket paths max 104 bytes on macOS).

### Every device hears changes (`active.devicePath`)

Besides the single active pointer (the device in use), each device has one: when a client with a client id claims active, its master writes `~/.clauntty/devices/<id in hex>` with its command FIFO, and clears it when that client leaves (unless another of its clients is still attached there). `cli.notify` (workspace changes from `ws`, agents' state from masters) writes `@<id>;<kind>;<value>` to each device's FIFO, and that master gives it to that device's client only (`sendCommandToDevice`); a FIFO nobody reads drops its pointer. A `workspace;<ws>/<pane>` (show the new pane) also goes the old way, to the device in use only; the others get `workspace;` (refresh). Without device pointers, the old way alone. Tests: `tests/devices.test.ts`.

### Modes restored on attach (`src/term_modes.zig`)

The replay is the last 16KB (none on the alternate screen), so state a program set at startup is
before the cut. `TermModes` follows the raw PTY output and the master sends a new client
`restoreSequence` after the replay: DEC flags (DECCKM, ?1004, ?2004, ?2031), mouse event and
format, autowrap, cursor visibility, the keypad mode (`ESC =`), xterm's key modifier options
(`ESC [ > 4 ; 2 m`, modifyOtherKeys), the cursor style (DECSCUSR) and the kitty keyboard flags.
Claude Code pushes kitty flags (`ESC [ > 5 u`) and sets modifyOtherKeys at startup, on the normal
screen; without them back, the terminal sent the older key encodings after a reattach. Kitty flags
are a stack per screen, as in Ghostty: on the alternate screen the main screen's go out before the
`?1049h`. RIS (`ESC c`) resets everything. They carry through a live upgrade (`upgrade.State`). Not
tracked: the scroll region and origin mode (size-dependent), colors, charsets. Tests: unit tests in
`term_modes.zig`, `tests/functional.test.ts` ("restores terminal modes"), `tests/upgrade.test.ts`.

### Ready after an attach

A client that attaches with ATTACH_FLAG_READY (the app's proxy, `rtach --proxy --ready`; the handshake has HANDSHAKE_FLAG_READY) gets `ready` (response 8, empty) when the screen is ready to show. A shell's comes right after the replay. A program on the alternate screen gets no replay and only redraws on a real size change (Node ignores a SIGWINCH at the same size), so unless the attach changed the size, the master nudges (`startNudge`): the PTY one row short of `winsize` until the program's next output (outside a synchronized frame, `TermModes.sync_frame`), or NUDGE_TIMEOUT_NS on the idle tick, then back, then `ready`. That client doesn't get the program's output meanwhile (the short redraw); after `ready` comes the redraw at the real size. A real size change meanwhile ends the nudge. A program busy writing anyway (a spinner) can write before it reads the change, which ends the nudge early. When the nudge times out (the program didn't draw), `ready` isn't empty (2.37.0): READY_FLAG_NO_REDRAW, then the foreground program's name. The screen stays blank until that program draws, so the app says it isn't responding (Claude Code stuck behind a macOS permission dialog on the host left a blank pane with no sign why). Older clients read `ready` by its length and skip the payload. Tests: `tests/ready.test.ts`.

### Pane state (`src/pane_state.zig`)

Codex (2.42.0) uses `clauntty agent-state --agent codex STATE` from
`~/.codex/hooks.json`. Review the commands in Codex with `/hooks`. PermissionRequest
blocks, PostToolUse unblocks, Stop finishes, Interrupt returns to idle and SessionEnd
clears the pane. The spinner alone only indicates work. Its glyphs overlap Claude's,
so check the foreground process. Codex session ids do not belong in Claude chat.

For a shared Codex daemon (rtach 2.43.0), set this in the existing `[tui]` section
of `~/.codex/config.toml` on the host, then start a normal Codex terminal:

```toml
terminal_title = ["spinner", "thread-id", "thread-title", "project"]
```

The setting affects all Codex terminal titles on that host. Keep thread-id first
after the optional spinner. Codex 0.177.1 shows the first 29 UUID characters and
three dots. Without a pane pipe, the hook matches session_id to exactly one
foreground Codex title in the session snapshots. The master rechecks the title
before applying `codex;<thread>;<status>;<task>` so a late hook cannot update
a different conversation after /resume. There is no active-pane or cwd fallback.
The direct pipe still works for older standalone clients without a thread title.

Commands Codex runs have the same problem: the daemon gives them no `RTACH_*` variables,
or its first client's. `show`, `tab` and `review` find their pane from `$CODEX_THREAD_ID`
the same way (`cli.paneId`, 2.43.1), and name no pane rather than one showing another
thread. The master unsets the variable in new sessions, so a pane Codex opened isn't
taken for Codex's own.

The master probes the terminal's foreground process every second (`tcgetpgrp`, then libproc on macOS or `/proc` on Linux) for its name and directory. Agents: Claude Code and Antigravity's CLI (`agy`, 2.41.0; `Agent.antigravity`). Antigravity's hooks run `clauntty agent-state --agent antigravity STATE`, which sends `state;STATE:antigravity;…` (Claude's line has no agent, so older masters read it) and prints what agy reads back (`{"decision":"allow"}` for PreToolUse, which must decide; `{}` for the rest), in rtach or not. Its hooks (the app's `deployAntigravityHooks`): SessionStart idle, PreInvocation working (its `lastUserInput` is the task), PreToolUse on `ask_question` blocked, PostToolUse working, Stop done (working while `fullyIdle` is false: background commands still running). No hook fires for an approval: its title command does, on every state change (`agent-state --agent antigravity title`, printing "Antigravity" as the title): `tool_confirmation_pending` is blocked, `agent_state` "working" is `unblock` (working again, only if it was blocked). No hook fires when it ends either: the agent ends when anything but `agy` is in front (`setForeground`); its commands run in terminals of its own. Agy in a pane sees `SSH_TTY` (rtach sets it) and keeps its sign-in in a file rather than the keychain, so it may ask to sign in once there. Tests: `tests/pane-state.test.ts` (a stand-in `agy` built with cc). Claude's state comes from hooks: `clauntty agent-state working|blocked|done|idle|end` (Claude Code's hooks, deployed by the app) writes `state;<status>;<note>` to `$RTACH_CMD_PIPE`, which the master handles instead of forwarding; outside an rtach session the command does nothing. Without hooks, Claude Code's title counts (spinner: working, ✳: idle). The UserPromptSubmit hook's prompt becomes the pane's `task` (a `task;` line before the state line): its first line, without `[Image #n]`/`[Pasted text …]` placeholders, cut to 120 bytes; slash commands and Claude Code's own tagged messages (`<task-notification>` when a background task finishes) don't count, and SessionStart (`idle`) or `end` clears it. The app titles an agent pane with it when Claude's own title is just "Claude Code". Every hook's JSON has Claude Code's `session_id`, which the hook sends first as an `agent-session;` line: the state's `agent_session` (2.40.0; only an id's characters, as the app types it into `clauntty-chat --resume` to open the pane's Claude in its chat view), cleared by `end`. While the agent is done, the state has `done_at` (unix ms when it went to done; a repeated done keeps it, a live upgrade carries it), so the app can tell a finish the user has seen from a new one across its restarts. On a change the master writes `<socket>.state` (one JSON line) and, for sessions in `~/.clauntty/sessions`, sends `pane;<id>;<json>` to the app through `cli.notify`. `ws list --json` includes each pane's state, and `ws split` starts in the split pane's directory. Titles, notes, tasks and paths are made valid UTF-8 before they're stored or written as JSON (`fixUtf8`: a broken byte becomes `?`): Zig writes invalid UTF-8 as an array of numbers, and one such title made the app reject the host's whole `ws list`. Tests: `tests/pane-state.test.ts` (own HOME, a stand-in app pipe).

### Push notifications (`src/push.zig`)

A phone that's away (suspended, so not attached) hears about an agent through APNs. The app writes one line per phone to `~/.clauntty/push`: `<worker url> <device key> <phone id>`. When a pane's status changes to `done` or `blocked`, its master builds a notice (`push.line`: `<pane>;<kind>;<title>;<body>`, the title being the workspace and the agent's name) and sends `push;<notice>` to the session the app shows (`cli.notifyActive`), or handles it itself when there's none. The master handling it (`Master.handlePush`) does nothing if an app client there is attached and not paused; otherwise it runs `curl` for each line, posting JSON on stdin to `<url>/notify` (BusyBox `wget` where there is no curl, as on Alpine). A grandchild runs it so the master never waits. The same status again within 10s doesn't push again (an agent going blocked, working, blocked). The Worker is `clauntty/push/` in the app repo. Tests: `tests/push.test.ts` (a stand-in curl on PATH).

### Commands for the app (`src/cli.zig`)

`clauntty show`, `tab`, `forward` and `open` go to the session the app shows on this machine (the active pointer, if its master answers), else to this session's pipe (`appTarget`). The app lets idle panes' channels go, so a pane's own pipe may have no app client, and its master drops commands it can't pass on. `tab` sends `open;<port>;<pane>` so the app files the page under that pane's workspace (`<pane>` empty outside rtach; older rtach sent `open;<port>`). `tab 8000/path` or `tab http://localhost:8000/path` adds the path, everything after the port: `open;<port>;<pane>;<path>`; the app opens the page there, or takes a page already open on the port there (2.39.0+; an older app files it under the workspace shown and ignores the path). Tests: `tests/show.test.ts`.

### Images (`clauntty show`, `src/inbox.zig`)

`clauntty show FILE...` (images, or videos the app can play: mp4, mov, m4v; `cli.isMediaPath`) copies each file to `~/.clauntty/shown/<id>/<name>` (`inbox.copy`: a clone on a Mac, else a copy; 2.44.0), writes an inbox entry per file (`~/.clauntty/inbox/<id>`: the copy's path, then on a second line the pane that sent it) and sends `image;<id>;<pane>;<copy>` (the pane is `$RTACH_SESSION_ID`, empty outside rtach) to the session the app shows, else to this session's pipe. Going through the shown session means an image from a pane that's off screen still arrives right away. In agent mode the app puts it in the corner of that pane's window. The app reads the copy, not the file, because it reads over SSH exec: on a Mac a login over SSH can't read `~/Desktop`, `~/Documents` or `~/Downloads` unless Remote Login has full disk access, while the pane running `show` usually can (a video on the Desktop came up "File not found or empty"). With nowhere to copy it (a sandbox), the entry names the file itself. The app deletes an entry, and its copy, once it has shown it, and shows entries left behind when it connects; `show` prunes entries and copies older than 6h, and so does the app's cleanup after each deploy (`RtachDeployer.cleanupDrops`), for a host where `show` doesn't run again. Tests: `tests/show.test.ts`.

### Reviews (`clauntty review`, `src/review.zig`)

`clauntty review NOTES.json [--repo DIR] [--base REF]` hands a code change to the app as a review. The notes are the agent's judgement (priorities, comments; the format is in the app's `Review.swift`). It runs git and writes one bundle, `~/.clauntty/reviews/<id>.json`: the notes as given, the unified diff, and per file its status, +/− counts and full old and new contents (the app highlights whole files). `--base`/`"base"`: a ref against the working tree (untracked files included, the first 50), or `a..b` / `a...b` between commits. Lockfiles, `linguist-generated` files, minified ones, binaries and files over 512KB come collapsed: counted, with no contents and out of the diff. git gets this process's environment (`std.process.run`'s children otherwise get the Io's, which is empty) and its path from `$PATH`. It sends `review;<id>;<pane>` like `show` (with no app listening, the app finds it when it connects), then waits: the app writes the user's comments to `<id>.reply`, which the command takes by renaming it to `<id>.taken`, prints and exits, deleting the bundle. That wakes the agent that ran it as a background command. The app treats a reply still there after 3s as nobody waiting, takes it back by renaming it itself (one rename wins) and types the comments into the pane instead. A bundle deleted meanwhile (the app discarded the review) ends the command with "closed without comments". Reviews older than 24h are pruned when a new one is made. Tests: `tests/review.test.ts`.

### Live upgrade (`src/upgrade.zig`)

A running session moves to a newer rtach without ending. `upgrade;<rtach>` on its command pipe makes the master (after the rest of that read) write `<socket>.resume` and `execve` the new binary as `rtach --resume <socket> <pty fd> <socket fd> <pipe fd> <shell pid>`. Same process, so the shell stays its child; the PTY, listening socket and pipe stay open (close-on-exec is cleared on those three and set on every other fd, so the event loop's fds don't survive to steal PTY reads). Clients are shut down and reattach: the app reconnects, and a terminal client (`client.zig`, e.g. a laptop in the picker) reconnects to the same socket by itself when the connection closed without `ended`, attaching with `ATTACH_FLAG_RESUME` (an attach payload byte after the optional client id). The new master then sends it only what it wrote since it took over (`resumed_at`), no replay and no modes, so nothing shows twice. A master that's gone refuses the connection and the client exits. The running client is the binary the terminal started, so the upgrade that ships a client change still drops it once. The state file is the first line JSON (`upgrade.State`: scrollback size and position, modes, title, pane state, a partial pipe line), then the scrollback's bytes. What keeps the session is on the command line, so a state file the new version can't read (`format` mismatch, bad JSON) only costs the scrollback. Fields can be added without bumping `format`: readers ignore unknown ones and default missing ones. An upgrade that can't happen (not executable, the binary it already runs, exec fails) leaves the master running as it was. `rtach upgrade [--json] [SESSION...]` sends `upgrade;<this binary>` to every master whose `.state` reports an older `"rtach"` version (2.19.0+ write it; older masters are "too old" and need a restart) and waits up to 5s for them to report the new one. The app runs it from `RtachDeployer.ensureDeployed`, once per host per launch. Tests: `tests/upgrade.test.ts`.

### spawnd (macOS)

A master started over SSH is in macOS's Background session, where the login keychain isn't available, so code signing fails inside the session. `rtach spawnd install` copies rtach to `~/.clauntty/bin/rtach-spawnd` (the app's cleanup deletes only `rtach-<version>` binaries) and loads a LaunchAgent (`com.clauntty.rtach-spawnd`, Aqua only). launchd listens on `~/.clauntty/spawnd.sock` and starts spawnd on the first connection; spawnd exits after a minute idle. When a client has to create a master and spawnd answers, spawnd runs `<the client's rtach> --no-spawnd -n ...` with the client's environment and cwd, and the client attaches as usual. If spawnd doesn't reply within 3s (launchd accepts the connection even when it can't start spawnd), the client starts the master itself unless one now answers. Without spawnd the client starts the master itself (Linux, or spawnd not installed). Without spawnd, a client on macOS that isn't in the desktop session (`launchctl managername` isn't `Aqua`) has the master write a one-line notice to the terminal before the shell starts. The app offers to install spawnd on Mac hosts (once per run) and reruns `install` when spawnd's copy differs from the deployed rtach. `rtach spawnd status|uninstall`; log in `~/.clauntty/spawnd.log`. `RTACH_SPAWND_SOCKET` overrides the socket (empty: don't use spawnd; `tests/.env.test` sets that). Tests: `tests/spawnd.test.ts`.

### Compression

Terminal data can be compressed to reduce bandwidth (30-60% savings on typical output).

**Upgrade packet** (client→server):
- No compression: `[type=7][len=0]`
- With compression: `[type=7][len=1][compression_type]`
  - `compression_type=0x00`: none
  - `compression_type=0x01`: deflate

**Response compression** (server→client):
- High bit (0x80) of type byte indicates compression
- `type=0x00`: uncompressed terminal_data
- `type=0x80`: deflate-compressed terminal_data
- Only data ≥64 bytes is compressed (overhead not worth it for small packets)

**Format**: Uses **raw deflate (RFC 1951)** without zlib header/trailer. This is compatible with Apple's `COMPRESSION_ZLIB` which expects raw deflate despite the name. Do NOT use zlib format (RFC 1950) with header/checksum.

**Compatibility**: Clients sending `[7,0]` (CLI/raw terminals) get uncompressed responses. iOS Swift client sends `[7,1,0x01]` to request compression.

## Dependencies

- **libxev**: Event loop, upstream mitchellh/libxev pinned to the same commit as ghostty
- **zlib**: Compression (compiled from source via [allyourcodebase/zlib](https://github.com/allyourcodebase/zlib) for cross-compilation support)
