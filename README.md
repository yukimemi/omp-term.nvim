# omp-term.nvim

Run [omp](https://omp.sh) in a Neovim terminal buffer and write your prompts in a real Neovim buffer. Pure Lua, no
daemon, no omp extension.

omp's own TUI runs unmodified inside the terminal, so everything it draws keeps working: `ask` choice dialogs, the
interactive shell it opens for you, clipboard image paste, `/` commands.

## Requirements

- Neovim 0.11+
- `omp` on `PATH` (on Windows `omp.exe` is preferred over the `omp.cmd` wrapper; set `exe` to override)

## Usage

| Command             | Effect                                                                                       |
| ------------------- | -------------------------------------------------------------------------------------------- |
| `:Omp [args]`       | Open omp in a split, or focus the existing one. `:Omp!` always starts a new one              |
| `:OmpToggle`        | Show or hide the console                                                                     |
| `:OmpPrompt`        | Open the prompt buffer under the console                                                     |
| `:[range]OmpSend`   | Add an `@file[:l1-l2]` reference to the prompt (unsaved buffers are snapshotted to a temp file) |
| `:OmpAttach`        | Pick a running omp session (`omp collab list`) and join it (`omp join`)                      |

Typing goes straight to omp while the cursor is in the console in Terminal mode. Use `<C-\><C-n>` to leave it.

### Prompt buffer

Press `<CR>` in the console's Normal mode (or run `:OmpPrompt`) to edit a prompt with all of Vim's editing.

| Key                  | Mode | Effect                                                                         |
| -------------------- | ---- | ------------------------------------------------------------------------------ |
| `<CR>`               | n    | Send the prompt and press Enter in omp                                         |
| `<C-s>`              | i    | Same, from Insert mode                                                         |
| `<C-v>` / `<M-v>`    | n, i | Move the draft into omp's composer, then press omp's clipboard-paste key       |
| `<C-c>`              | n    | Send `Esc` to omp (interrupt the agent)                                        |
| `q`                  | n    | Close the prompt                                                               |

`<C-v>` puts the draft into omp's composer first, so an image chip lands after the text you typed before it. Multi-line
prompts are sent as a bracketed paste so a newline does not submit early.

On Windows Terminal, `Ctrl+V` may be taken by the terminal before Neovim sees it. Use `<M-v>`.

### Attaching to a running session

`:OmpAttach` lists sessions published by `omp collab list`. Publish every session automatically with:

```sh
omp config set collab.autoStart control
```

The join goes through the collab relay (`collab.relayUrl`, end-to-end encrypted). The joined session runs on its host:
you can prompt, interrupt and answer its dialogs, but a shell omp opened in the host's own terminal stays there. Start
omp with `:Omp` when you want that shell.

## Configuration

`setup()` is optional.

```lua
require("omp_term").setup({
  exe = nil,                  -- omp executable
  opener = "botright vsplit", -- how the console window is created
  prompt_height = 6,
  submit_delay = 30,          -- ms between the pasted text and Enter
  bracketed_paste = true,
  checktime = true,           -- reload files omp edited when focus returns
  keymaps = true,
})
```

## License

MIT
