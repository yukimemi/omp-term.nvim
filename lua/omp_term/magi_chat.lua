local M = {}
local api = vim.api
local chat = require("omp_term.chat_buffer")
local client = require("omp_term.magi_client")
local decode = require("omp_term.http").decode
local omp = require("omp_term")
local chats = {}
local transcripts = {}
local empty = {}
local ns = api.nvim_create_namespace("omp_term_magi_chat")

local function notify(text)
  vim.notify("omp-magi: " .. text, vim.log.levels.WARN)
end

local function one_line(text)
  return (text:gsub("[\r\n]+", " "))
end

local function label(name, fallback)
  return type(name) == "string" and name ~= "" and one_line(name) or fallback
end

local function header(c, state)
  c.state = state or c.state
  local line = "Magi · " .. c.title .. " · " .. one_line(c.state)
  if c.warning then
    line = line .. " · " .. c.warning
  end
  if c.header ~= line then
    c.header = line
    vim.bo[c.buf].modifiable = true
    api.nvim_buf_set_lines(c.buf, 0, 1, false, { line })
    vim.bo[c.buf].modifiable = false
    c.header_mark = api.nvim_buf_set_extmark(c.buf, ns, 0, 0, {
      id = c.header_mark,
      line_hl_group = c.warning and "DiagnosticWarn" or "Title",
    })
  end
end

local function list(value)
  return type(value) == "table" and value or empty
end

local function provenance(talk, turn, message)
  local sender = message.sender or turn.sender
  if sender == "magi" then
    return "Magi", "DiagnosticHint"
  elseif sender == "external" then
    return "External", "Special"
  elseif sender == "operator" then
    return label(talk.operator_name, "You"), "DiagnosticOk"
  elseif sender == "persona" then
    return label(talk.persona_name, "Assistant"), "DiagnosticInfo"
  elseif
    turn.posted_by
    or (turn.who == "agent" and type(message.body) == "string" and message.body:sub(1, 6) == "magi: ")
  then
    return "Magi", "DiagnosticHint"
  elseif turn.who == "operator" then
    return label(talk.operator_name, "You"), "DiagnosticOk"
  end
  return label(talk.persona_name, "Assistant"), "DiagnosticInfo"
end

local function append_message(lines, talk, message, title, group)
  local display = message.display
  local facts = type(display) == "table" and type(display.facts) == "string" and display.facts
  local text = facts or type(message.body) == "string" and message.body or ""
  local output = facts and display.output
  output = type(output) == "string" and output ~= "" and output
  local reply = message.reply
  local excerpt = type(reply) == "table" and type(reply.excerpt) == "string" and reply.excerpt ~= "" and reply.excerpt
  local attachments = list(message.attachments)
  if #attachments > 0 or output or excerpt then
    local parts = {}
    if excerpt then
      parts[#parts + 1] = ("> Reply to %s: %s"):format(provenance(talk, reply, reply), one_line(excerpt))
    end
    if text ~= "" then
      parts[#parts + 1] = text
    end
    if output then
      parts[#parts + 1] = "\n" .. output
    end
    for _, attachment in ipairs(attachments) do
      local name = type(attachment) == "table" and attachment.name
      parts[#parts + 1] = "[Attachment: " .. label(name, "attachment") .. "]"
    end
    text = table.concat(parts, "\n")
  end
  vim.list_extend(lines, chat.lines_for(title, text, group))
end

local function history_lines(talk)
  local lines = {}
  for _, turn in ipairs(talk.turns) do
    if type(turn) == "table" then
      local messages = list(turn.messages)
      if #messages == 0 then
        append_message(lines, talk, turn, provenance(talk, turn, turn))
      else
        for _, message in ipairs(messages) do
          if type(message) == "table" then
            append_message(lines, talk, message, provenance(talk, turn, message))
          end
        end
      end
    end
  end
  return lines
end

local function queue_lines(talk)
  local lines = {}
  local messages = list(talk.pending_messages)
  if #messages > 0 then
    local operator = { who = "operator" }
    for _, message in ipairs(messages) do
      if type(message) == "table" then
        append_message(lines, talk, message, "Queued · " .. provenance(talk, operator, message), "DiagnosticWarn")
      end
    end
  else
    append_message(
      lines,
      talk,
      { body = talk.pending, attachments = talk.pending_attachments },
      "Queued",
      "DiagnosticWarn"
    )
  end
  return lines
end

local function common_prefix(a, b)
  local limit = math.min(#a, #b)
  for i = 1, limit do
    local old, new = a[i], b[i]
    if
      old ~= new
      and not (type(old) == "table" and type(new) == "table" and old.text == new.text and old.group == new.group)
    then
      return i - 1
    end
  end
  return limit
end

local function render(c, history)
  local tail = c.queue
  if c.live then
    tail = vim.list_extend(vim.list_extend({}, tail), c.live)
  end
  if history and history ~= c.history then
    local first = common_prefix(c.history, history)
    local lines = vim.list_slice(history, first + 1)
    chat.render(c, vim.list_extend(lines, tail), 2 + first)
    c.history = history
  elseif c.tail ~= tail then
    local first = common_prefix(c.tail, tail)
    if first ~= #c.tail or first ~= #tail then
      chat.render(c, vim.list_slice(tail, first + 1), 2 + #c.history + first)
    end
  end
  c.tail = tail
end

local function visible_in(buf, tab)
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    if api.nvim_win_get_tabpage(win) == tab then
      return win
    end
  end
end

local function enabled(c)
  return client.scope(omp.config) == c.scope
end

local function visible(c, view)
  return view and c.view == view and view.tab == api.nvim_get_current_tabpage() and visible_in(c.buf, view.tab) ~= nil
end

local function failure(code, body)
  return code and ("HTTP " .. code) or (body or "listener unavailable")
end

local function disconnected(c, err)
  c.core, c.live = nil, nil
  header(c, "disconnected: " .. err)
  render(c)
end

local function core_state(thinking, pending, status)
  if status == "closed" then
    return "closed"
  elseif thinking then
    return pending and "busy · queued" or "busy"
  elseif pending then
    return "queued · resume or clear the queued draft in Magi Web"
  end
  return "idle"
end

local function apply_core(c, endpoint, talk)
  local pending = (type(talk.pending) == "string" and talk.pending ~= "")
    or #list(talk.pending_messages) > 0
    or #list(talk.pending_attachments) > 0
  local thinking = talk.status == "open" and talk.thinking
  local history
  if
    c.operator_name ~= talk.operator_name
    or c.persona_name ~= talk.persona_name
    or not vim.deep_equal(c.turns, talk.turns)
  then
    c.operator_name, c.persona_name, c.turns = talk.operator_name, talk.persona_name, talk.turns
    history = history_lines(talk)
  end
  if history or not thinking or not c.core or c.core.endpoint ~= endpoint then
    c.live = nil
  end
  c.core = { endpoint = endpoint, closed = talk.status == "closed", thinking = thinking, pending = pending }
  c.queue = pending and queue_lines(talk) or empty
  header(c, core_state(thinking, pending, talk.status))
  render(c, history)
end

local function apply_live(c, live)
  local lines
  if live then
    local activity = live.stopping and "Stopping…" or live.activity
    local text = type(live.text) == "string" and live.text or ""
    if type(activity) == "string" and activity ~= "" then
      text = activity .. (text ~= "" and "\n\n" .. text or "")
    elseif text == "" and live.busy then
      text = "Working…"
    end
    lines = chat.lines_for(label(c.persona_name, "Assistant") .. " · live", text, "DiagnosticInfo")
  end
  c.live = lines
  render(c)
end

local kick, send

local function poll(c, view)
  if not enabled(c) then
    return disconnected(c, "Magi configuration changed")
  end
  c.polling = true
  local function finish()
    c.polling = false
    if c.submission or c.view ~= view then
      return kick(c)
    end
    if visible(c, view) then
      local timer
      timer = vim.defer_fn(function()
        if c.timer == timer then
          c.timer = nil
          kick(c)
        end
      end, c.core and c.core.thinking and 750 or 1500)
      c.timer = timer
    end
  end
  local function active()
    return visible(c, view) and enabled(c)
  end
  client.resolve(c.scope, function(endpoint, err)
    if not active() then
      return finish()
    elseif not endpoint then
      disconnected(c, err or "listener unavailable")
      return finish()
    elseif c.core and c.core.endpoint ~= endpoint then
      c.core, c.live = nil, nil
      header(c, "connecting to the new listener…")
      render(c)
    end
    client.request(endpoint, c.path .. "/core", nil, function(code, body)
      if not active() then
        return finish()
      end
      local talk = code == 200 and decode(body)
      if not client.current(endpoint) then
        disconnected(c, code and "listener changed" or failure(code, body))
      elseif code ~= 200 then
        disconnected(c, failure(code, body))
      elseif
        not talk
        or talk.id ~= c.id
        or (talk.status ~= "open" and talk.status ~= "closed")
        or type(talk.thinking) ~= "boolean"
        or not vim.islist(talk.turns)
      then
        disconnected(c, "invalid Magi /core response")
      else
        apply_core(c, endpoint, talk)
        if c.core.thinking then
          return client.request(endpoint, c.path .. "/live", nil, function(live_code, live_body)
            if active() then
              if not live_code or not client.current(endpoint) then
                disconnected(c, live_code and "listener changed" or failure(live_code, live_body))
              else
                -- A 204 clears only the temporary stream; /core owns the busy state.
                apply_live(c, live_code == 200 and decode(live_body) or nil)
              end
            end
            finish()
          end)
        end
      end
      finish()
    end)
  end)
end

kick = function(c)
  if c.polling or c.sending or not visible(c, c.view) then
    return
  end
  if c.submission then
    if c.submission.view == c.view then
      return send(c, c.submission)
    end
    c.submission = nil
  end
  if not c.timer then
    poll(c, c.view)
  end
end

local function cannot_send(c)
  if not c.core then
    return "Magi chat is not connected; wait for the transcript to refresh"
  elseif c.core.closed then
    return "Magi chat is closed"
  elseif c.core.pending and not c.core.thinking then
    return "resume or clear the queued draft in Magi Web before sending another message"
  end
end

send = function(c, draft)
  c.sending = true
  local function finish(message, refresh)
    c.submission, c.sending = nil, false
    if refresh then
      c.timer = nil
    end
    if message then
      notify(message)
    end
    kick(c)
  end
  if not enabled(c) or not visible(c, draft.view) then
    return finish(nil, true)
  end
  local blocked = cannot_send(c)
  if blocked then
    return finish(blocked, true)
  end
  client.resolve(c.scope, function(endpoint, err)
    if
      not visible(c, draft.view)
      or not enabled(c)
      or c.draft ~= draft.buf
      or not api.nvim_buf_is_loaded(draft.buf)
    then
      return finish(nil, true)
    elseif not endpoint then
      disconnected(c, err or "listener unavailable")
      return finish("not sent; Magi is disconnected", true)
    elseif endpoint ~= draft.endpoint or endpoint ~= c.core.endpoint or not client.current(endpoint) then
      disconnected(c, "listener changed; refreshing transcript…")
      return finish("not sent; wait for the transcript to refresh before retrying", true)
    end
    c.warning = nil
    header(c)
    client.request(endpoint, c.path .. "/say", { text = draft.text }, function(code, body, not_sent)
      local accepted = code == 202 and decode(body)
      local current = client.current(endpoint)
      if accepted and accepted.id == c.id and current then
        if
          c.draft == draft.buf
          and api.nvim_buf_is_loaded(draft.buf)
          and api.nvim_buf_get_changedtick(draft.buf) == draft.tick
        then
          api.nvim_buf_set_lines(draft.buf, 0, -1, false, {})
        end
      elseif not_sent then
        c.warning = "not sent; draft kept"
      elseif code and code >= 400 and code < 500 and code ~= 408 and current then
        c.warning = "send rejected (HTTP " .. code .. "); draft kept"
      else
        c.warning = "delivery not confirmed; check the conversation before retrying"
      end
      if c.view then
        if not code or not current then
          disconnected(c, code and "listener changed" or failure(code, body))
        else
          c.core = nil
          header(c, "refreshing…")
        end
      end
      finish(c.warning, true)
    end)
  end)
end

local function submit(c)
  if not enabled(c) or not visible(c, c.view) then
    return notify("Magi chat is not visible in this tab")
  elseif c.submission then
    return notify("waiting for the previous send")
  end
  local blocked = cannot_send(c)
  if blocked then
    return notify(blocked)
  end
  local text = table.concat(api.nvim_buf_get_lines(c.draft, 0, -1, false), "\n")
  if text:find("%S") then
    c.submission = {
      text = text,
      buf = c.draft,
      tick = api.nvim_buf_get_changedtick(c.draft),
      view = c.view,
      endpoint = c.core.endpoint,
    }
    c.timer = nil
    kick(c)
  end
end

local function hide()
  chat.hide_win(api.nvim_get_current_win())
end

local function sync(c)
  local tab = api.nvim_get_current_tabpage()
  if visible_in(c.buf, tab) then
    if not c.view then
      c.view = { tab = tab }
      c.core, c.live = nil, nil
      header(c, "connecting…")
      render(c)
    end
    kick(c)
  else
    c.view, c.timer = nil, nil
  end
  if c.draft then
    for _, win in ipairs(vim.fn.win_findbuf(c.draft)) do
      if api.nvim_win_is_valid(win) and not visible_in(c.buf, api.nvim_win_get_tabpage(win)) then
        chat.hide_win(win)
      end
    end
  end
end

local sync_scheduled = false
api.nvim_create_autocmd({ "TabEnter", "BufEnter", "BufWinEnter", "BufWinLeave", "WinClosed" }, {
  callback = function()
    if not sync_scheduled and next(transcripts) then
      sync_scheduled = true
      vim.schedule(function()
        sync_scheduled = false
        for _, c in pairs(transcripts) do
          sync(c)
        end
      end)
    end
  end,
})
api.nvim_create_autocmd("TabLeave", {
  callback = function()
    for _, c in pairs(transcripts) do
      c.view, c.timer = nil, nil
    end
  end,
})

function M.open_browser(scope, id, active)
  if not scope or client.scope(omp.config) ~= scope then
    return notify("Magi configuration changed")
  end
  client.resolve(scope, function(endpoint, err)
    if not active() or client.scope(omp.config) ~= scope then
      return
    end
    if not endpoint or not client.current(endpoint) then
      return notify(err or "Magi web listener changed")
    end
    chat.open_browser(endpoint.url .. "/#/chat/" .. vim.uri_encode(id, "rfc2396"))
  end)
end

local function new_chat(scope, row, scoped)
  local c = {
    buf = chat.scratch("omp-magi"),
    scope = scope,
    id = row.id,
    path = "/api/talks/" .. vim.uri_encode(row.id, "rfc2396"),
    title = one_line(row.title),
    history = empty,
    tail = empty,
    queue = empty,
    state = "connecting…",
  }
  scoped[row.id] = c
  transcripts[c.buf] = c
  vim.b[c.buf].omp_transcript = true
  api.nvim_buf_set_lines(c.buf, 0, -1, false, { "", "" })
  header(c)

  function c.ensure_draft()
    if c.draft and api.nvim_buf_is_loaded(c.draft) then
      return
    end
    if c.draft and api.nvim_buf_is_valid(c.draft) then
      api.nvim_buf_delete(c.draft, { force = true })
    end
    c.draft = chat.scratch("omp-magi-prompt")
    vim.b[c.draft].omp_prompt_for = c.buf
    local function save()
      submit(c)
    end
    api.nvim_buf_create_user_command(c.draft, "OmpMagiSend", save, {})
    if omp.config.keymaps then
      vim.keymap.set("n", "<CR>", save, { buffer = c.draft })
      vim.keymap.set({ "n", "i" }, "<C-s>", save, { buffer = c.draft })
      vim.keymap.set("n", "q", hide, { buffer = c.draft })
    end
  end
  local function prompt()
    chat.show_prompt(c)
  end
  api.nvim_buf_create_user_command(c.buf, "OmpMagiPrompt", prompt, {})
  chat.bind_transcript_browser(c.buf, function()
    M.open_browser(c.scope, c.id, function()
      return api.nvim_get_current_buf() == c.buf
    end)
  end)
  if omp.config.keymaps then
    vim.keymap.set("n", "<CR>", prompt, { buffer = c.buf })
    vim.keymap.set("n", "q", hide, { buffer = c.buf })
  end
  api.nvim_create_autocmd({ "BufUnload", "BufWipeout" }, {
    buffer = c.buf,
    once = true,
    callback = function()
      c.view, c.timer = nil, nil
      transcripts[c.buf] = nil
      scoped[c.id] = nil
      if not next(scoped) then
        chats[scope] = nil
      end
      vim.schedule(function()
        if api.nvim_buf_is_valid(c.buf) and not api.nvim_buf_is_loaded(c.buf) then
          api.nvim_buf_delete(c.buf, { force = true })
        end
        if c.draft and api.nvim_buf_is_valid(c.draft) then
          api.nvim_buf_delete(c.draft, { force = true })
        end
      end)
    end,
  })
  return c
end

function M.open(scope, row)
  local scoped = chats[scope]
  if not scoped then
    scoped = {}
    chats[scope] = scoped
  end
  local c = scoped[row.id] or new_chat(scope, row, scoped)
  c.title = one_line(row.title)
  header(c)
  local win = visible_in(c.buf, api.nvim_get_current_tabpage())
  if win then
    api.nvim_set_current_win(win)
  else
    omp.open_window()
    api.nvim_win_set_buf(0, c.buf)
    api.nvim_win_set_cursor(0, { api.nvim_buf_line_count(c.buf), 0 })
  end
  sync(c)
end

return M
