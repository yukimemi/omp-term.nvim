local api, uv = vim.api, vim.uv
local omp = require("omp_term")
local test = require("mini.test")
local eq = test.expect.equality
local original =
  { config = omp.config, system = vim.system, notify = vim.notify, home = uv.os_homedir, open = vim.ui.open }
local winminwidth, winwidth = vim.o.winminwidth, vim.o.winwidth
local hidden, state_home = vim.o.hidden, vim.env.XDG_STATE_HOME
local pinned_page = true
local session = { id = "omp-session", name = "Direct conversation" }
local selections =
  { { id = "direct-other", sessionId = "omp-session-other" }, { id = "direct-target", sessionId = session.id } }
local server, clients, frames, commands, notices, root, url, requests, switched, reject_prompt, hold_prompt
local replay_from, messages

local function add(frame)
  frames[#frames + 1] = frame
end

local function http(method, path, body)
  requests[#requests + 1] = { method, path }
  if method == "GET" and path == "/api/direct" then
    return 200, vim.json.encode({ version = 1, pinnedPage = pinned_page, sessions = selections })
  end
  if switched or not path:find("sessionId=" .. session.id, 1, true) then
    return 404, "no such conversation"
  end
  if method == "GET" and path:find("/api/direct/direct-target/events?", 1, true) == 1 then
    local after = tonumber(path:match("after=(%d+)"))
    local reset = after < replay_from - 1
    local next_frames = {}
    for i = math.max(after + 1, replay_from), #frames do
      next_frames[#next_frames + 1] = frames[i]
    end
    return 200, vim.json.encode({ cursor = #frames, frames = next_frames, reset = reset, alive = true, ready = true })
  end
  if method == "POST" and path:find("/api/direct/direct-target/command?", 1, true) == 1 then
    local command = vim.json.decode(body)
    commands[#commands + 1] = command
    local response = { type = "response", id = command.id, success = true }
    if command.type == "get_messages" then
      response.data = { messages = messages }
    elseif command.type == "prompt" then
      if hold_prompt then
        return 202, ""
      elseif reject_prompt then
        response.success, response.error = false, "Prompt rejected"
      end
    end
    add(response)
    return 202, ""
  end
  return 404, "unexpected path"
end

local function listen(handler)
  local listener = uv.new_tcp()
  assert(listener:bind("127.0.0.1", 0))
  local address = assert(listener:getsockname())
  assert(listener:listen(16, function(err)
    assert(not err, err)
    local client = uv.new_tcp()
    assert(listener:accept(client))
    clients[client] = true
    local received = ""
    client:read_start(function(read_err, chunk)
      assert(not read_err, read_err)
      if not chunk then
        return
      end
      received = received .. chunk
      local header, body = received:match("^(.-)\r\n\r\n(.*)$")
      if not header or #body < (tonumber(header:lower():match("content%-length: (%d+)")) or 0) then
        return
      end
      client:read_stop()
      vim.schedule(function()
        local method, path = assert(header:match("^(%u+) (%S+)"))
        local code, payload = handler(method, path, body)
        client:write(
          ("HTTP/1.1 %d OK\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"):format(code, #payload, payload),
          function()
            clients[client] = nil
            client:close()
          end
        )
      end)
    end)
  end))
  return "http://127.0.0.1:" .. address.port, listener
end

local function wait_for(predicate)
  if not vim.wait(4000, predicate, 10) then
    error("timed out; " .. vim.inspect({
      notice = notices[#notices],
      requests = requests,
      cursor = api.nvim_win_get_cursor(0),
      visible = api.nvim_buf_get_lines(0, 0, -1, false),
    }), 2)
  end
end

local function text(buf)
  return table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

local function activity(buf)
  for _, mark in ipairs(api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })) do
    local virtual = mark[4].virt_text
    if virtual then
      eq(mark[2] + 1, api.nvim_buf_line_count(buf))
      return vim.trim(virtual[1][1])
    end
  end
end

local function key(keys)
  api.nvim_feedkeys(api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

local function select_direct_row()
  -- The sidebar still lists the previous case's session, under the same name, until it scans this root. Selecting that
  -- row loses the cursor when the scan replaces it.
  local repo = vim.fs.basename(root) .. " (1)"
  key("r")
  wait_for(function()
    local lines = api.nvim_buf_get_lines(0, 0, -1, false)
    for line, value in ipairs(lines) do
      if value == "● " .. session.name and lines[line - 1] == repo then
        api.nvim_win_set_cursor(0, { line, 0 })
        vim.cmd("normal! zv")
        return true
      end
    end
  end)
  return api.nvim_get_current_win()
end

local function sidebar()
  vim.cmd.OmpSessions()
  return select_direct_row()
end

local T = test.new_set({
  hooks = {
    pre_case = function()
      clients, frames, commands, notices, requests = {}, {}, {}, {}, {}
      switched, reject_prompt, hold_prompt = false, false, false
      replay_from = 1
      messages = {
        { role = "user", content = "Earlier question", timestamp = 0 },
        { role = "assistant", content = "Earlier answer: `code`\n## You", timestamp = 1 },
      }
      while #selections > 2 do
        table.remove(selections)
      end
      url, server = listen(http)
      root = vim.fn.tempname()
      vim.fn.mkdir(root, "p")
      vim.env.XDG_STATE_HOME = root
      local listeners = vim.fs.joinpath(root, ".omp-deck", "listeners")
      vim.fn.mkdir(listeners, "p")
      vim.fn.writefile({ url }, vim.fs.joinpath(listeners, vim.fn.getpid() .. "-test.url"))
      uv.os_homedir = function()
        return root
      end
      local header = vim.json.encode({ id = session.id, cwd = root, type = "session", title = session.name })
      vim.fn.writefile({ header, '{"type":"message"}' }, vim.fs.joinpath(root, "date_" .. session.id .. ".jsonl"))
      omp.config = vim.deepcopy(original.config)
      omp.setup({ exe = "test-omp", opener = "enew", sessions_dir = root })
      vim.system = function(args, opts, callback)
        if args[1] ~= "test-omp" then
          return original.system(args, opts, callback)
        end
        if args[2] == "collab" then
          callback({ code = 0, stdout = '{"hosts":[]}' })
        elseif args[2] == "session" and args[3] == "lease" then
          callback({ code = 0, stdout = vim.json.encode({ held = { session.id }, unknown = {} }) })
        else
          error("unexpected omp launch: " .. vim.inspect(args))
        end
      end
      vim.notify = function(message)
        notices[#notices + 1] = message
      end
      vim.g.loaded_omp_term = nil
      vim.cmd("runtime plugin/omp_term.lua")
    end,
    post_case = function()
      vim.o.winminwidth = winminwidth
      vim.o.winwidth = winwidth
      vim.o.hidden = hidden
      vim.env.XDG_STATE_HOME = state_home
      vim.cmd("silent! tabonly! | silent! only! | enew!")
      for _, buf in ipairs(api.nvim_list_bufs()) do
        if api.nvim_buf_is_valid(buf) and vim.bo[buf].filetype:match("^omp%-deck") then
          api.nvim_buf_delete(buf, { force = true })
        end
      end
      if not server:is_closing() then
        server:close()
      end
      for client in pairs(clients) do
        if not client:is_closing() then
          client:close()
        end
      end
      omp.config, vim.system, vim.notify = original.config, original.system, original.notify
      vim.ui.open = original.open
      uv.os_homedir = original.home
      vim.fn.delete(root, "rf")
    end,
  },
})

T["opens the exact live Direct conversation, keeps a rejected draft, and displays live replies"] = function()
  vim.cmd("syntax enable")
  omp.setup({ deck = true })
  local side = sidebar()
  key("<CR>")
  wait_for(function()
    return vim.bo.filetype == "omp-deck" and text(0):find("Earlier answer", 1, true)
  end)
  local chat = api.nvim_get_current_buf()
  local function headings()
    local result = {}
    for _, mark in ipairs(api.nvim_buf_get_extmarks(chat, -1, 0, -1, { details = true })) do
      local group = mark[4].hl_group
      if group == "DiagnosticOk" or group == "DiagnosticInfo" then
        local line = api.nvim_buf_get_lines(chat, mark[2], mark[2] + 1, false)[1]
        result[#result + 1] = { line, group }
      end
    end
    return result
  end
  local expected = { { "## You", "DiagnosticOk" }, { "## Assistant", "DiagnosticInfo" } }
  eq(headings(), expected)
  local code = vim.fn.synID(9, #"Earlier answer: " + 2, 1)
  eq(vim.fn.synIDattr(vim.fn.synIDtrans(code), "name"), "String")
  key("<CR>")
  eq(vim.bo.filetype, "omp-deck-prompt")
  local draft = api.nvim_get_current_buf()
  api.nvim_buf_set_lines(draft, 0, -1, false, { "日本語", "Second line" })
  reject_prompt = true
  key("<CR>")
  wait_for(function()
    return (notices[#notices] or ""):find("Prompt rejected", 1, true)
  end)
  eq(text(draft), "日本語\nSecond line")
  eq(activity(chat), nil)
  reject_prompt = false
  key("<C-s>")
  wait_for(function()
    return text(draft) == ""
  end)
  eq(commands[#commands].message, "日本語\nSecond line")
  add({ type = "agent_start" })
  add({
    type = "message_update",
    message = { role = "assistant" },
    assistantMessageEvent = { type = "text_delta", delta = "Live" },
  })
  wait_for(function()
    return text(chat):find("Live", 1, true)
  end)
  expected[#expected + 1] = { "## Assistant", "DiagnosticInfo" }
  eq(headings(), expected)
  add({ type = "message_end", message = { role = "assistant", timestamp = 2, content = "Live answer" } })
  wait_for(function()
    return text(chat):find("Live answer", 1, true)
  end)
  eq(select(2, text(chat):gsub("Live", "")), 1)
  eq(headings(), expected)
  key("q")
  api.nvim_set_current_win(side)
  key("<CR>")
  wait_for(function()
    return api.nvim_get_current_buf() == chat
  end)
  switched = true
  wait_for(function()
    return text(chat):find("deck changed conversations", 1, true)
  end)
  eq(activity(chat), nil)
end

T["shows send and agent progress at the bottom and wraps long replies"] = function()
  omp.setup({ deck = true, opener = "enew | setlocal nowrap nolinebreak" })
  local side = sidebar()
  key("<CR>")
  wait_for(function()
    return vim.bo.filetype == "omp-deck" and text(0):find("Earlier answer", 1, true)
  end)
  local chat = api.nvim_get_current_buf()
  local chat_win = api.nvim_get_current_win()
  eq(vim.wo[chat_win].wrap, true)
  eq(vim.wo[side].wrap, false)
  key("<CR>")
  local draft = api.nvim_get_current_buf()
  api.nvim_buf_set_lines(draft, 0, -1, false, { "How is it going?" })
  hold_prompt = true
  key("<C-s>")
  eq(activity(chat), "Sending…")
  wait_for(function()
    return commands[#commands].type == "prompt"
  end)
  local first_prompt = commands[#commands].id
  add({ type = "session_settled" })
  add({ type = "response", id = first_prompt, success = true })
  local function expect_activity(expected)
    wait_for(function()
      return activity(chat) == expected
    end)
  end
  expect_activity("Waiting for the agent…")
  eq(text(draft), "")
  add({ type = "agent_start" })
  expect_activity("Working…")
  add({
    type = "message_update",
    message = { role = "assistant" },
    assistantMessageEvent = { type = "thinking_delta", delta = "not part of the transcript" },
  })
  expect_activity("Thinking…")
  eq(text(chat):find("not part of the transcript", 1, true), nil)
  add({ type = "extension_ui_request", method = "setStatus", statusText = "FYI" })
  add({ type = "tool_execution_start", toolCallId = "one", toolName = "read" })
  expect_activity("Running read…")
  add({ type = "tool_execution_end", toolCallId = "one" })
  local reply = ("A long reply "):rep(api.nvim_win_get_width(chat_win))
  add({
    type = "message_update",
    message = { role = "assistant" },
    assistantMessageEvent = { type = "text_delta", delta = reply },
  })
  expect_activity("Replying…")
  local row = api.nvim_buf_line_count(chat) - 2
  eq(api.nvim_win_text_height(chat_win, { start_row = row, end_row = row }).all > 1, true)
  api.nvim_buf_set_lines(draft, 0, -1, false, { "Follow-up" })
  key("<C-s>")
  wait_for(function()
    return commands[#commands].id ~= first_prompt
  end)
  local follow_up = commands[#commands].id
  add({ type = "response", id = follow_up, success = true })
  add({ type = "message_end", message = { role = "assistant", content = reply, timestamp = 3 } })
  add({ type = "agent_end" })
  add({ type = "prompt_result", id = first_prompt, status = "success", sessionSettled = true })
  expect_activity("Waiting for the agent…")
  add({ type = "agent_start" })
  add({ type = "agent_end", isTerminal = false, yielded = true, awaitingAsyncWork = true })
  expect_activity("Waiting for background work…")
  add({ type = "prompt_result", id = follow_up, status = "success", sessionSettled = true })
  expect_activity(nil)
  eq(api.nvim_buf_get_lines(chat, row, row + 1, false), { reply })
end

local function check_prompt_across_replay_gap(late_status)
  omp.setup({ deck = true })
  local side = sidebar()
  key("<CR>")
  wait_for(function()
    return vim.bo.filetype == "omp-deck" and text(0):find("Earlier answer", 1, true)
  end)
  local chat_win, chat = api.nvim_get_current_win(), api.nvim_get_current_buf()
  key("<CR>")
  api.nvim_buf_set_lines(0, 0, -1, false, { "Finish while hidden" })
  key("<C-s>")
  wait_for(function()
    return activity(chat) == "Waiting for the agent…"
  end)
  local prompt_id = commands[#commands].id
  if late_status then
    add({ type = "agent_start" })
    add({ type = "tool_execution_start", toolCallId = "one", toolName = "read" })
    wait_for(function()
      return activity(chat) == "Running read…"
    end)
  end
  api.nvim_set_current_win(chat_win)
  key("q")
  eq(#vim.fn.win_findbuf(chat), 0)

  local saved = late_status and "Still running" or "Finished while hidden"
  if late_status then
    add({ type = "tool_execution_update", toolCallId = "one" })
  else
    add({ type = "prompt_result", id = prompt_id, status = "success", sessionSettled = true })
  end
  replay_from = #frames + 1
  messages[#messages + 1] = { role = late_status and "user" or "assistant", content = saved, timestamp = 2 }

  api.nvim_set_current_win(side)
  select_direct_row()
  key("<CR>")
  wait_for(function()
    return api.nvim_get_current_buf() == chat and text(chat):find(saved, 1, true)
  end)
  eq(activity(chat), nil)

  if late_status then
    local reason = "Read did not finish: " .. late_status
    add({ type = "tool_execution_end", toolCallId = "one" })
    add({
      type = "prompt_result",
      id = prompt_id,
      status = late_status,
      error = { message = reason },
      sessionSettled = true,
    })
    wait_for(function()
      return notices[#notices] == "omp-deck: " .. reason
    end)
  end
end

T["clears acknowledged prompt activity when its result is lost in a replay gap"] = function()
  check_prompt_across_replay_gap()
end

for _, status in ipairs({ "error", "aborted" }) do
  T["reports a prompt result of " .. status .. " after reopening across a replay gap"] = function()
    check_prompt_across_replay_gap(status)
  end
end

local function check_same_tab_opener(opener, two_columns_only)
  omp.setup({ opener = opener })
  local tab = api.nvim_get_current_tabpage()
  local origin = api.nvim_get_current_win()
  vim.cmd.OmpSessions()
  local side, side_buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
  api.nvim_win_close(origin, false)

  if two_columns_only then
    vim.o.winwidth = math.floor(vim.o.columns * 3 / 8)
    vim.o.winminwidth = vim.o.winwidth
  end

  api.nvim_win_set_cursor(side, { 2, 0 })
  omp.open_window()

  eq(api.nvim_get_current_tabpage(), tab)
  eq(api.nvim_win_get_buf(side), side_buf)
  eq(api.nvim_win_get_cursor(side), { 2, 0 })
  eq(#api.nvim_tabpage_list_wins(tab), 2)
  eq(api.nvim_win_get_position(side)[2], 0)
  eq(api.nvim_win_get_position(0)[2] > 0, true)
end

T["opens beside the sidebar with enew after its original window closes"] = function()
  check_same_tab_opener("enew")
end

T["opens beside the sidebar when the tab modifier does not create a window"] = function()
  check_same_tab_opener("tab enew")
end

T["opens with the default opener when there is room for only two columns"] = function()
  check_same_tab_opener(original.config.opener, true)
end

T["opens with vnew when there is room for only two columns"] = function()
  check_same_tab_opener("botright vnew", true)
end

for _, tail in ipairs({ "tabnew", "tabnext" }) do
  T["reports a split failure before " .. tail .. " without replacing the editor"] = function()
    local target = api.nvim_get_current_tabpage()
    local target_win, target_buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
    vim.cmd.tabnew()
    local editor, editor_buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
    local side = sidebar()
    local side_buf = api.nvim_win_get_buf(side)
    vim.o.winwidth = math.floor(vim.o.columns / 2)
    vim.o.winminwidth = math.floor(vim.o.columns * 7 / 16)
    omp.setup({ opener = "botright vsplit | " .. tail })

    local ok, err = pcall(omp.open_window)

    eq(ok, false)
    eq(tostring(err):find("E36:", 1, true) ~= nil, true)
    eq(api.nvim_get_current_win(), side)
    eq(api.nvim_win_get_buf(editor), editor_buf)
    eq(api.nvim_win_get_buf(side), side_buf)
    eq(api.nvim_tabpage_list_wins(target), { target_win })
    eq(api.nvim_win_get_buf(target_win), target_buf)
    eq(#api.nvim_list_tabpages(), 2)
  end
end

T["keeps the lone sidebar even with a forced opener"] = function()
  check_same_tab_opener("enew!")
end

T["uses the content split when the opener returns to the lone sidebar"] = function()
  check_same_tab_opener("wincmd p")
end

T["keeps the relative opener context when the original editor is modified"] = function()
  omp.setup({ deck = true, opener = "wincmd p | enew" })
  local origin, editor_buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
  api.nvim_buf_set_lines(editor_buf, 0, -1, false, { "Unsaved editor changes" })
  local side = sidebar()
  local side_buf = api.nvim_win_get_buf(side)

  key("<CR>")
  wait_for(function()
    return vim.bo.filetype == "omp-deck" and text(0):find("Earlier answer", 1, true)
  end)
  eq(api.nvim_get_current_win() ~= origin, true)
  eq(api.nvim_win_get_buf(origin), editor_buf)
  eq(text(editor_buf), "Unsaved editor changes")
  eq(api.nvim_win_get_buf(side), side_buf)
end

T["reports an unforced enew error without losing the unsaved editor or sidebar"] = function()
  omp.setup({ opener = "enew" })
  vim.o.hidden = false
  local origin, editor_buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
  api.nvim_buf_set_lines(editor_buf, 0, -1, false, { "Unsaved editor changes" })
  vim.cmd.OmpSessions()
  local side, side_buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
  api.nvim_set_current_win(origin)

  local ok, err = pcall(omp.open_window)

  eq(ok, false)
  eq(tostring(err):find("E37:", 1, true) ~= nil, true)
  eq(api.nvim_win_get_buf(origin), editor_buf)
  eq(text(editor_buf), "Unsaved editor changes")
  eq(api.nvim_win_get_buf(side), side_buf)
end

T["does not reopen a sidebar explicitly closed by the opener"] = function()
  omp.setup({ opener = "only | botright vsplit" })
  local origin = api.nvim_get_current_win()
  vim.cmd.OmpSessions()
  local side_buf = api.nvim_get_current_buf()
  vim.o.winwidth = math.floor(vim.o.columns * 3 / 8)
  vim.o.winminwidth = vim.o.winwidth
  api.nvim_set_current_win(origin)

  omp.open_window()

  eq(api.nvim_buf_is_valid(side_buf), false)
  eq(#api.nvim_tabpage_list_wins(0), 2)
  eq(api.nvim_get_current_win() ~= origin, true)
end

T["protects a destination sidebar when the source has none"] = function()
  local source = api.nvim_get_current_tabpage()
  vim.cmd.tabnew()
  local target = api.nvim_get_current_tabpage()
  local origin = api.nvim_get_current_win()
  vim.cmd.OmpSessions()
  local side, side_buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
  api.nvim_set_current_tabpage(source)
  omp.setup({ opener = "tabnext | enew" })

  omp.open_window()

  eq(api.nvim_get_current_tabpage(), target)
  eq(api.nvim_get_current_win() ~= origin, true)
  eq(api.nvim_win_get_buf(side), side_buf)
end

local function check_tab_opener(opener, close_origin, narrow)
  omp.setup({ opener = opener })
  local tab = api.nvim_get_current_tabpage()
  local origin = api.nvim_get_current_win()
  vim.cmd.OmpSessions()
  local side, side_buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
  if close_origin then
    api.nvim_win_close(origin, false)
  end
  if narrow then
    vim.o.winwidth = vim.o.columns
    vim.o.winminwidth = math.floor(vim.o.columns / 2) + 1
  end

  omp.open_window()

  eq(api.nvim_get_current_tabpage() ~= tab, true)
  eq(api.nvim_win_get_tabpage(side), tab)
  eq(api.nvim_win_get_buf(side), side_buf)
  if close_origin then
    eq(api.nvim_tabpage_list_wins(tab), { side })
  end
end

T["honors a tab-opening opener without replacing the sidebar"] = function()
  check_tab_opener("tabnew", false)
end

T["honors tabnew when the sidebar is the only window"] = function()
  check_tab_opener("tabnew", true)
end

T["honors tabnew when the sidebar is the only window and cannot split"] = function()
  check_tab_opener("tabnew", true, true)
end

T["uses a new tab when a window-reusing opener cannot split off the sidebar"] = function()
  check_tab_opener("enew", true, true)
  eq(#api.nvim_list_tabpages(), 2)
end

T["does not ignore a split error from a tab-opening autocommand"] = function()
  omp.setup({ opener = "tabnew | split" })
  local tab, origin = api.nvim_get_current_tabpage(), api.nvim_get_current_win()
  local side = sidebar()
  local side_buf = api.nvim_win_get_buf(side)
  api.nvim_win_close(origin, false)
  vim.o.winwidth = vim.o.columns
  vim.o.winminwidth = math.floor(vim.o.columns / 2) + 1
  api.nvim_create_autocmd("TabNewEntered", {
    once = true,
    callback = function()
      vim.cmd("botright vsplit")
    end,
  })

  local ok, err = pcall(omp.open_window)

  eq(ok, false)
  eq(tostring(err):find("E36:", 1, true) ~= nil, true)
  eq(api.nvim_get_current_tabpage() ~= tab, true)
  eq(#api.nvim_tabpage_list_wins(0), 1)
  eq(api.nvim_win_get_buf(side), side_buf)
end

T["leaves just the sidebar when a configured opener fails"] = function()
  omp.setup({ deck = true, opener = "throw 'opener failed'" })
  local origin = api.nvim_get_current_win()
  local side = sidebar()
  api.nvim_win_close(origin, false)
  local ok, err = pcall(omp.open_window)
  eq(ok, false)
  eq(tostring(err):find("opener failed", 1, true) ~= nil, true)
  eq(api.nvim_tabpage_list_wins(0), { side })
end

T["restores a lone sidebar locked on another buffer without masking the opener error"] = function()
  omp.setup({ opener = "enew | setlocal winfixbuf | throw 'opener failed'" })
  local origin = api.nvim_get_current_win()
  local side = sidebar()
  local side_buf = api.nvim_win_get_buf(side)
  api.nvim_win_close(origin, false)

  local ok, err = pcall(omp.open_window)
  vim.wo[side].winfixbuf = false

  eq(ok, false)
  eq(tostring(err):find("opener failed", 1, true) ~= nil, true)
  eq(api.nvim_tabpage_list_wins(0), { side })
  eq(api.nvim_win_get_buf(side), side_buf)
  eq(vim.bo[side_buf].bufhidden, "wipe")
end

T["honors the tab modifier when the sidebar is the only window"] = function()
  check_tab_opener("tab split", true)
end

T["honors tabnew after a preceding command when the sidebar is the only window"] = function()
  check_tab_opener("silent echo '' | tabnew", true)
end

T["honors tabnew after enew when the sidebar is the only window"] = function()
  check_tab_opener("enew | tabnew", true)
end

T["honors tabnew after enew even when the sidebar cannot split"] = function()
  check_tab_opener("enew | tabnew", true, true)
  eq(#api.nvim_list_tabpages(), 2)
end

T["reuses the current tab with enew and hides only the draft whose transcript closes"] = function()
  omp.setup({ deck = true })
  sidebar()
  key("<CR>")
  wait_for(function()
    return vim.bo.filetype == "omp-deck"
  end)
  local chat = api.nvim_get_current_buf()
  key("<CR>")
  local first_draft = api.nvim_get_current_win()
  local draft_buf = api.nvim_get_current_buf()
  api.nvim_buf_set_lines(draft_buf, 0, -1, false, { "Preserved across tabs" })
  vim.cmd("tab split")
  wait_for(function()
    return api.nvim_get_current_buf() ~= draft_buf
  end)
  eq(api.nvim_win_get_buf(first_draft), draft_buf)
  vim.cmd.tabclose()

  vim.cmd.tabnew()
  local tab = api.nvim_get_current_tabpage()
  local origin = api.nvim_get_current_win()
  local side = sidebar()
  key("<CR>")
  wait_for(function()
    return api.nvim_get_current_buf() == chat
  end)
  eq(api.nvim_get_current_tabpage(), tab)
  eq(api.nvim_get_current_win(), origin)
  eq(vim.bo[api.nvim_win_get_buf(side)].filetype, "omp-sessions")
  key("<CR>")
  local second_draft = api.nvim_get_current_win()
  eq(api.nvim_get_current_buf(), draft_buf)
  api.nvim_set_current_win(origin)
  key("q")
  wait_for(function()
    return not api.nvim_win_is_valid(second_draft)
  end)
  eq(api.nvim_win_get_buf(first_draft), draft_buf)
  eq(text(draft_buf), "Preserved across tabs")
end

T["still hides drafts belonging to a replaced Direct chat"] = function()
  omp.setup({ deck = true })
  local side = sidebar()
  key("<CR>")
  wait_for(function()
    return vim.bo.filetype == "omp-deck" and text(0):find("Earlier answer", 1, true)
  end)
  local old_win, old_chat = api.nvim_get_current_win(), api.nvim_get_current_buf()
  key("<CR>")
  local draft_win = api.nvim_get_current_win()
  switched = true
  wait_for(function()
    return text(old_chat):find("deck changed conversations", 1, true)
  end)

  switched = false
  vim.cmd.tabnew()
  sidebar()
  key("<CR>")
  wait_for(function()
    return vim.bo.filetype == "omp-deck" and text(0):find("Earlier answer", 1, true)
  end)
  eq(api.nvim_get_current_buf() ~= old_chat, true)
  api.nvim_set_current_win(old_win)
  key("q")
  wait_for(function()
    return not api.nvim_win_is_valid(draft_win)
  end)
  eq(api.nvim_win_is_valid(side), true)
end

T["rebuilds state from replay and survives deleting the chat or draft buffer"] = function()
  omp.setup({ deck = true })
  add({ type = "extension_ui_request", method = "select" })
  add({ type = "agent_end" })
  add({ type = "extension_ui_request", method = "confirm" })
  add({ type = "extension_ui_request", method = "cancel" })
  local side = sidebar()
  key("<CR>")
  wait_for(function()
    return vim.bo.filetype == "omp-deck" and text(0):find("Earlier answer", 1, true)
  end)
  wait_for(function()
    return text(0):find("· connected", 1, true)
  end)
  local chat = api.nvim_get_current_buf()
  vim.cmd("bdelete")
  api.nvim_set_current_win(side)
  select_direct_row()
  key("<CR>")
  wait_for(function()
    return vim.bo.filetype == "omp-deck" and text(0):find("Earlier answer", 1, true)
  end)
  eq(api.nvim_get_current_buf() ~= chat, true)
  local reopened = api.nvim_get_current_buf()
  key("<CR>")
  eq(vim.bo.filetype, "omp-deck-prompt")
  vim.cmd("bwipeout")
  api.nvim_set_current_win(vim.fn.win_findbuf(reopened)[1])
  key("<CR>")
  eq(vim.bo.filetype, "omp-deck-prompt")
  api.nvim_buf_set_lines(0, 0, -1, false, { "After wipe" })
  key("<CR>")
  wait_for(function()
    return text(0) == ""
  end)
  eq(commands[#commands].message, "After wipe")
end

T["rechecks the exact Direct session before opening it in a browser"] = function()
  omp.setup({ deck = true })
  local opened = {}
  vim.ui.open = function(target)
    opened[#opened + 1] = target
  end
  local side = sidebar()
  key("gx")
  wait_for(function()
    return #opened == 1
  end)
  eq(opened[1], url .. "/direct/direct-target?sessionId=" .. session.id)
  eq(api.nvim_get_current_win(), side)
  eq(requests, { { "GET", "/api/direct" } })
  key("<CR>")
  wait_for(function()
    return vim.bo.filetype == "omp-deck" and text(0):find("Earlier answer", 1, true)
  end)
  local chat = api.nvim_get_current_buf()
  local target = selections[2]
  local ok, err = pcall(function()
    selections[2] = { id = "new #/direct", sessionId = session.id }
    vim.cmd.OmpChatBrowser()
    wait_for(function()
      return #opened == 2
    end)
    eq(opened[2], url .. "/direct/new%20%23%2fdirect?sessionId=" .. session.id)
    eq(api.nvim_get_current_buf(), chat)
    pinned_page = nil
    key("gx")
    wait_for(function()
      return (notices[#notices] or ""):find("update omp-deck", 1, true)
    end)
    eq(#opened, 2)
    pinned_page = true
    selections[3] = { id = "duplicate", sessionId = session.id }
    key("gx")
    wait_for(function()
      return (notices[#notices] or ""):find("multiple Direct processes", 1, true)
    end)
    eq(#opened, 2)
  end)
  selections[2], selections[3], pinned_page = target, nil, true
  assert(ok, err)
end

T["opens a transcript link under the cursor instead of the conversation"] = function()
  messages[2].content = "See [the PR](https://example.invalid/pull/1?a=b) for details"
  omp.setup({ deck = true })
  local opened = {}
  vim.ui.open = function(target)
    opened[#opened + 1] = target
  end
  sidebar()
  key("<CR>")
  wait_for(function()
    return vim.bo.filetype == "omp-deck" and text(0):find("the PR", 1, true)
  end)
  vim.fn.search("example")
  key("gx")
  eq(opened, { "https://example.invalid/pull/1?a=b" })
  vim.fn.search("details")
  key("gx")
  wait_for(function()
    return #opened == 2
  end)
  eq(opened[2], url .. "/direct/direct-target?sessionId=" .. session.id)
end

T["reports a browser launcher that fails and leaves a running one alone"] = function()
  local open_browser = require("omp_term.chat_buffer").open_browser
  local running, code = true, 1
  vim.ui.open = function()
    return {
      cmd = { "open" },
      is_closing = function()
        return not running
      end,
      wait = function()
        assert(not running, "a running launcher was killed")
        return { code = code }
      end,
    }
  end
  open_browser("http://one.invalid")
  vim.wait(1200)
  eq(notices, {})
  running = false
  open_browser("http://two.invalid")
  wait_for(function()
    return (notices[#notices] or ""):find("http://two.invalid", 1, true)
  end)
  code = 0
  open_browser("http://three.invalid")
  vim.wait(1200)
  eq(#notices, 1)
end

T["keeps the sidebar open without resuming when disabled, ambiguous, or unreachable"] = function()
  local side = sidebar()
  omp.config.deck_url = nil
  key("<CR>")
  eq(#requests, 0)
  eq(notices[1]:find("running in another client", 1, true) ~= nil, true)
  omp.config.deck_url = url
  local target = table.remove(selections)
  key("<CR>")
  wait_for(function()
    return #notices == 2
  end)
  eq(notices[2]:find("running in another client", 1, true) ~= nil, true)
  selections[2] = target
  selections[3] = { id = "direct-duplicate", sessionId = session.id }
  key("<CR>")
  wait_for(function()
    return #notices == 3
  end)
  eq(notices[3]:find("multiple Direct processes", 1, true) ~= nil, true)
  server:close()
  key("<CR>")
  wait_for(function()
    return #notices == 4
  end)
  eq(notices[4]:find("cannot connect", 1, true) ~= nil, true)
  eq(api.nvim_get_current_win(), side)
  eq(#commands, 0)
end

T["does not open a chat when a second listener reports ambiguous ownership"] = function()
  omp.setup({ deck = true })
  local other, listener = listen(function()
    return 200,
      vim.json.encode({
        version = 1,
        sessions = { { id = "first", sessionId = session.id }, { id = "second", sessionId = session.id } },
      })
  end)
  local ok, err = pcall(function()
    local name = vim.fn.getpid() .. "-other.url"
    vim.fn.writefile({ other }, vim.fs.joinpath(root, ".omp-deck", "listeners", name))
    local side = sidebar()
    key("<CR>")
    wait_for(function()
      return (notices[#notices] or ""):find("multiple Direct processes", 1, true)
    end)
    eq(api.nvim_get_current_win(), side)
    eq(#commands, 0)
  end)
  listener:close()
  assert(ok, err)
end

T["closes a last chat window while a float is visible"] = function()
  omp.setup({ deck = true })
  sidebar()
  key("<CR>")
  wait_for(function()
    return vim.bo.filetype == "omp-deck"
  end)
  vim.cmd("only")
  local win = api.nvim_open_win(api.nvim_create_buf(false, true), false, {
    relative = "editor",
    row = 0,
    col = 0,
    width = 2,
    height = 1,
  })
  key("q")
  eq(vim.bo.filetype, "")
  eq(api.nvim_win_is_valid(win), true)
  api.nvim_win_close(win, true)
end

return T
