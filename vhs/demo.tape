# omp-term.nvim demo: README GIF. Regenerate with `bash regen.sh`.
Output demo.gif
Set Shell "bash"
Set FontSize 16
Set FontFamily "PlemolJP Console NF"
Set Width 1100
Set Height 640
Set Padding 16
Set TypingSpeed 45ms
Set Theme "Catppuccin Mocha"

# ── sandbox: throwaway nvim config + project, nothing of the host is touched ──
Hide
Type "export NVIM_APPNAME=omp-term-demo"
Enter
Type "mkdir -p ~/.config/$NVIM_APPNAME ~/proj && cd ~/proj"
Enter
Type `printf '%s\n' 'vim.opt.rtp:prepend("/repo")' 'vim.o.termguicolors = true' 'vim.o.laststatus = 0' 'vim.o.shortmess = "aoOtTIcF"' 'vim.cmd.colorscheme("habamax")' > ~/.config/$NVIM_APPNAME/init.lua`
Enter
Type "mkdir -p ~/.omp/agent && echo 'setupVersion: 3' > ~/.omp/agent/config.yml"
Enter
Type `printf '%s\n' 'local function greet(name)' '  return "hello, " .. name' 'end' '' 'print(greet("omp"))' > hello.lua`
Enter
Type "clear"
Enter
Sleep 300ms
Show

# ── open the file, start omp beside it ──
Type "nvim hello.lua"
Enter
Sleep 1500ms
Type ":Omp --model openrouter/deepseek/deepseek-v4-flash"
Enter
Sleep 6s

# ── write the prompt in a real Neovim buffer ──
Ctrl+\
Ctrl+N
Sleep 300ms
Enter
Sleep 800ms
Type "Read @hello.lua"
Sleep 400ms
Enter
Type "and explain it in one short sentence."
Sleep 1s
Ctrl+S
Sleep 1s

# ── wait for the answer (frames hidden: real API latency) ──
Hide
Sleep 25s
Show
Sleep 3s
