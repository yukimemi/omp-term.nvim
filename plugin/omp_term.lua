if vim.g.loaded_omp_term then
  return
end
vim.g.loaded_omp_term = true

if vim.fn.has("nvim-0.11") == 0 then
  vim.notify("omp-term.nvim requires Neovim 0.11 or newer", vim.log.levels.ERROR)
  return
end

require("omp_term.focus")

local flags_by_exe = {}

local function complete_flags(arglead)
  local exe = require("omp_term").exe()
  local flags = flags_by_exe[exe]
  if not flags then
    local ok, result = pcall(function()
      return vim.system({ exe, "--help" }, { text = true, timeout = 2000 }):wait()
    end)
    if not ok or result.code ~= 0 then
      return {}
    end

    flags = {}
    local in_flags = false
    for line in result.stdout:gmatch("[^\r\n]+") do
      if line == "FLAGS" then
        in_flags = true
      elseif in_flags then
        if not line:match("^%s") then
          break
        end
        local names = line:match("^%s+(-.-)%s%s+") or line:match("^%s+(-.*)$")
        if names then
          for flag in names:gmatch("%-%-?[%w][%w-]*") do
            flags[#flags + 1] = flag
          end
        end
      end
    end
    table.sort(flags)
    flags_by_exe[exe] = flags
  end

  return vim.tbl_filter(function(flag)
    return vim.startswith(flag, arglead)
  end, flags)
end

vim.api.nvim_create_user_command(
  "Omp",
  function(opts)
    require("omp_term").open(opts.fargs, opts.bang)
  end,
  { nargs = "*", bang = true, complete = complete_flags, desc = "Open omp (or focus it); ! always starts a new one" }
)

vim.api.nvim_create_user_command("OmpRepo", function(opts)
  require("omp_term").open_in_repo(opts.fargs)
end, { nargs = "*", complete = complete_flags, desc = "Pick a git repo under `repo_root` and start a new omp there" })

vim.api.nvim_create_user_command("OmpToggle", function()
  require("omp_term").toggle()
end, { desc = "Show or hide the omp console" })

vim.api.nvim_create_user_command("OmpPrompt", function()
  require("omp_term").prompt()
end, { desc = "Open the omp prompt" })

vim.api.nvim_create_user_command("OmpHistory", function()
  require("omp_term").history()
end, { desc = "Open a read-only plain-text snapshot of omp's terminal scrollback" })

vim.api.nvim_create_user_command("OmpSend", function(opts)
  local range = opts.range > 0 and { opts.line1, opts.line2 } or nil
  require("omp_term").send(range, opts.args)
end, { range = true, nargs = "*", desc = "Add an @file[:range] reference to the omp prompt" })

vim.api.nvim_create_user_command("OmpSwitch", function()
  require("omp_term").switch()
end, { desc = "Pick an omp console and focus it" })

vim.api.nvim_create_user_command("OmpSessions", function()
  require("omp_term").sessions()
end, { desc = "Toggle the omp session sidebar" })

vim.api.nvim_create_user_command("OmpNext", function()
  require("omp_term").next()
end, { desc = "Jump to the next omp session waiting for you" })

vim.api.nvim_create_user_command("OmpAttach", function()
  require("omp_term").attach()
end, { desc = "Join a running omp session published by `omp collab`" })

vim.api.nvim_create_user_command("OmpDetach", function()
  require("omp_term").detach()
end, { desc = "Close the omp console and keep omp running in the background (persistent = true)" })

vim.api.nvim_create_user_command("OmpReattach", function()
  require("omp_term").reattach()
end, { desc = "Show a detached omp session in a console" })

vim.api.nvim_create_user_command("OmpSave", function()
  require("omp_term").save()
end, { desc = "Save the list of running omp sessions, to reopen them after a reboot" })

vim.api.nvim_create_user_command("OmpRestore", function(opts)
  require("omp_term").restore(opts.bang)
end, { bang = true, desc = "Reopen the sessions saved by :OmpSave; ! also continues interrupted turns" })

vim.api.nvim_create_user_command("OmpGhost", function()
  require("omp_term").ghost()
end, { desc = "Copy omp's composer ghost text into the prompt" })
