local api = vim.api
local omp = require("omp_term")
local test = require("mini.test")
local eq = test.expect.equality
local original = {
  config = omp.config,
  system = vim.system,
  notify = vim.notify,
  host = package.loaded["omp_term.host"],
  open = vim.ui.open,
}
local base = "https://magi.invalid/reverse-proxy"
local id = "task-20261220-010203-deadbeef"
local path = "/api/talks/" .. id
local requests, notices, root

local function lines(buf)
  return api.nvim_buf_get_lines(buf or 0, 0, -1, false)
end

local function has(buf, text)
  return table.concat(lines(buf), "\n"):find(text, 1, true) ~= nil
end

local function wait_for(predicate)
  if not vim.wait(4500, predicate, 10) then
    error("timed out; buffers: " .. vim.inspect(vim.tbl_map(function(win)
      return lines(api.nvim_win_get_buf(win))
    end, api.nvim_tabpage_list_wins(0))))
  end
end

local function request(expected)
  wait_for(function()
    return vim.iter(requests):any(function(req)
      return req.path == expected
    end)
  end)
  for i, req in ipairs(requests) do
    if req.path == expected then
      return table.remove(requests, i)
    end
  end
end

local function respond(req, status, payload)
  if status then
    req.callback({ code = 0, stdout = (payload and vim.json.encode(payload) or "") .. "\n" .. status })
  else
    req.callback({ code = 28, stderr = "Operation timed out" })
  end
end

local function key(keys)
  api.nvim_feedkeys(api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

local function select_row(pattern)
  for i, line in ipairs(lines()) do
    if line:find(pattern, 1, true) then
      api.nvim_win_set_cursor(0, { i, 0 })
      key("<CR>")
      return
    end
  end
  error("missing row " .. pattern)
end

local function page()
  return {
    rows = {
      {
        id = id,
        title = { text = "Web conversation" },
        repo = [[C:\work\project]],
        chat_status = { kind = "needs_owner", reason = "Merge approval" },
      },
    },
    next = "0123456789:17",
  }
end

local function core(thinking, pending, status)
  return {
    id = id,
    status = status or "open",
    thinking = thinking,
    pending = pending or "",
    operator_name = "Operator",
    persona_name = "Reviewer",
    turns = {
      { who = "operator", body = "Legacy opener" },
      {
        who = "operator",
        body = "not the displayed message",
        messages = { { sender = "external", body = "External context" } },
      },
      { who = "agent", body = "Recorded reply" },
      {
        who = "agent",
        messages = {
          {
            sender = "magi",
            body = "raw internal notice",
            display = { facts = "Task completed cleanly.", output = "Verification log:\r\nAll checks passed." },
            reply = { sender = "external", who = "operator", excerpt = "External\r\ncontext" },
            attachments = { { name = "report.txt" } },
          },
        },
      },
    },
  }
end

local function sidebar()
  omp.sessions()
  return api.nvim_get_current_buf()
end

local function open_chat()
  omp.setup({ magi = true, magi_url = base })
  local side = sidebar()
  respond(request("/api/talks/page"), 200, page())
  wait_for(function()
    return has(side, "Web conversation")
  end)
  select_row("Web conversation")
  return api.nvim_get_current_buf(), side
end

local T = test.new_set({
  hooks = {
    pre_case = function()
      vim.cmd("silent! tabonly | silent! only | enew!")
      requests, notices = {}, {}
      package.loaded["omp_term.host"] = {
        list = function()
          return {}
        end,
      }
      root = vim.fn.tempname()
      vim.fn.mkdir(root, "p")
      omp.config = vim.deepcopy(original.config)
      omp.setup({ exe = "test-omp", opener = "enew", sessions_dir = root })
      vim.notify = function(message)
        notices[#notices + 1] = message
      end
      vim.system = function(args, opts, callback)
        if args[1] == "test-omp" then
          assert(args[2] == "collab" and args[3] == "list", "Magi must not launch or resume omp")
          callback({ code = 0, stdout = '{"hosts":[]}' })
        else
          local url = args[#args]
          assert(args[#args - 1] == "--url" and vim.startswith(url, base .. "/"), vim.inspect(args))
          requests[#requests + 1] = { path = url:sub(#base + 1), body = opts.stdin, callback = callback }
        end
      end
      vim.api.nvim_exec_autocmds("FocusGained", {})
    end,
    post_case = function()
      for _, req in ipairs(requests) do
        respond(req)
      end
      vim.cmd("silent! only | enew!")
      for _, buf in ipairs(api.nvim_list_bufs()) do
        if vim.bo[buf].filetype:match("^omp%-magi") then
          api.nvim_buf_delete(buf, { force = true })
        end
      end
      omp.config, vim.system, vim.notify = original.config, original.system, original.notify
      vim.ui.open = original.open
      package.loaded["omp_term.host"] = original.host
      vim.fn.delete(root, "rf")
    end,
  },
})

T["disabled sidebar does not load Magi code or make Magi requests"] = function()
  local loaded = package.loaded["omp_term.magi_client"]
  local side = sidebar()
  wait_for(function()
    return has(side, "History") and has(side, "(none)")
  end)
  eq(has(side, "Magi Chats"), false)
  eq(package.loaded["omp_term.magi_client"], loaded)
  eq(requests, {})
end

T["lists Magi status and loads older chats with the advertised cursor"] = function()
  omp.setup({ magi_url = base })
  local side = sidebar()
  local first = request("/api/talks/page")
  key("r")
  eq(requests, {})
  respond(first, 200, page())
  wait_for(function()
    return has(side, "project · Decision needed · Merge approval")
  end)
  select_row("Older Magi chats")
  respond(request("/api/talks/page?before=" .. vim.uri_encode("0123456789:17", "rfc3986")), 200, {
    rows = {
      {
        id = "old-chat",
        title = { text = "Earlier chat" },
        repo = "/archive/project",
        chat_status = { kind = "closed" },
      },
    },
  })
  wait_for(function()
    return has(side, "Earlier chat")
  end)
  eq(has(side, "project · Closed"), true)
  eq(has(side, "Older Magi chats"), false)
end

T["groups Magi chats by status, folding only the finished ones"] = function()
  omp.setup({ magi_url = base })
  local side = sidebar()
  local data = { rows = {} }
  for i, kind in ipairs({
    "closed",
    "working",
    "needs_owner",
    "completed",
    "new_status",
    "idle",
    "on_hold",
    "waiting",
    "needs_attention",
  }) do
    data.rows[i] = { id = kind, title = { text = kind }, repo = "/work/project", chat_status = { kind = kind } }
  end
  respond(request("/api/talks/page"), 200, data)
  wait_for(function()
    return has(side, "Done (2)") and lines(side)[#lines(side)] == "  (none)"
  end)

  local function line_of(text)
    for i, line in ipairs(lines(side)) do
      if line == text then
        return i
      end
    end
    error("missing line " .. text)
  end
  local function closed(text)
    return vim.fn.foldclosed(line_of(text)) ~= -1
  end
  local order = vim.tbl_filter(function(line)
    return line:find("^◇") or line:find("^%S.* %(%d%)$")
  end, lines(side))
  eq(order, {
    "Needs you (3)",
    "◇ needs_owner",
    "◇ on_hold",
    "◇ needs_attention",
    "Active (4)",
    "◇ working",
    "◇ new_status",
    "◇ idle",
    "◇ waiting",
    "Done (2)",
    "◇ closed",
    "◇ completed",
  })
  eq({ closed("Needs you (3)"), closed("Active (4)"), closed("Done (2)") }, { false, false, true })

  -- A chat that finishes joins the folded group; opened and closed groups stay as they were left.
  select_row("Needs you (3)")
  eq(closed("◇ on_hold"), true)
  data.rows[2].chat_status.kind = "completed"
  key("r")
  respond(request("/api/talks/page"), 200, data)
  wait_for(function()
    return has(side, "Done (3)")
  end)
  eq({ closed("◇ on_hold"), closed("◇ idle"), closed("◇ working") }, { true, false, true })
  select_row("Done (3)")
  eq(closed("◇ working"), false)
  eq(api.nvim_get_current_buf(), side)
end

T["opens the selected Magi conversation in the browser from the sidebar and transcript"] = function()
  omp.setup({ magi_url = base .. "/" })
  local opened = {}
  vim.ui.open = function(url)
    opened[#opened + 1] = url
  end
  local side = sidebar()
  local data = page()
  data.rows[1].id = "talk #/日本"
  respond(request("/api/talks/page"), 200, data)
  wait_for(function()
    return has(side, "Web conversation")
  end)
  for i, line in ipairs(lines()) do
    if line:find("Web conversation", 1, true) then
      api.nvim_win_set_cursor(0, { i, 0 })
      break
    end
  end
  local encoded = "talk%20%23%2f%e6%97%a5%e6%9c%ac"
  local url = base .. "/#/chat/" .. encoded
  key("gx")
  eq(opened, { url })
  eq(api.nvim_get_current_buf(), side)
  key("<CR>")
  eq(vim.bo.filetype, "omp-magi")
  local talk = core(false)
  talk.id = data.rows[1].id
  respond(request("/api/talks/" .. encoded .. "/core"), 200, talk)
  vim.cmd.OmpChatBrowser()
  eq(opened, { url, url })
end

T["updates the highlighted Magi status even when the row text stays the same"] = function()
  omp.setup({ magi_url = base })
  local side = sidebar()
  local data = page()
  local row = data.rows[1]
  row.chat_status.reason = "On hold"
  respond(request("/api/talks/page"), 200, data)
  wait_for(function()
    return has(side, "project · Decision needed · On hold")
  end)
  local function highlighted(group)
    local ns = api.nvim_get_namespaces().omp_term_sessions
    for _, mark in ipairs(api.nvim_buf_get_extmarks(side, ns, 0, -1, { details = true })) do
      local detail = mark[4]
      if detail.hl_group == group then
        return lines(side)[mark[2] + 1]:sub(mark[3] + 1, detail.end_col)
      end
    end
  end
  eq(highlighted("DiagnosticWarn"), "Decision needed")
  -- History shows a placeholder while it is scanned.
  wait_for(function()
    return lines(side)[#lines(side)] == "  (none)"
  end)
  local before = lines(side)
  row.repo = "project · Decision needed"
  row.chat_status = { kind = "on_hold" }
  key("r")
  respond(request("/api/talks/page"), 200, data)
  wait_for(function()
    return highlighted("DiagnosticHint") == "On hold"
  end)
  eq(highlighted("DiagnosticWarn"), nil)
  wait_for(function()
    return vim.deep_equal(lines(side), before)
  end)
end

T["falls back to the unpaginated talk list only when the head endpoint returns 404"] = function()
  omp.setup({ magi_url = base })
  local side = sidebar()
  respond(request("/api/talks/page"), 200, page())
  wait_for(function()
    return has(side, "Older Magi chats")
  end)
  select_row("Older Magi chats")
  respond(request("/api/talks/page?before=" .. vim.uri_encode("0123456789:17", "rfc3986")), 404)
  wait_for(function()
    return has(side, "HTTP 404")
  end)
  eq(requests, {})

  key("r")
  respond(request("/api/talks/page"), 404)
  respond(request("/api/talks"), 200, {
    {
      id = "legacy-chat",
      turns = { { who = "operator", body = "Legacy list title\nSecond line" } },
      repo = "/legacy/project",
      chat_status = { kind = "waiting" },
    },
  })
  wait_for(function()
    return has(side, "Legacy list title")
  end)
  eq(has(side, "project · Waiting"), true)
  eq(has(side, "Older Magi chats"), false)
  eq(has(side, "Web conversation"), false)
  eq(has(side, "HTTP 404"), false)
end

T["opens the full chat ID, renders live and persisted messages, and sends the multiline draft once"] = function()
  local chat = open_chat()
  eq(vim.bo[chat].modifiable, false)
  respond(request(path .. "/core"), 200, core(true, "Already queued"))
  respond(request(path .. "/live"), 200, { text = "Streaming reply", busy = true })
  wait_for(function()
    return has(chat, "Streaming reply") and has(chat, "Already queued")
  end)
  eq(has(chat, "Legacy opener"), true)
  eq(has(chat, "External context"), true)
  eq(has(chat, "not the displayed message"), false)
  eq(has(chat, "Recorded reply"), true)
  eq(has(chat, "## Magi\n\n> Reply to External: External context"), true)
  eq(has(chat, "Task completed cleanly.\n\nVerification log:\nAll checks passed."), true)
  eq(has(chat, "[Attachment: report.txt]"), true)
  eq(has(chat, "raw internal notice"), false)
  key("<CR>")
  local draft = api.nvim_get_current_buf()
  eq(vim.bo[draft].filetype, "omp-magi-prompt")
  api.nvim_buf_set_lines(draft, 0, -1, false, { "First line", "Second line" })
  key("<CR>")
  local post = request(path .. "/say")
  eq(vim.json.decode(post.body), { text = "First line\nSecond line" })
  api.nvim_buf_set_lines(draft, 0, -1, false, { "Changed during submission" })
  respond(post, 202, core(true, "First line\nSecond line"))
  local read = request(path .. "/core")
  eq(lines(draft), { "Changed during submission" })
  respond(read, 200, core(true, "First line\nSecond line"))
  respond(request(path .. "/live"), 204)
  wait_for(function()
    return not has(chat, "Streaming reply")
  end)
  eq(has(chat, "First line\nSecond line"), true)
  eq(has(chat, "busy"), true)
  key("q")
  key("<CR>")
  eq(api.nvim_get_current_buf(), draft)
  eq(lines(draft), { "Changed during submission" })
end

-- A console whose program never exits by itself: its exit would close the prompt too.
local function running_console()
  return assert(require("omp_term.console").open({ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE" }, root))
end

local function prompts()
  return vim.tbl_filter(function(win)
    return vim.b[api.nvim_win_get_buf(win)].omp_prompt_for ~= nil
  end, api.nvim_tabpage_list_wins(0))
end

T["switching from one chat to another leaves only the new chat's prompt"] = function()
  local chat = open_chat()
  local scope = require("omp_term.magi_client").scope(omp.config)
  local win = api.nvim_get_current_win()
  key("<CR>")
  vim.cmd("stopinsert")
  local draft = api.nvim_get_current_buf()
  api.nvim_buf_set_lines(draft, 0, -1, false, { "Unsent" })
  require("omp_term.magi_chat").open(scope, { id = "task-other", title = "Other chat" })
  local other = api.nvim_get_current_buf()
  eq(other ~= chat, true)
  eq(api.nvim_get_current_win(), win)
  wait_for(function()
    return #prompts() == 0
  end)
  key("<CR>")
  eq(#prompts(), 1)
  eq(vim.b.omp_prompt_for, other)
  eq(lines(draft), { "Unsent" })
end

T["opening a chat over a console leaves only the chat's prompt"] = function()
  local c = running_console()
  omp.prompt()
  vim.cmd("stopinsert | wincmd p")
  eq(#prompts(), 1)
  local chat = open_chat()
  wait_for(function()
    return #prompts() == 0
  end)
  eq(vim.fn.jobwait({ c.job }, 0), { -1 })
  key("<CR>")
  eq(#prompts(), 1)
  eq(vim.b.omp_prompt_for, chat)
  vim.fn.jobstop(c.job)
  vim.fn.jobwait({ c.job }, 2000)
end

T["a chat opens from a sidebar that was opened in the console's prompt"] = function()
  local c = running_console()
  local win = api.nvim_get_current_win()
  omp.prompt()
  vim.cmd("stopinsert")
  eq(vim.wo.winfixbuf, true)
  local chat = open_chat()
  eq(vim.bo[chat].filetype, "omp-magi")
  eq(api.nvim_get_current_win(), win)
  vim.fn.jobstop(c.job)
  vim.fn.jobwait({ c.job }, 2000)
end

T["a relative opener that returns to a console's prompt opens the chat in the console's window"] = function()
  local c = running_console()
  local win = api.nvim_get_current_win()
  omp.prompt()
  vim.cmd("stopinsert")
  omp.setup({ magi = true, magi_url = base, opener = "wincmd p" })
  local entered
  local id = api.nvim_create_autocmd("WinEnter", {
    callback = function()
      entered = api.nvim_get_current_win()
    end,
  })
  -- Straight from the prompt, whose previous window is the console.
  require("omp_term.magi_chat").open(require("omp_term.magi_client").scope(omp.config), {
    id = "task-other",
    title = "Other chat",
  })
  api.nvim_del_autocmd(id)
  eq(vim.bo.filetype, "omp-magi")
  eq(api.nvim_get_current_win(), win)
  eq(entered, win)
  vim.fn.jobstop(c.job)
  vim.fn.jobwait({ c.job }, 2000)
end

T["a compound relative opener from a console's prompt opens the chat in the console's window"] = function()
  local c = running_console()
  local win = api.nvim_get_current_win()
  omp.prompt()
  vim.cmd("stopinsert")
  omp.setup({ magi = true, magi_url = base, opener = "wincmd p | enew" })
  require("omp_term.magi_chat").open(require("omp_term.magi_client").scope(omp.config), {
    id = "task-other",
    title = "Other chat",
  })
  eq(vim.bo.filetype, "omp-magi")
  eq(api.nvim_get_current_win(), win)
  vim.fn.jobstop(c.job)
  vim.fn.jobwait({ c.job }, 2000)
end

T["a compound relative opener from a sidebar opened in a console's prompt still opens the chat"] = function()
  local c = running_console()
  omp.prompt()
  vim.cmd("stopinsert")
  omp.config.opener = "wincmd p | enew"
  local chat = open_chat()
  eq(vim.bo[chat].filetype, "omp-magi")
  eq(vim.b.omp_prompt_for, nil)
  vim.fn.jobstop(c.job)
  vim.fn.jobwait({ c.job }, 2000)
end

T["an opener that opens a tab from a console's prompt enters it once"] = function()
  local c = running_console()
  omp.prompt()
  vim.cmd("stopinsert")
  local tab = api.nvim_get_current_tabpage()
  omp.config.opener = "tabnew"
  local entered = 0
  local id = api.nvim_create_autocmd("TabEnter", {
    callback = function()
      entered = entered + 1
    end,
  })
  local chat = open_chat()
  api.nvim_del_autocmd(id)
  eq(vim.bo[chat].filetype, "omp-magi")
  eq(api.nvim_get_current_tabpage() ~= tab, true)
  eq(entered, 1)
  vim.cmd("tabonly")
  vim.fn.jobstop(c.job)
  vim.fn.jobwait({ c.job }, 2000)
end

T["removing the other windows keeps the tab of the last Magi prompt"] = function()
  open_chat()
  key("<CR>")
  vim.cmd("stopinsert")
  local prompt = api.nvim_get_current_win()
  vim.cmd("tabnew")
  local other = api.nvim_get_current_tabpage()
  vim.cmd("tabprevious")
  local tab = api.nvim_get_current_tabpage()
  vim.cmd("only")
  wait_for(function()
    return vim.bo[api.nvim_win_get_buf(prompt)].filetype == ""
  end)
  eq(api.nvim_win_is_valid(prompt), true)
  eq(api.nvim_get_current_tabpage(), tab)
  eq(api.nvim_tabpage_is_valid(other), true)
end

T["a chat takes over a locked prompt left without its console"] = function()
  local c = running_console()
  local win = api.nvim_get_current_win()
  omp.prompt()
  vim.cmd("stopinsert")
  vim.cmd("noautocmd call nvim_win_close(" .. win .. ", v:true)")
  eq(vim.wo.winfixbuf, true)
  -- A persistent console keeps such a window to hold the terminal's height.
  local hidden = api.nvim_open_win(c.buf, false, {
    relative = "editor",
    row = 0,
    col = 0,
    width = 10,
    height = 5,
    hide = true,
    focusable = false,
    noautocmd = true,
  })
  local chat = open_chat()
  eq(vim.bo[chat].filetype, "omp-magi")
  eq(api.nvim_get_current_win() ~= hidden, true)
  eq(vim.wo.winfixbuf, false)
  api.nvim_win_close(hidden, true)
  vim.fn.jobstop(c.job)
  vim.fn.jobwait({ c.job }, 2000)
end

T["keeps an uncertain draft through reconnect without replay and handles paused and closed chats"] = function()
  local chat = open_chat()
  respond(request(path .. "/core"), 200, core(false))
  wait_for(function()
    return has(chat, "Recorded reply")
  end)
  key("<CR>")
  local draft = api.nvim_get_current_buf()
  key("iRetain this<C-s><Esc>")
  local post = request(path .. "/say")
  eq(vim.json.decode(post.body), { text = "Retain this" })
  respond(post)
  local read = request(path .. "/core")
  respond(read, 200, core(false, "Paused message"))
  wait_for(function()
    return has(chat, "Paused message")
  end)
  eq(has(chat, "delivery not confirmed"), true)
  assert(notices[#notices]:find("delivery not confirmed", 1, true))
  key("<CR>")
  eq(lines(draft), { "Retain this" })
  eq(
    vim.iter(requests):any(function(req)
      return req.path == path .. "/say"
    end),
    false
  )
  local closed_read = request(path .. "/core")
  respond(closed_read, 200, core(false, nil, "closed"))
  wait_for(function()
    return has(chat, "closed")
  end)
  key("<CR>")
  eq(lines(draft), { "Retain this" })
  eq(
    vim.iter(requests):any(function(req)
      return req.path == path .. "/say"
    end),
    false
  )
end

return T
