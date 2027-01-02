local M = {}
local api = vim.api
local http = require("omp_term.http")
local chat_buffer = require("omp_term.chat_buffer")
local request, decode = http.request, http.decode
local chats, transcripts = {}, {}
local ns = api.nvim_create_namespace("omp_term_deck_chat")
local prefix = ("nvim-%d-%s-"):format(vim.fn.getpid(), vim.uv.hrtime())
local serial = 0
local dialog_methods = { select = true, confirm = true, input = true, editor = true, ask = true, form = true }

local function notify(text)
  vim.notify("omp-deck: " .. text, vim.log.levels.WARN)
end

local function status(c, text)
  if c.status ~= text then
    c.status = text
    vim.bo[c.buf].modifiable = true
    api.nvim_buf_set_lines(c.buf, 0, 1, false, { "Direct · " .. c.title .. " · " .. text:gsub("[\r\n]+", " ") })
    vim.bo[c.buf].modifiable = false
    c.header_mark = api.nvim_buf_set_extmark(c.buf, ns, 0, 0, {
      id = c.header_mark,
      line_hl_group = "Title",
    })
  end
end

local function progress(c)
  local text
  if c.ready and not c.ended then
    local tool_id, name = next(c.tools)
    text = c.dialog and "Answer the pending dialog in the deck Web Chat"
      or c.submitting and "Sending…"
      or tool_id and (next(c.tools, tool_id) and "Running tools…" or "Running " .. name .. "…")
      or c.phase
      or c.busy and "Working…"
      or c.background and "Waiting for background work…"
      or next(c.prompts) and "Waiting for the agent…"
  end
  if text then
    if c.progress_text ~= text then
      c.progress_mark = api.nvim_buf_set_extmark(c.buf, ns, api.nvim_buf_line_count(c.buf) - 1, 0, {
        id = c.progress_mark,
        virt_text = { { "  " .. text, "DiagnosticInfo" } },
      })
      c.progress_text = text
    end
  elseif c.progress_mark then
    api.nvim_buf_del_extmark(c.buf, ns, c.progress_mark)
    c.progress_mark, c.progress_text = nil, nil
  end
end

local function render(c, lines, first)
  chat_buffer.render(c, lines, first)
  -- Every render replaces the last line that anchors the progress text.
  c.progress_text = nil
end

local function settle(c)
  c.busy, c.background, c.dialog, c.phase = false, false, false, nil
  c.tools = {}
end

local function message_text(message)
  local content = message.content
  if type(content) == "string" then
    return content
  end
  local chunks = {}
  for _, part in ipairs(type(content) == "table" and content or {}) do
    if type(part) == "table" and part.type == "text" and type(part.text) == "string" then
      chunks[#chunks + 1] = part.text
    elseif type(part) == "table" and part.type == "image" then
      chunks[#chunks + 1] = "[Image]"
    end
  end
  if type(message.errorMessage) == "string" then
    chunks[#chunks + 1] = message.errorMessage
  end
  return table.concat(chunks, "\n")
end

local function lines_for(role, text)
  if role == "user" then
    return chat_buffer.lines_for("You", text, "DiagnosticOk")
  end
  return chat_buffer.lines_for("Assistant", text, "DiagnosticInfo")
end

local function conversation_message(m)
  return type(m) == "table" and (m.role == "user" or m.role == "assistant")
end

local function seen(c, m, text)
  if type(m.timestamp) ~= "number" then
    return false
  end
  local key = m.role .. ":" .. m.timestamp
  local texts = c.seen[key]
  if not texts then
    c.seen[key] = { [text] = true }
    return false
  end
  local duplicate = texts[text]
  texts[text] = true
  return duplicate
end

local function replace_history(c, messages)
  local lines = {}
  c.seen = {}
  for _, message in ipairs(messages) do
    if conversation_message(message) then
      local text = message_text(message)
      vim.list_extend(lines, lines_for(message.role, text))
      seen(c, message, text)
    end
  end
  render(c, lines, 2)
  c.tail, c.partial = 2 + #lines, nil
  c.loaded = true
end

local function send(c, command, done, timeout)
  serial = serial + 1
  local id = prefix .. serial
  command.id = id
  local pending = { done = done, until_ms = vim.uv.now() + timeout }
  c.pending[id] = pending
  if command.type == "prompt" then
    c.prompts[id] = true
  end
  request(c.url .. "/command?" .. c.query, command, function(code, body)
    if not c.closed and c.pending[id] == pending and code ~= 202 then
      c.pending[id], c.prompts[id] = nil, nil
      done(nil, code and ("HTTP " .. code .. ": " .. body) or (body .. "; delivery not confirmed"))
      progress(c)
    end
  end)
end

local function load_history(c)
  c.loading = true
  local function finish(messages)
    c.loading = false
    if messages then
      replace_history(c, messages)
      c.reload_at = nil
    else
      c.reload_at = vim.uv.now() + 3000
    end
  end
  local messages, cursors = {}, {}
  local function page(cursor)
    send(c, { type = "get_messages_page", limit = 100, cursor = cursor }, function(data)
      if not data or not vim.islist(data.messages) then
        return finish()
      end
      vim.list_extend(messages, data.messages)
      local next_cursor = data.nextCursor
      if type(next_cursor) ~= "string" then
        finish(messages)
      elseif cursors[next_cursor] then
        finish()
      else
        cursors[next_cursor] = true
        page(next_cursor)
      end
    end, 12000)
  end
  send(c, { type = "get_messages" }, function(data)
    if data and vim.islist(data.messages) then
      finish(data.messages)
    elseif c.ready and not c.ended then
      page()
    else
      finish()
    end
  end, 12000)
end

local function event(c, frame)
  local kind, id = frame.type, frame.id
  if kind == "response" and type(id) == "string" and c.pending[id] then
    local pending = c.pending[id]
    c.pending[id] = nil
    if frame.success then
      local data = type(frame.data) == "table" and frame.data or {}
      if data.agentInvoked == false or data.cancelled then
        c.prompts[id] = nil
      end
      pending.done(data)
    else
      c.prompts[id] = nil
      pending.done(nil, type(frame.error) == "string" and frame.error or "omp rejected the command")
    end
  elseif kind == "prompt_result" then
    if type(id) == "string" and (c.prompts[id] or c.replay_gap_prompts[id]) then
      if frame.status == "aborted" or frame.status == "error" then
        local err = type(frame.error) == "table" and frame.error.message or frame.error
        notify(type(err) == "string" and err or "prompt " .. frame.status)
      end
      c.prompts[id], c.replay_gap_prompts[id] = nil, nil
    end
    if frame.sessionSettled then
      settle(c)
    end
  elseif kind == "extension_ui_request" and frame.method == "cancel" then
    c.dialog = false
  elseif kind == "extension_ui_request" and dialog_methods[frame.method] then
    c.dialog = true
  elseif kind == "agent_start" then
    c.busy, c.background, c.phase = true, false, nil
  elseif kind == "agent_end" or kind == "session_settled" then
    local background = kind == "agent_end" and (frame.isTerminal == false or frame.awaitingAsyncWork)
    if not background then
      settle(c)
    else
      c.background = true
      if frame.isTerminal ~= false or frame.yielded then
        c.busy, c.phase = false, nil
      end
    end
    if c.reload_at then
      c.reload_at = 0
    end
  elseif kind == "tool_execution_start" and type(frame.toolCallId) == "string" then
    c.tools[frame.toolCallId] = type(frame.toolName) == "string" and frame.toolName:gsub("%c", " ") or "tool"
  elseif kind == "tool_execution_end" and type(frame.toolCallId) == "string" then
    c.tools[frame.toolCallId] = nil
  elseif conversation_message(frame.message) then
    local message = frame.message
    if kind == "message_end" then
      if message.role == "assistant" then
        c.phase = nil
      end
      if c.loaded then
        local text = message_text(message)
        local lines = seen(c, message, text) and {} or lines_for(message.role, text)
        render(c, lines, c.tail)
        c.tail = c.tail + #lines
        c.partial = nil
      end
    elseif message.role == "assistant" and (kind == "message_start" or kind == "message_update") then
      local delta = frame.assistantMessageEvent
      local delta_kind = delta and delta.type
      if delta_kind == "thinking_start" or delta_kind == "thinking_delta" then
        c.phase = "Thinking…"
      elseif delta_kind == "text_start" or delta_kind == "text_delta" then
        c.phase = "Replying…"
      elseif kind == "message_start" or delta_kind == "thinking_end" then
        c.phase = nil
      end
      if not c.loaded then
        return
      end
      local snapshot = message.content and message or (delta and delta.partial)
      if kind == "message_start" then
        c.partial = {}
      end
      if snapshot and snapshot.content then
        local text = message_text(snapshot)
        c.partial = { text }
        render(c, lines_for("assistant", text), c.tail)
      elseif delta_kind == "text_delta" and type(delta.delta) == "string" then
        c.partial = c.partial or {}
        c.partial[#c.partial + 1] = delta.delta
        render(c, lines_for("assistant", table.concat(c.partial)), c.tail)
      end
    end
  end
end

local function poll(c)
  if c.polling or c.ended or c.closed or #vim.fn.win_findbuf(c.buf) == 0 then
    return
  end
  c.polling = true
  request(c.url .. "/events?" .. c.query .. "&after=" .. (c.cursor or 0), nil, function(code, body)
    if c.closed then
      return
    end
    c.polling = false
    local data = code == 200 and decode(body) or nil
    local expired = {}
    for id, pending in pairs(c.pending) do
      if vim.uv.now() >= pending.until_ms then
        expired[#expired + 1] = id
      end
    end
    if data and type(data.cursor) == "number" and vim.islist(data.frames) then
      c.ready = data.ready == true and data.alive == true
      if data.reset then
        -- A missing result may be lost or still on its way. Keep the ID for
        -- error reporting without using it as a sign of activity.
        for id in pairs(c.prompts) do
          if not c.pending[id] then
            c.prompts[id], c.replay_gap_prompts[id] = nil, true
          end
        end
      end
      local replay = c.cursor == nil or data.reset
      c.cursor = data.cursor
      if replay then
        -- Rebuild activity from the replayed frames and reload the transcript.
        settle(c)
        c.loaded, c.partial, c.reload_at = false, nil, 0
      end
      for _, frame in ipairs(data.frames) do
        event(c, frame)
      end
      c.ended = data.alive ~= true
      if c.ended then
        status(c, type(data.error) == "string" and data.error or "session ended")
      else
        status(
          c,
          c.dialog and "answer the pending dialog in the deck Web Chat"
            or not c.ready and "starting…"
            or c.loading and "loading history…"
            or c.reload_at and c.reload_at > 0 and "history unavailable; retrying…"
            or c.busy and "working…"
            or "connected"
        )
      end
    elseif code == 404 then
      c.ready, c.ended = false, true
      status(c, "session ended or the deck changed conversations")
    else
      c.ready = false
      status(
        c,
        code == 409 and "the deck is changing conversations…"
          or "connection error: " .. (code and ("HTTP " .. code) or body)
      )
    end
    if c.ended then
      expired = vim.tbl_keys(c.pending)
    end
    for _, id in ipairs(expired) do
      local pending = c.pending[id]
      if pending then
        c.pending[id], c.prompts[id] = nil, nil
        pending.done(nil, "delivery not confirmed; check the conversation before retrying")
      end
    end
    if c.ready and not c.loading and c.reload_at and vim.uv.now() >= c.reload_at then
      load_history(c)
    end
    progress(c)
    if not c.ended and not c.polling then
      local active = c.busy or c.background or next(c.prompts) or next(c.pending)
      c.timer = vim.defer_fn(function()
        c.timer = nil
        poll(c)
      end, c.ready and active and 350 or 1000)
    end
  end)
end

local function live(buf)
  return api.nvim_buf_is_loaded(buf)
end

local function submit(c)
  if not c.ready or #vim.fn.win_findbuf(c.buf) == 0 then
    return notify("Direct chat is not connected")
  end
  if c.submitting then
    return notify("waiting for the previous prompt to be acknowledged")
  end
  local text = table.concat(api.nvim_buf_get_lines(c.draft, 0, -1, false), "\n")
  if not text:find("%S") then
    return
  end
  local tick = api.nvim_buf_get_changedtick(c.draft)
  c.submitting = true
  send(c, { type = "prompt", message = text, streamingBehavior = "followUp" }, function(data, err)
    c.submitting = false
    if not data then
      notify(err)
    elseif live(c.draft) and api.nvim_buf_get_changedtick(c.draft) == tick then
      api.nvim_buf_set_lines(c.draft, 0, -1, false, {})
    end
  end, 30000)
  progress(c)
end

local draft_cleanup_queued = false
api.nvim_create_autocmd({ "TabEnter", "BufEnter", "BufWinLeave", "WinClosed" }, {
  callback = function()
    if draft_cleanup_queued or not next(transcripts) then
      return
    end
    draft_cleanup_queued = true
    vim.schedule(function()
      draft_cleanup_queued = false
      for _, c in pairs(transcripts) do
        if c.draft and api.nvim_buf_is_valid(c.draft) then
          local drafts = vim.fn.win_findbuf(c.draft)
          if drafts[1] then
            local transcript_tabs = {}
            for _, win in ipairs(vim.fn.win_findbuf(c.buf)) do
              transcript_tabs[api.nvim_win_get_tabpage(win)] = true
            end
            for _, win in ipairs(drafts) do
              if not transcript_tabs[api.nvim_win_get_tabpage(win)] then
                chat_buffer.hide_win(win)
              end
            end
          end
        end
      end
    end)
  end,
})

local function open(url, id, session)
  local target = url .. "/api/direct/" .. vim.uri_encode(id, "rfc2396")
  local key = target .. "?sessionId=" .. session.id
  local c = chats[key]
  if not c or c.ended then
    c = {
      url = target,
      query = "sessionId=" .. vim.uri_encode(session.id, "rfc3986"),
      title = session.name,
      buf = chat_buffer.scratch("omp-deck"),
      pending = {},
      prompts = {},
      replay_gap_prompts = {},
      tools = {},
      tail = 2,
      reload_at = 0,
    }
    chats[key] = c
    transcripts[c.buf] = c
    vim.b[c.buf].omp_transcript = true
    api.nvim_buf_set_lines(c.buf, 0, -1, false, { "", "" })
    status(c, "connecting…")
    local function command(buf, name, fn)
      api.nvim_buf_create_user_command(buf, name, fn, {})
    end
    local function prompt()
      chat_buffer.show_prompt(c)
    end
    local function save()
      submit(c)
    end
    local function abort()
      if not c.ready then
        return notify("Direct chat is not connected")
      end
      send(c, { type = "abort" }, function(_, err)
        if err then
          notify(err)
        end
      end, 12000)
    end
    local function hide()
      chat_buffer.hide_win(api.nvim_get_current_win())
    end
    -- The draft can be deleted on its own (:bdelete / :bwipeout); recreate it on demand.
    function c.ensure_draft()
      if c.draft and live(c.draft) then
        return
      end
      if c.draft and api.nvim_buf_is_valid(c.draft) then
        api.nvim_buf_delete(c.draft, { force = true })
      end
      c.draft = chat_buffer.scratch("omp-deck-prompt")
      vim.b[c.draft].omp_prompt_for = c.buf
      command(c.draft, "OmpDeckSend", save)
      if require("omp_term").config.keymaps then
        vim.keymap.set("n", "<CR>", save, { buffer = c.draft })
        vim.keymap.set({ "n", "i" }, "<C-s>", save, { buffer = c.draft })
        vim.keymap.set("n", "q", hide, { buffer = c.draft })
      end
    end
    c.ensure_draft()
    command(c.buf, "OmpDeckPrompt", prompt)
    command(c.buf, "OmpDeckAbort", abort)
    chat_buffer.bind_transcript_browser(c.buf, function()
      M.open_browser(session, function()
        return api.nvim_get_current_buf() == c.buf
      end)
    end)
    if require("omp_term").config.keymaps then
      vim.keymap.set("n", "<CR>", prompt, { buffer = c.buf })
      vim.keymap.set("n", "<C-c>", abort, { buffer = c.buf })
      vim.keymap.set("n", "q", hide, { buffer = c.buf })
    end
    api.nvim_create_autocmd("BufWinEnter", {
      buffer = c.buf,
      callback = function()
        vim.wo[0][0].wrap = true
        vim.wo[0][0].linebreak = true
        if not c.timer then
          poll(c)
        end
      end,
    })
    -- :bdelete unloads the nofile buffer (its lines are gone) without wiping it, so
    -- evict on unload too; bufhidden=hide never unloads it on its own.
    api.nvim_create_autocmd({ "BufUnload", "BufWipeout" }, {
      buffer = c.buf,
      once = true,
      callback = function()
        c.closed = true
        transcripts[c.buf] = nil
        if chats[key] == c then
          chats[key] = nil
        end
        vim.schedule(function()
          if api.nvim_buf_is_valid(c.buf) and not live(c.buf) then
            api.nvim_buf_delete(c.buf, { force = true })
          end
          if api.nvim_buf_is_valid(c.draft) then
            api.nvim_buf_delete(c.draft, { force = true })
          end
        end)
      end,
    })
  end
  local win = require("omp_term.console").win_of(c.buf)
  if win then
    api.nvim_set_current_win(win)
  else
    require("omp_term").open_window()
    api.nvim_win_set_buf(0, c.buf)
    api.nvim_win_set_cursor(0, { api.nvim_buf_line_count(c.buf), 0 })
  end
  if not c.timer then
    poll(c)
  end
end

local ambiguous_message = "multiple Direct processes claim this session; not attaching"

local function lookup(url, session, done)
  if type(url) ~= "string" or not url:match("^https?://[^/%s]+") or url:find("[%s?#]") then
    return done(nil, "deck_url must be an HTTP(S) base URL")
  end
  url = url:gsub("/+$", "")
  request(url .. "/api/direct", nil, function(code, body)
    if code ~= 200 then
      local err = code == 405 and "Direct discovery is unavailable; update omp-deck"
        or "cannot connect to " .. url .. ": " .. (code and ("HTTP " .. code) or body)
      return done(nil, err)
    end
    local data = decode(body)
    if not data or data.version ~= 1 or not vim.islist(data.sessions) then
      return done(nil, "unsupported Direct discovery response")
    end
    local match
    for _, entry in ipairs(data.sessions) do
      if type(entry) == "table" and entry.sessionId == session.id and type(entry.id) == "string" and entry.id ~= "" then
        if match then
          return done(nil, ambiguous_message, true)
        end
        match = entry.id
      end
    end
    if not match then
      return done()
    end
    done({ url = url, id = match, pinned = data.pinnedPage == true })
  end)
end

local function resolve(url, session, done)
  if url then
    return lookup(url, session, done)
  end
  local home = vim.uv.os_homedir()
  local urls = {}
  if home then
    local dir = vim.fs.joinpath(home, ".omp-deck", "listeners")
    local scan = vim.uv.fs_scandir(dir)
    while scan do
      local name, kind = vim.uv.fs_scandir_next(scan)
      if not name then
        break
      end
      local pid = tonumber(name:match("^(%d+)%-[^/]+%.url$"))
      if kind == "file" and pid and pid > 0 and vim.uv.kill(pid, 0) then
        local ok, lines = pcall(vim.fn.readfile, vim.fs.joinpath(dir, name), "", 1)
        if ok and lines[1] and lines[1]:match("^http://.-:%d+$") then
          urls[lines[1]] = true
        end
      end
    end
  end
  local remaining = vim.tbl_count(urls)
  if remaining == 0 then
    return done()
  end
  local selected, failure, ambiguous
  for endpoint in pairs(urls) do
    lookup(endpoint, session, function(show, err, duplicate)
      ambiguous = ambiguous or duplicate or (selected ~= nil and show ~= nil)
      selected = selected or show
      failure = failure or err
      remaining = remaining - 1
      if remaining == 0 then
        if ambiguous then
          done(nil, ambiguous_message)
        else
          done(selected, failure)
        end
      end
    end)
  end
end

function M.attach(url, session, done)
  return resolve(url, session, function(target, err)
    if not target then
      return done(nil, err)
    end
    done(function()
      open(target.url, target.id, session)
    end)
  end)
end

function M.open_browser(session, active)
  local omp = require("omp_term")
  local url = omp.config.deck_url
  if not omp.config.deck and not url then
    return notify("Direct chat is disabled")
  end
  resolve(url, session, function(target, err)
    if not active() or omp.config.deck_url ~= url or not (omp.config.deck or url) then
      return
    end
    if not target then
      return notify(err or "no Direct chat matches this session")
    end
    -- An older deck ignores the session ID and follows the process to whatever conversation it opens next.
    if not target.pinned then
      return notify("update omp-deck to open this chat in the browser")
    end
    chat_buffer.open_browser(
      target.url
        .. "/direct/"
        .. vim.uri_encode(target.id, "rfc2396")
        .. "?sessionId="
        .. vim.uri_encode(session.id, "rfc2396")
    )
  end)
end

return M
