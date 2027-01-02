<p align="center">
  <img src="assets/logo.svg" alt="omp-term.nvim" width="480">
</p>

# omp-term.nvim

[![CI](https://github.com/yukimemi/omp-term.nvim/actions/workflows/ci.yml/badge.svg)](https://github.com/yukimemi/omp-term.nvim/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](https://github.com/yukimemi/omp-term.nvim/blob/main/LICENSE)
[![Neovim 0.11+](https://img.shields.io/badge/Neovim-0.11+-57A143?logo=neovim&logoColor=white)](https://neovim.io)

Run [omp](https://omp.sh) in a Neovim terminal buffer and write your prompts in a real Neovim buffer. Pure Lua: no
denops, no daemon, no omp extension.

omp's own TUI runs unmodified inside the terminal, so everything it draws keeps working: `ask` choice dialogs, the
interactive shell it opens for you, clipboard image paste, `/` commands.

![omp-term.nvim demo](vhs/demo.gif)

<sub>Regenerate with `bash vhs/regen.sh` (Docker + `OPENROUTER_API_KEY`).</sub>

## Requirements

- Neovim >= 0.11
- `omp` on `PATH` (on Windows `omp.exe` is preferred over the `omp.cmd` wrapper; set `exe` to override)

## Install

With [rvpm](https://github.com/yukimemi/rvpm) (recommended):

```sh
rvpm add yukimemi/omp-term.nvim --on-cmd '/^Omp.*$/'
```

Or in `config.toml`:

```toml
[[plugins]]
url = "https://github.com/yukimemi/omp-term.nvim"
on_cmd = ["/^Omp.*$/"]
```

No `setup()` call is required. Add `setup = {}` (rvpm >= 3.48.0) or pass options, e.g. `setup = { opener = "botright 80vsplit" }`,
to change the defaults below.

Or with [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{ "yukimemi/omp-term.nvim", cmd = { "Omp", "OmpRepo", "OmpToggle", "OmpSwitch", "OmpSessions", "OmpNext", "OmpPrompt", "OmpSend", "OmpAttach", "OmpSave", "OmpRestore" } }
```

## Commands

| Command | Action |
| --- | --- |
| `:Omp [args]` | Open omp in a split, or focus the existing one. `:Omp!` always starts a new one. Tab-completes CLI flags |
| `:OmpRepo [args]` | Pick a git repo under `repo_root` with `vim.ui.select` and start a new omp there. Tab-completes CLI flags |
| `:OmpSwitch` | Pick one of several omp consoles and focus it (also reopens a hidden one) |
| `:OmpSessions` | Toggle a sidebar of running consoles and saved sessions across projects |
| `:OmpNext` | Jump to the next session waiting for you (see Waiting sessions) |
| `:OmpToggle` | Show or hide the console |
| `:OmpPrompt` | Open the prompt buffer under the console |
| `:OmpHistory` | Open a read-only plain-text snapshot of the complete terminal scrollback for searching and yanking |
| `:[range]OmpSend [text]` | Add an `@file[:l1-l2]` reference to the prompt. Unsaved buffers are snapshotted to a temp file |
| `:OmpAttach` | Pick a running omp session (`omp collab list`) and join it (`omp join`) |
| `:OmpDetach` / `:OmpReattach` | Keep omp running without Neovim, and show it again (see Persistent sessions) |
| `:OmpSave` / `:OmpRestore` | Save the list of running sessions, and reopen them after a reboot (see Surviving a reboot) |
| `:OmpGhost` | Copy the prediction (ghost text) shown in omp's composer into the prompt, without accepting it in omp |

While the cursor is in the console in Terminal mode, typing goes straight to omp. Leave it with `<C-\><C-n>`, or set
`terminal_normal` (see Configuration) to use another key.
New consoles enter Terminal mode automatically. Focusing an existing console does not; press `i` to resume typing.

Interactive `:qa`, `:wqa`, and the final `:q` warn and cancel if an omp console is still running, including hidden
consoles. Exit omp first, or use `:qa!` to force Neovim to quit.

## Session sidebar

`:OmpSessions` opens a left sidebar. Running sessions are listed first, including hidden and detached consoles,
external Collab hosts (such as those started by omp-deck), and saved sessions owned by another running omp process
(including omp-deck Direct sessions). History shows the most recently modified saved sessions across projects,
with the session title (or first prompt). Empty transcripts are omitted from History.
Collab guests and their published original session share one Running entry when the replica identifies its parent;
selecting it prefers an existing console. Opening a session uses the configured `opener` without replacing the sidebar.
If the opener leaves focus on the sidebar (for example, `enew` when the sidebar is the only window), the session
opens in a split to its right, or a new tab if that split cannot fit. Errors from the configured opener are reported.
The opener runs from the original window when available, including floats, and retains normal Ex behavior:
`tabnew` opens a tab, `only` closes other windows, and a command such as `enew!` can discard unsaved edits.

Running and History are trees grouped by git repository, the most recently used first in History. Linked worktrees
belong to their repository. So do removed ones whose path contains the `<owner>/<repo>` of a repository with listed
sessions. Their rows also name the worktree. A session started outside a repository is listed under its directory. Only
the repository you are in is open at first: that of the console under the cursor, or of the current directory. The
header of a repository shows how many sessions it has, `★` if one is marked, and `input required` or `busy` if one is
running so.

Repositories are ordinary folds: `za`, `zR`, `zM` and your own fold mappings work, and a `/` search opens the
repository it lands in.

Live collab status is shown as `input required`, `busy`, or `idle`, with `unknown` when it is unavailable.
The sidebar polls `omp collab list --json` asynchronously while visible in the current tab and Neovim has focus,
even when no console is open. The next poll is scheduled after the previous one finishes. Slow polls (2 seconds or
longer) and failed polls double the delay, up to eight times `sessions_poll_interval`; a fast successful poll restores
the configured interval.
Enable automatic publishing with `omp config set collab.autoStart control` if needed.
External sessions without Collab are detected using `omp session lease --json`; their status is `unknown`.
Enable `deck = true` to open matching local omp-deck Direct sessions from here. A Direct session that has not saved a
transcript yet cannot be discovered this way.

| Key | Action |
| --- | --- |
| `<CR>` | Focus a console, join a Collab host, open a Magi or deck Direct chat, or resume a saved session; on the header of a group, open or close it |
| `gx` | Open the selected Magi or deck Direct conversation in the default browser |
| `a` | Start a new console |
| `c` | Write a note on the session, shown under its row; an empty one removes it |
| `x` | Mark the session with `★`, or remove the mark |
| `r` | Refresh the list |
| `q` | Close the sidebar without stopping any console |

Use notes and marks for what the status cannot tell, such as an idle session that waits for something else. They belong
to the conversation: they stay when it moves between Running and History, after a reboot, and in every Neovim on this
machine. A conversation started with `/new` has none yet. Notes work on Magi chats too, but not on a session omp has
not saved yet. They are kept in `omp-term/notes/` under `stdpath("state")`, and omp never sees them.

Note lines use the `OmpSessionsNote` highlight group, which links to `DiagnosticWarn` unless you or your colorscheme
define it.

Saved history and ownership checks refresh independently. The next check starts 10 seconds after the previous one
finishes. Automatic refresh pauses when the sidebar is hidden or Neovim loses focus. Reopening shows cached results
immediately, and only overdue work resumes.
Live sessions appear only under Running; resuming history requires an omp version supporting `omp session lease`
so a running session is not accidentally resumed a second time. For an alternate session directory, set `sessions_dir`.
Press `r` to refresh history and poll Collab on demand without waiting for the interval or backoff. If a Collab poll
is already running, the refresh uses its result instead of starting another request.

### Magi Chats

With `curl` on PATH, set `magi = true` to add a separate **Magi Chats** section to `:OmpSessions`. It discovers an already
running [Magi web](https://github.com/yukimemi/magi) listener (v0.288.1 or later) advertised in the active `MAGI_HOME`.
It uses the advertised address and port and never starts Magi. If discovery finds multiple listeners, set `magi_url`
to choose one. An explicit `magi_url` must be a trusted HTTP(S) base URL and always overrides discovery, even if it
cannot connect. Magi web has no authentication; only use a server you trust. By default the section is disabled.

The list shows each chat's title, repository, and Magi status, in three groups: **Needs you** (a decision is needed, on
hold, or needs attention), **Active** (working, waiting, idle, or unknown), and **Done** (completed or closed). They are
folds like the repositories above, and only Done is closed at first. Select **Older Magi chats** to load another page;
its chats join the same groups.
Enter on a chat opens its searchable, read-only transcript. Enter in the transcript focuses the multiline prompt
in Insert mode. Press `<C-s>` to send to the same conversation you see in Magi web, or press Esc then Enter. Use `q` to hide a
buffer without losing its draft, or `:OmpMagiPrompt` and `:OmpMagiSend` when keymaps are disabled. A busy chat can queue
another message; if it has a paused queue, resume or clear it from Magi web before sending. If delivery is uncertain,
check the conversation before retrying: the draft is kept and never resent automatically.

Press `gx` on a Magi row or in its transcript to open that conversation in Magi Web. On a link in the transcript, `gx`
opens the link instead. Use `:OmpChatBrowser` without keymaps.

## Waiting sessions

`:OmpNext` jumps to the next session that shows `input required`, and cycles through them when run again. If there is
none, it goes to a session that finished its turn and that you have not looked at since. It focuses the session's
console, reattaches a detached session, or joins a session running elsewhere through Collab.

With `notify = true`, `vim.notify` tells you when a session starts waiting for input (`WARN`) or finishes its turn
(`INFO`). This covers every published session, not only the consoles of this editor, except the one under the cursor.
It polls `omp collab list` every `sessions_poll_interval` once the plugin is loaded, even while the sidebar is closed or
Neovim has no focus. A notification can come that much later, and a turn shorter than the interval can be missed.
Without `notify`, finished turns are only noticed while the sidebar is open or by `:OmpNext` itself.

Your `vim.notify` handler decides how long a notification stays. If it supports a per-call `timeout` option, as
irodori.nvim and nvim-notify do, `notify_timeout = { input = 15000, finished = 8000 }` sets it in milliseconds for these
two notifications only. A key you leave out keeps the handler's own default.

Both need sessions published through Collab: `omp config set collab.autoStart control`.

## Prompt buffer

Press `<CR>` in the console's Normal mode (or run `:OmpPrompt`) to write a prompt with all of Vim's editing.
If the prompt is already visible in the current tab, it gets focus without opening another split.
Closing the prompt keeps the draft.

| Key | Mode | Action |
| --- | --- | --- |
| `<CR>` | n | Send the prompt and press Enter in omp |
| `<C-s>` | i | Same, from Insert mode |
| `<C-v>` / `<M-v>` | n, i | Move the draft into omp's composer, then press omp's clipboard-paste key |
| `<C-c>` | n | Send omp's interrupt key (`interrupt_key`, default `Esc`) |
| `<M-g>` | n, i | Same as `:OmpGhost` |
| `q` | n | Close the prompt |

`<C-v>` puts the draft into omp's composer first, so an image chip lands after the text you typed before it. Multi-line
prompts are sent as a bracketed paste, so a newline does not submit early.

On Windows Terminal, `Ctrl+V` may be taken by the terminal before Neovim sees it. Use `<M-v>`.

`terminal_normal = "<Esc>"` works, but then omp never receives a bare `Esc` (interrupt, closing dialogs) from the console;
send it from the prompt with `<C-c>` instead. If you moved omp's interrupt off `Esc` (for example
`app.interrupt: ctrl+c` in `~/.omp/agent/keybindings.yml`), set `interrupt_key = "<C-c>"` to match. `"<Esc><Esc>"` keeps both, at the cost of a `timeoutlen` delay before a
single `Esc` reaches omp. `<C-[>` is the same byte as `<Esc>` in a terminal, so it cannot be mapped separately.

## Ghost text

omp's next-message prediction exists only on the terminal screen, so `:OmpGhost` reads it from the console buffer: the
bottom-most run of rows that start with omp's composer rail (`ghost_rail`, default `▎`, from `composer.shape = rail`).
Edit the result in the prompt, then send it. Nothing is accepted in omp. The composer must hold no draft of its own,
which is the normal case when you write in the prompt buffer.

If omp's layout differs (another `composer.shape`, a hint printed on the composer row), set `ghost_rail` to the glyph
that opens the row and add Lua patterns for hint rows to `ghost_ignore`.

## Persistent sessions

With `persistent = true`, omp does not run inside your editor. It runs in a hidden, headless Neovim that only owns
omp's terminal and relays its output to the console, an ordinary terminal buffer in your editor. Closing your editor
then leaves omp working, with the session, the unsent draft and any dialog intact.

| Command | Action |
| --- | --- |
| `:OmpDetach` | Close the console and keep omp running in the background |
| `:OmpReattach` | Pick a detached session and show it in a new console |

Persistent consoles never block `:qa`: leaving Neovim detaches them. omp stops when you exit it (`/exit`), or when its
process ends. Pure Lua, no external multiplexer; the background Neovim is started with `-u NONE`, so your config
does not load there.

Reattaching replays the output kept by the host, so the console has its scrollback, colors and all of Vim's motions,
search and yank, like any terminal buffer. The host keeps the last 4 MiB of output (and the terminal modes set before
it), which replays in well under a second. Only one editor can attach to the terminal at a time. Older hosts
without terminal replay support can still be joined through Collab from `:OmpSessions` or `:OmpReattach` if
they publish their session. This does not restart omp, but uses a Collab guest instead of the original terminal.

`:OmpHistory` opens a separate, read-only plain-text snapshot of the console's scrollback (Neovim's `scrollback`
option), handy to read or search it without moving the live console. Close it with `q` (when `keymaps` is enabled).

On Windows the host is started through PowerShell (`pwsh.exe`, else `powershell.exe`) in a hidden console, which can
take a few seconds. Reattaching is immediate. On Unix the host is started directly (not yet exercised on Linux or macOS).

On Windows, omp writes its whole transcript again whenever the console's size changes, for example when a sidebar
opens. The console keeps showing the previous screen until that is complete, which can take a few seconds in a long
session. Opening and closing the prompt does not change the size.

## Surviving a reboot

Persistent sessions outlive the editor, not the machine. Before restarting it, run `:OmpSave` to save the list of
running sessions: the consoles of this editor, hidden ones included, and every persistent session, attached or not.
Afterwards, run `:OmpRestore` to reopen them in their original directories.

- All sessions open in one window, which the `opener` creates; the others are hidden. Pick one with `:OmpSwitch` or
  `:OmpSessions`.
- `:OmpRestore` only opens the sessions. `:OmpRestore!` also makes omp continue the turn and the subagents each session
  was running when it stopped (requires an omp with `--restore`).
- Sessions that are still running are left alone, so running it twice is harmless. This check requires `omp session lease`.
- Each `:OmpSave` replaces the previous list, except when there is nothing to save. The list is kept after restoring.
- `:OmpSave` returns once the list is written, so you can quit right away. It can take a few seconds, because it checks
  with `omp collab list` which session each console runs. On Windows, a session that is not published through Collab can
  be mistaken for an omp that was started inside it.
- Unsent drafts are not saved. Sessions without a saved conversation and Collab guests are skipped.

## Attaching to a running session

`:OmpAttach` lists the sessions published by `omp collab list`. Publish every session automatically with:

```sh
omp config set collab.autoStart control
```

The join goes through the collab relay (`collab.relayUrl`, end-to-end encrypted). The joined session runs on its host:
you can prompt, interrupt and answer its dialogs, but a shell omp opened in the host's own terminal stays there. Start
omp with `:Omp` when you want that shell.

### omp-deck Direct chat

With `curl` on PATH and a deck build that supports local discovery, set `deck = true` to discover the deck on
the same machine. For a specific or remote deck, set `deck_url` to its trusted dashboard base URL instead.
Direct chat has the same write access as the browser. Pick its `external` row in `:OmpSessions` and press Enter.
An open chat in the current tab is focused; otherwise `opener` controls where it is shown. The browser and Neovim
use the same running conversation; neither attaches to the other's terminal or restarts omp. If the exact session
ID is not found, or the deck is unreachable, the plugin will not try to resume the transcript.

The Direct chat buffer wraps long lines and shows history and live replies with distinct colors for you and the
assistant. With Neovim syntax highlighting enabled, it also highlights inline Markdown. The bottom of the chat shows
live activity, such as sending, thinking, running tools, and replying. Press Enter to focus the multiline prompt in
Insert mode, then press `<C-s>` to send, or Esc then Enter. While omp is busy, text is queued as a follow-up.
Use `<C-c>` in the chat to interrupt, or `q` to close a view without stopping omp. Without keymaps, use
`:OmpDeckPrompt`, `:OmpDeckSend`, or `:OmpDeckAbort` in the corresponding buffer. Use the deck's browser chat
for images, model picking and interactive dialogs.

Press `gx` on its `external` row or in the Direct chat buffer to open the same conversation in the default browser,
or use `:OmpChatBrowser` without keymaps. On a link in the chat, `gx` opens the link instead. The page stays on that
conversation: once the Direct process switches to another one, it stops instead of following. If no unique Direct chat
matches, or the deck is too old to support such links, no browser opens.

## Configuration

```lua
require("omp_term").setup({
  exe = nil,                  -- omp executable
  opener = "botright vsplit", -- how the console window is created
  prompt_height = 6,
  submit_delay = 30,          -- ms between the pasted text and Enter
  bracketed_paste = true,
  checktime = true,           -- reload files omp edited when focus returns
  neovide_redraw = false,      -- try an extra screen redraw when a visible console updates in Neovide
  keymaps = true,             -- console and prompt buffer-local keymaps
  interrupt_key = "<Esc>",    -- what the prompt's <C-c> sends; match omp's app.interrupt
  terminal_normal = nil,      -- extra key to leave Terminal mode, e.g. "<Esc><Esc>"
  ghost_rail = "▎",           -- glyph that starts omp's composer rows; locates the ghost text
  ghost_ignore = { "to change thinking effort" }, -- Lua patterns for composer rows that are hints, not text
  repo_root = nil,            -- "~/src" or { "~/src", "~/work" }; scanned by :OmpRepo
  repo_depth = 4,             -- levels below repo_root searched for .git (4 fits ~/src/github.com/owner/repo)
  sessions_width = 40,        -- sidebar width
  sessions_dir = nil,         -- default: omp's active profile session directory
  sessions_limit = 100,       -- most recent saved sessions shown in the sidebar
  sessions_poll_interval = 10000, -- Collab polling interval in ms; positive integer (invalid values warn and use 10000)
  notify = false,             -- true notifies when a session waits for input or finishes (see Waiting sessions)
  notify_timeout = {},        -- ms to show them, e.g. { input = 15000, finished = 8000 }; unset: the notifier decides
  deck = false,               -- true discovers local omp-deck listeners for Direct chat
  deck_url = nil,             -- optional explicit URL, overriding local discovery
  magi = false,               -- true discovers Magi web chats in the active local MAGI_HOME
  magi_url = nil,             -- optional trusted explicit URL, overriding local discovery
  persistent = false,         -- run omp in a background Neovim so consoles can detach (see Persistent sessions)
})
```

If console lines sometimes look duplicated or stale in Neovide, try `neovide_redraw = true` before opening
the console. It batches console output, scroll, and focus events into an extra `:redraw!` at most once every
250 ms while an omp console is visible in the current tab, even when the prompt has focus. It does not
reload buffers, move focus, or restart omp, and has no effect outside Neovide. It cannot detect whether
Neovide actually rendered a frame incorrectly.

## Lua API

```lua
local omp = require("omp_term")
omp.open({ "--continue" })  -- same as :Omp --continue
omp.toggle()
omp.prompt()
omp.send({ 5, 20 }, "review this")
omp.ghost()                 -- copy the composer's ghost text into the prompt; returns it
omp.attach()
omp.detach()                -- close the console, keep omp running (persistent = true)
omp.reattach()              -- pick a detached session and show it again
omp.sessions()               -- toggle the session sidebar
omp.next()                  -- jump to the next session waiting for you
```

## License

MIT
