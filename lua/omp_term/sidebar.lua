local M = {}
local api = vim.api
local uv = vim.uv
local console = require("omp_term.console")
local sessions = require("omp_term.sessions")
local attach = require("omp_term.attach")
local focus = require("omp_term.focus")
local notes = require("omp_term.notes")
local views = {}
local history = {}
local leased = {}
local HISTORY_INTERVAL = 10000
local MAGI_INTERVAL = 5000
local magi_pending = false
local SLOW_POLL = 2000
local history_due, poll_due = 0, 0
local scanning, manual_view
local active_paths = {}
local local_sessions = {}
local local_dirty, local_pending = true, false
local active, generation = nil, 0
local timer, armed
local queued, queued_draw_view = false, nil
local request_reconcile, visible
local redraw = true
local status_pending, manual_poll_view = false, nil
local backoff = 1
-- Sessions published at the last poll, and whether that poll worked.
local published_hosts, published_known = {}, false
-- instanceId -> status in the last successful poll (nil before the first one), and when a turn was seen to end.
local statuses, finished = nil, {}
local detached_visits = {}
local jump_pending = false
local poll_waiters = {}
local status_hl = {
  ["input required"] = "DiagnosticWarn",
  busy = "DiagnosticInfo",
  idle = "DiagnosticOk",
  unknown = "Comment",
}
local magi_status_hl = {
  needs_owner = "DiagnosticWarn",
  needs_attention = "DiagnosticError",
  on_hold = "DiagnosticHint",
  working = "DiagnosticInfo",
  completed = "DiagnosticOk",
  idle = "DiagnosticOk",
}
local magi_groups = { "Needs you", "Active", "Done" }
-- Any other status is listed under Active, so a chat is never folded away by mistake.
local magi_group_of = {
  needs_owner = "Needs you",
  on_hold = "Needs you",
  needs_attention = "Needs you",
  completed = "Done",
  closed = "Done",
}
local ns = api.nvim_create_namespace("omp_term_sessions")

-- nvim_get_proc costs about 0.1 s per call on Windows, and a live process keeps its parent: published pid -> its
-- ancestors, each with the number of steps up to it, as far as they are known. Kept only for pids omp still publishes,
-- so a pid reused after its process ended starts over.
local ancestry = {}
-- missing: not asked for since the last poll; awaited: asked for, the answer may still be on its way.
local parents, requested_pids, missing_parents, awaited_parents = {}, {}, {}, {}
local ancestry_pending
local ancestry_waiters = {}

local function update_status(res)
  published_hosts, published_known = {}, false
  parents, requested_pids = {}, {}
  if res.code ~= 0 then
    return false
  end
  local ok, data = pcall(vim.json.decode, res.stdout)
  if not ok or type(data) ~= "table" or not vim.islist(data.hosts) then
    return false
  end
  published_hosts = attach.hosts(data)
  local pids = {}
  for _, h in ipairs(published_hosts) do
    if type(h.pid) == "number" then
      pids[h.pid] = true
    end
  end
  for pid in pairs(ancestry) do
    if not pids[pid] then
      ancestry[pid] = nil
    end
  end
  published_known = true
  return true
end

--- How many steps above a published process its ancestor is; nil when it is not one, or not known to be.
local function distance(pid, root)
  local chain = ancestry[pid]
  if not chain then
    chain = { steps = { [pid] = 0 }, top = pid, complete = false }
    ancestry[pid] = chain
  end
  -- Keep all there is, not only the way to this root: `parents` lasts until the next poll.
  local parent = parents[tostring(chain.top)]
  while parent and not chain.complete do
    if parent <= 0 or chain.steps[parent] then
      chain.complete = true
    else
      chain.steps[parent] = chain.steps[chain.top] + 1
      chain.top = parent
      parent = parents[tostring(parent)]
    end
  end
  if not chain.steps[root] and not chain.complete then
    if requested_pids[pid] then
      awaited_parents[pid] = true
    else
      missing_parents[pid] = true
    end
  end
  return chain.steps[root]
end

local function descendant(pid, root)
  return distance(pid, root) ~= nil
end

--- The session of the omp a console started as `pid`. omp runs as the direct child of its own launcher and publishes
--- that child. This goes before the session ID: an omp started inside the session inherits its terminal identifier and
--- takes over the breadcrumb the ID is read from.
local function launched(pid)
  for _, h in ipairs(published_hosts) do
    if h.pid == pid then
      return nil
    end
  end
  local child
  for _, h in ipairs(published_hosts) do
    if type(h.pid) == "number" and distance(h.pid, pid) == 1 then
      if child then
        return nil
      end
      child = h
    end
  end
  return child
end

local function published(item)
  local c = item.console
  local host = item.host or (c and c.host)
  local pid
  if host then
    pid = host.omp_pid or host.pid
  elseif c then
    local ok, result = pcall(vim.fn.jobpid, c.job)
    if ok and result > 0 then
      pid = result
    end
  end
  return pid and (launched(pid) or attach.find_host(published_hosts, pid, item.session and item.session.id, descendant))
    or nil
end

--- Whether a published session that matches no process here may still be one of ours: its ancestors could not be read.
local function unverified(h)
  local chain = ancestry[h.pid]
  return chain ~= nil and not chain.complete
end

local function status(h)
  return h
      and (h.inputRequired == true and "input required" or (h.busy == true and "busy" or (h.busy == false and "idle" or "unknown")))
    or "unknown"
end

--- Sessions that began to wait for the user since the last successful poll. The first poll only sets the baseline.
local function observe()
  local previous, events = statuses, {}
  statuses = {}
  for _, h in ipairs(published_hosts) do
    local id, state = h.instanceId, status(h)
    local before = previous and previous[id]
    statuses[id] = state
    if state ~= "idle" then
      finished[id] = nil
      if state == "input required" and previous and before ~= state then
        events[#events + 1] = h
      end
    elseif before == "busy" or before == "input required" then
      finished[id] = math.floor(uv.hrtime() / 1e6)
      events[#events + 1] = h
    end
  end
  for id in pairs(finished) do
    if not statuses[id] then
      finished[id] = nil
    end
  end
  return events
end

local function local_items()
  local items, shown = {}, {}
  for _, c in ipairs(console.list()) do
    if c.host then
      shown[c.host.id] = true
    end
    items[#items + 1] = { key = c.buf, console = c }
  end
  for _, h in ipairs(require("omp_term.host").list()) do
    if not shown[h.id] then
      items[#items + 1] = { key = h.id, host = h }
      shown[h.id] = true
    end
  end
  for id in pairs(detached_visits) do
    if not shown[id] then
      detached_visits[id] = nil
    end
  end
  return items
end

--- Prefer the local console/host for a published process; never match processes by title.
local function running(items)
  local list, paths, ids = {}, {}, {}
  local matched = {}
  local by_session, replicas = {}, {}
  for _, h in ipairs(published_hosts) do
    if type(h.sessionId) == "string" and h.sessionId ~= "" then
      by_session[h.sessionId] = by_session[h.sessionId] == nil and h or false
    end
  end
  local function add(item)
    local h = published(item)
    local s = item.session
    -- The process tells which session it runs; its breadcrumb can name one of an omp that was started inside it.
    if h and s and s.id and type(h.sessionId) == "string" and h.sessionId ~= "" and h.sessionId ~= s.id then
      s, item.session = nil, nil
    end
    if s then
      paths[sessions.path_key(s.path)] = item
      if s.id then
        ids[s.id] = true
      end
    end
    if not h and s and s.collab_parent then
      h = by_session[s.collab_parent] or nil
      if h then
        item.replica = true
        replicas[h.instanceId] = true
      end
    end
    item.collab = h
    if h then
      matched[h.instanceId] = true
      if type(h.sessionId) == "string" then
        ids[h.sessionId] = true
      end
    end
    list[#list + 1] = item
  end
  for _, item in ipairs(items) do
    item.session = local_sessions[item.key]
    add(item)
  end
  -- A Collab replica has its own lease/session id, but represents its published parent's conversation.
  -- Prefer an existing console, then a detachable replica, over reopening the original host.
  local preferred = {}
  local function priority(item)
    if item.console then
      return #vim.fn.win_findbuf(item.console.buf) > 0 and 4 or 3
    end
    return item.replica and 2 or 1
  end
  for _, item in ipairs(list) do
    local h = item.collab
    if h and replicas[h.instanceId] then
      local previous = preferred[h.instanceId]
      if not previous or priority(item) > priority(previous) then
        preferred[h.instanceId] = item
      end
    end
  end
  local count = 0
  for _, item in ipairs(list) do
    local winner = item.collab and preferred[item.collab.instanceId]
    if winner and winner ~= item then
      if item.session then
        paths[sessions.path_key(item.session.path)] = winner
      end
    else
      count = count + 1
      list[count] = item
    end
  end
  for i = #list, count + 1, -1 do
    list[i] = nil
  end
  for _, h in ipairs(published_hosts) do
    if not matched[h.instanceId] then
      list[#list + 1] = { key = "collab:" .. h.instanceId, collab = h }
      if type(h.sessionId) == "string" then
        ids[h.sessionId] = true
      end
    end
  end
  for _, s in ipairs(leased) do
    if not ids[s.id] and not paths[s.key] then
      list[#list + 1] = { key = s.path, session = s, external = true }
      ids[s.id] = true
    end
  end
  return list, paths, ids
end

local function project(cwd)
  return sessions.label(vim.fs.basename(vim.fs.normalize(cwd)))
end

---@return string name
---@return string cwd
local function describe(item)
  local c, s, h, collab = item.console, item.session, item.host, item.collab
  local cwd = (c and c.cwd) or (h and h.cwd) or (collab and collab.cwd) or s.cwd
  local name = s and s.name
    or (collab and type(collab.sessionName) == "string" and sessions.label(collab.sessionName))
    or (c and sessions.label(vim.b[c.buf].term_title))
    or ""
  if name == "" or name:sub(1, 7) == "term://" then
    name = project(cwd)
  end
  return name, cwd
end

--- The conversation a row stands for, so a note follows it between Running and History.
local function note_id(entry)
  local s, collab = entry.session, entry.collab
  if entry.magi_chat then
    return "magi:" .. entry.magi_chat.id
  end
  -- A Collab guest has a session of its own, but shows the published one.
  local id = s and (s.collab_parent or s.id) or (collab and collab.sessionId)
  return type(id) == "string" and id ~= "" and id or nil
end

--- Draw again once a directory whose repository was unknown has been looked up.
local function repo_found()
  redraw = true
  request_reconcile(visible())
end

--- Group items by repository, in the order the repositories first appear.
---@param cwd_of fun(item: table): string
local function by_repo(items, cwd_of)
  local groups, by_key, names = {}, {}, {}
  for _, item in ipairs(items) do
    local root = sessions.repo(cwd_of(item), repo_found)
    local key = sessions.path_key(root)
    local repo = by_key[key]
    if not repo then
      repo = { key = key, root = root, name = project(root), items = {} }
      by_key[key] = repo
      groups[#groups + 1] = repo
      names[repo.name] = (names[repo.name] or 0) + 1
    end
    repo.items[#repo.items + 1] = item
  end
  for _, repo in ipairs(groups) do
    if names[repo.name] > 1 then
      repo.name = project(vim.fs.dirname(repo.root)) .. "/" .. repo.name
    end
  end
  return groups
end

--- Fold each group. Replacing the lines drops the folds, so `view.open` carries their state over.
local function fold(view, folds)
  for _, group in ipairs(folds) do
    vim.cmd(("%d,%dfold"):format(group.first, group.last))
    if view.open[group.key] then
      vim.cmd(group.first .. "foldopen")
    end
  end
end

--- The cursor line, or the visible header when that line is hidden in a closed fold.
local function cursor_line(view)
  return api.nvim_win_call(view.win, function()
    local line = vim.fn.line(".")
    local header = vim.fn.foldclosed(line)
    return header == -1 and line or header
  end)
end

local function remember_folds(view)
  -- With 'foldenable' off, as some plugins do during a search, every fold looks open.
  if not vim.wo.foldenable then
    return
  end
  for _, group in ipairs(view.folds or {}) do
    view.open[group.key] = vim.fn.foldclosed(group.first) == -1
  end
end

local function render(view, list, paths, ids)
  local lines, entries, headings, highlights, folds, corrected = {}, {}, {}, {}, {}, {}
  local note_for = notes.reader()
  local function highlight(line, col, text, group)
    highlights[#highlights + 1] = { line = line, col = col, end_col = col + #text, hl_group = group }
  end
  local function heading(text, group)
    lines[#lines + 1] = text
    headings[#headings + 1] = { line = #lines - 1, hl_group = group or "Title" }
  end
  local function row(entry, icon, name, detail)
    local note = note_for(note_id(entry)) or {}
    if note.mark then
      highlight(#lines, #icon + 1, "★", "DiagnosticWarn")
      name = "★ " .. name
    end
    lines[#lines + 1] = icon .. " " .. name
    entries[#lines] = entry
    lines[#lines + 1] = "  " .. detail
    entries[#lines] = entry
    if note.text then
      local text = "» " .. sessions.label(note.text)
      highlight(#lines, 2, text, "OmpSessionsNote")
      lines[#lines + 1] = "  " .. text
      entries[#lines] = entry
    end
    return note.mark
  end
  --- The header also tells what a closed fold hides: marks, and the most urgent state.
  ---@param draw fun(item: table): boolean?, string? draws the rows of an item; returns its mark and state
  local function group(key, name, items, draw)
    heading("", "Directory")
    local header = #lines
    entries[header] = { key = key, header = true }
    local marked, state
    for _, item in ipairs(items) do
      local mark, item_state = draw(item)
      marked = marked or mark
      if item_state == "input required" or (item_state == "busy" and not state) then
        state = item_state
      end
    end
    local text = ("%s (%d)"):format(name, #items)
    if marked then
      text = text .. " ★"
      highlight(header - 1, #text - #"★", "★", "DiagnosticWarn")
    end
    if state then
      text = text .. " · " .. state
      highlight(header - 1, #text - #state, state, status_hl[state])
    end
    lines[header] = text
    folds[#folds + 1] = { key = key, first = header, last = #lines }
  end
  local function tree(section, items, cwd_of, draw)
    local current, known
    for _, repo in ipairs(by_repo(items, cwd_of)) do
      local key = section .. ":" .. repo.key
      if not current then
        current, known = sessions.repo(view.cwd, repo_found)
        current = sessions.path_key(current)
      end
      -- A wrong guess, made before the current repository was known, gives way to the answer.
      local open = repo.key == current
      if view.open[key] == nil then
        view.open[key] = open
        if not known then
          view.guessed[key] = open
        end
      elseif known and view.guessed[key] ~= nil then
        if view.guessed[key] ~= open then
          corrected[key] = open
        end
        view.guessed[key] = nil
      end
      group(key, repo.name, repo.items, function(item)
        return draw(item, repo)
      end)
    end
  end
  --- Name the directory only where it says more than the repository, as a worktree does.
  local function place(cwd, repo)
    return sessions.path_key(cwd) ~= repo.key and project(cwd) or nil
  end
  local function item_cwd(item)
    local _, cwd = describe(item)
    return item.session and item.session.cwd or cwd
  end
  heading("OMP SESSIONS")
  heading("Running")
  tree("running", list, item_cwd, function(item, repo)
    local c, h, collab = item.console, item.host, item.collab
    local shown = false
    if c then
      for _, win in ipairs(api.nvim_tabpage_list_wins(view.tab)) do
        if win ~= c.height_win and api.nvim_win_get_buf(win) == c.buf then
          shown = true
          break
        end
      end
    end
    local name = describe(item)
    local state = status(collab)
    local visibility = c and (shown and "shown" or "hidden")
      or (h and "detached")
      or (collab and "collab" or "external")
    highlight(#lines + 1, 2, state, status_hl[state])
    local where = place(item_cwd(item), repo)
    return row(item, "●", name, state .. " · " .. visibility .. (where and " · " .. where or "")), state
  end)
  if #list == 0 then
    lines[#lines + 1] = "  (none)"
  end
  local magi = view.magi
  if magi then
    lines[#lines + 1] = ""
    heading("Magi Chats")
    if magi.error then
      local message = sessions.label(magi.error)
      highlight(#lines, 2, message, "DiagnosticError")
      lines[#lines + 1] = "  " .. message
    end
    local seen, chats = {}, {}
    for _, page in ipairs({ magi.head or {}, magi.history }) do
      for _, chat in ipairs(page) do
        if not seen[chat.id] then
          seen[chat.id] = true
          local name = magi_group_of[chat.status_kind] or "Active"
          chats[name] = chats[name] or {}
          table.insert(chats[name], chat)
        end
      end
    end
    for _, name in ipairs(magi_groups) do
      if chats[name] then
        local key = "magi-group:" .. name
        if view.open[key] == nil then
          view.open[key] = name ~= "Done"
        end
        group(key, name, chats[name], function(chat)
          local prefix = sessions.label(chat.repo) .. " · "
          local reason = sessions.label(chat.reason)
          highlight(#lines + 1, 2 + #prefix, chat.status, magi_status_hl[chat.status_kind] or "Comment")
          return row(
            { key = "magi-chat:" .. chat.id, magi_chat = chat },
            "◇",
            sessions.label(chat.title),
            prefix .. chat.status .. (reason ~= "" and " · " .. reason or "")
          )
        end)
      end
    end
    if not next(seen) and not magi.error then
      lines[#lines + 1] = magi.head and "  (none)" or "  (loading…)"
    end
    if magi.next then
      lines[#lines + 1] = "  Older Magi chats…"
      entries[#lines] = { key = "magi:older", magi_more = true }
    end
  end
  lines[#lines + 1] = ""
  heading("History")
  local saved = {}
  for _, s in ipairs(history) do
    if not paths[s.key] and not ids[s.id] then
      saved[#saved + 1] = { key = s.path, session = s }
    end
  end
  tree("history", saved, item_cwd, function(item, repo)
    local s = item.session
    local where = place(s.cwd, repo)
    return row(item, "○", s.name, (where and where .. " · " or "") .. os.date("%m-%d %H:%M", s.modified))
  end)
  if #saved == 0 then
    lines[#lines + 1] = scanning and "  (loading…)" or "  (none)"
  end
  local cursor = cursor_line(view)
  local previous = view.entries and view.entries[cursor]
  view.entries = entries
  local changed = next(corrected) ~= nil or not vim.deep_equal(view.lines, lines)
  if changed then
    view.lines = lines
    api.nvim_win_call(view.win, function()
      remember_folds(view)
      for key, open in pairs(corrected) do
        view.open[key] = open
      end
      vim.bo[view.buf].modifiable = true
      api.nvim_buf_set_lines(view.buf, 0, -1, false, lines)
      vim.bo[view.buf].modifiable = false
      vim.cmd("normal! zE")
      fold(view, folds)
    end)
    view.folds = folds
  end
  if changed or not vim.deep_equal(view.highlights, highlights) then
    view.highlights = highlights
    api.nvim_buf_clear_namespace(view.buf, ns, 0, -1)
    for _, line in ipairs(headings) do
      api.nvim_buf_set_extmark(view.buf, ns, line.line, 0, { line_hl_group = line.hl_group })
    end
    for _, mark in ipairs(highlights) do
      api.nvim_buf_set_extmark(view.buf, ns, mark.line, mark.col, { end_col = mark.end_col, hl_group = mark.hl_group })
    end
  end
  local target = math.min(cursor, #lines)
  if previous and (not entries[target] or entries[target].key ~= previous.key) then
    target = 1
    for i = 1, #lines do
      if entries[i] and entries[i].key == previous.key then
        target = i
        break
      end
    end
  end
  if changed or target ~= cursor then
    api.nvim_win_set_cursor(view.win, { target, 0 })
  end
end

local function valid(view)
  return api.nvim_win_is_valid(view.win) and api.nvim_win_get_buf(view.win) == view.buf
end

visible = function()
  local view = views[api.nvim_get_current_tabpage()]
  return view and valid(view) and view or nil
end

local function now()
  return math.floor(uv.hrtime() / 1e6)
end

local function disarm()
  if armed then
    armed = nil
    timer:stop()
  end
end

local function activate(view)
  if active ~= view then
    active = view
    generation = generation + 1
    redraw = true
    disarm()
  end
end

local reconcile, attend

--- Keep polling without a visible sidebar or focus, to report sessions that start waiting.
local function watching()
  return require("omp_term").config.notify == true
end

request_reconcile = function(draw_view)
  if draw_view and visible() == draw_view then
    queued_draw_view = draw_view
  end
  if not queued then
    queued = true
    vim.schedule(function()
      local requested_view = queued_draw_view
      queued, queued_draw_view = false, nil
      reconcile(requested_view)
    end)
  end
end

local function resolve_ancestry(view)
  if ancestry_pending or not next(missing_parents) then
    return
  end
  local wanted = vim.tbl_keys(missing_parents)
  for _, pid in ipairs(wanted) do
    requested_pids[pid] = true
  end
  ancestry_pending = true
  local worker = api.nvim_get_runtime_file("lua/omp_term/ancestry_worker.lua", false)[1]
  local ok = pcall(
    vim.system,
    { vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-l", worker },
    { text = true, stdin = vim.json.encode(wanted), timeout = 10000 },
    function(res)
      vim.schedule(function()
        ancestry_pending = false
        -- Keep the answer even when a poll came in meanwhile: a lookup can outlast the poll interval, and dropping it
        -- then would ask again after every poll, so :OmpNext and :OmpSave would never get their match. The pids count
        -- as asked for until the next poll.
        if res.code == 0 then
          local decoded, result = pcall(vim.json.decode, res.stdout)
          if decoded and type(result) == "table" then
            for pid, parent in pairs(result) do
              parents[pid] = parent
            end
          end
        end
        for _, pid in ipairs(wanted) do
          requested_pids[pid] = true
        end
        redraw = true
        request_reconcile(view)
        local waiters = ancestry_waiters
        ancestry_waiters = {}
        for _, waiter in ipairs(waiters) do
          waiter()
        end
      end)
    end
  )
  if not ok then
    ancestry_pending = false
  end
end

--- Match the published sessions with this editor's consoles and hosts, with or without a sidebar.
---@param callback fun(list: table[], items: table[]) `items` are the consoles and hosts alone, all of them
local function locate(callback)
  local function match()
    missing_parents, awaited_parents = {}, {}
    local items = local_items()
    local list = running(items)
    if next(missing_parents) or next(awaited_parents) then
      -- Each poll asks for a pid once, so this ends even if its parents stay unknown. A lookup already in flight,
      -- started by the sidebar or another match, may carry the answer: wait for it too.
      resolve_ancestry()
      if ancestry_pending then
        ancestry_waiters[#ancestry_waiters + 1] = match
        return
      end
    end
    callback(list, items)
  end
  sessions.resolve_active(local_items(), function(result)
    local_sessions = result or local_sessions
    match()
  end)
end

local function resolve_local(view, items, manual)
  local_dirty = false
  if #items == 0 then
    local_sessions = {}
    return
  end
  local epoch = generation
  local_pending = true
  sessions.resolve_active(items, function(result)
    local_pending = false
    if result then
      local_sessions = result
    else
      local_dirty = true
    end
    redraw = true
    request_reconcile(manual and result and view or nil)
  end, function()
    return visible() == view and (manual or (focus.focused and generation == epoch))
  end)
end

local function arm(due)
  if armed and armed.due == due then
    return
  end
  disarm()
  if not due then
    return
  end
  timer = timer or assert(uv.new_timer())
  local token = { due = due }
  armed = token
  timer:start(
    math.min(2147483647, math.max(0, due - now())),
    0,
    vim.schedule_wrap(function()
      if armed == token then
        armed = nil
        reconcile()
      end
    end)
  )
end

local function poll()
  local omp = require("omp_term")
  local started = now()
  status_pending = true
  local function complete(res, finished)
    status_pending = false
    local ok = update_status(res)
    local events = ok and observe() or {}
    local jumping = jump_pending
    jump_pending = false
    backoff = ok and finished - started < SLOW_POLL and 1 or math.min(backoff * 2, 8)
    poll_due = finished + omp.config.sessions_poll_interval * backoff
    local_dirty, redraw = true, true
    request_reconcile(manual_poll_view)
    manual_poll_view = nil
    if jumping and not ok then
      vim.notify("omp: could not check which sessions are waiting", vim.log.levels.WARN)
    elseif jumping or (#events > 0 and watching()) then
      locate(function(list)
        attend(list, events, jumping)
      end)
    end
    local waiters = poll_waiters
    poll_waiters = {}
    for _, waiter in ipairs(waiters) do
      waiter()
    end
  end
  local ok = pcall(vim.system, { omp.exe(), "collab", "list", "--json" }, { text = true, timeout = 5000 }, function(res)
    local finished = now()
    vim.schedule(function()
      complete(res, finished)
    end)
  end)
  if not ok then
    complete({ code = -1 }, now())
  end
end

local function paths_changed(paths)
  for path in pairs(paths) do
    if not active_paths[path] then
      return true
    end
  end
  for path in pairs(active_paths) do
    if not paths[path] then
      return true
    end
  end
  return false
end

local function scan(view, paths, manual)
  local epoch = generation
  scanning = true
  history_due = now() + HISTORY_INTERVAL
  sessions.list(paths, function(result, live)
    scanning = false
    if result then
      history = result
      leased = live or {}
      if history_due ~= 0 then
        history_due = now() + HISTORY_INTERVAL
      end
      local_dirty = true
    else
      history_due = 0
    end
    redraw = true
    request_reconcile(manual and result and view or nil)
  end, function()
    return visible() == view and (manual or (focus.focused and generation == epoch))
  end)
end

local function magi_scope()
  local config = require("omp_term").config
  if config.magi == true or config.magi_url ~= nil then
    return require("omp_term.magi_client").scope(config)
  end
end

local function refresh_magi(view)
  local state, epoch = view.magi, generation
  local action = state.action
  state.action = nil
  magi_pending = true
  require("omp_term.magi_list").refresh(state, action, function()
    return visible() == view and generation == epoch and view.magi == state and magi_scope() == state.scope
  end, function()
    magi_pending = false
    state.due = now() + MAGI_INTERVAL
    redraw = true
    request_reconcile(view)
  end)
end

reconcile = function(draw_view)
  for tab, view in pairs(views) do
    if not view.opening_content and not valid(view) then
      views[tab] = nil
    end
  end
  local view = visible()
  activate(focus.focused and view or nil)
  if manual_view ~= view then
    manual_view = nil
  end
  local time = now()
  if not status_pending and (active or watching()) and poll_due <= time then
    poll()
  end
  if not active then
    arm(watching() and not status_pending and poll_due or nil)
  end
  if not view or (not active and not manual_view and view ~= draw_view) then
    return
  end
  local manual = manual_view ~= nil
  local scope = magi_scope()
  if scope ~= (view.magi and view.magi.scope) then
    view.magi = scope and { scope = scope, due = 0, history = {} } or nil
    redraw = true
  end
  local magi = view.magi
  if magi and not magi_pending and (magi.action or ((active or manual or draw_view == view) and magi.due <= time)) then
    refresh_magi(view)
  end
  local scan_due = not scanning and not local_pending and (manual or (active and history_due <= time))
  if redraw or scan_due then
    local items = local_items()
    if local_dirty and not local_pending and (active or manual) then
      resolve_local(view, items, manual)
    end
    missing_parents = {}
    local list, paths, ids = running(items)
    if active or manual then
      resolve_ancestry(manual and view or nil)
    end
    if paths_changed(paths) then
      history_due = 0
    end
    active_paths = paths
    if not scanning and not local_pending and (manual or (active and history_due <= time)) then
      manual_view = nil
      scan(view, paths, manual)
    end
    render(view, list, paths, ids)
    redraw = false
  end

  if active then
    local due = not status_pending and poll_due or nil
    if not scanning and not local_pending then
      due = due and math.min(due, history_due) or history_due
    end
    if magi and not magi_pending then
      due = due and math.min(due, magi.due) or magi.due
    end
    arm(due)
  end
end

local function manual_refresh(view)
  if visible() ~= view then
    return
  end
  -- Also render the response when this refresh shares an automatic poll already in flight.
  manual_poll_view = view
  if not status_pending then
    poll()
  end
  manual_view = view
  if view.magi and not magi_pending then
    view.magi.action = "reset"
  end
  local_dirty, redraw = true, true
  reconcile()
end

local group = api.nvim_create_augroup("omp_term_sidebar", { clear = true })
-- Linked to a diagnostic group because monochrome colorschemes such as quiet still color those. Linked again on
-- ColorScheme: `:hi clear` drops the link when the group had a definition of its own the first time.
local function link_note()
  api.nvim_set_hl(0, "OmpSessionsNote", { default = true, link = "DiagnosticWarn" })
end
link_note()
api.nvim_create_autocmd("ColorScheme", { group = group, callback = link_note })
api.nvim_create_autocmd({ "FocusLost", "FocusGained" }, {
  group = group,
  callback = function(ev)
    if ev.event == "FocusLost" then
      activate(nil)
    end
    if watching() or (ev.event == "FocusGained" and next(views)) then
      request_reconcile()
    end
  end,
})
api.nvim_create_autocmd("TabLeave", {
  group = group,
  callback = function()
    activate(nil)
    manual_view = nil
  end,
})
api.nvim_create_autocmd({ "TabEnter", "WinClosed", "BufWinEnter", "BufWinLeave", "BufEnter" }, {
  group = group,
  callback = function(ev)
    if next(views) then
      if ev.event == "BufEnter" then
        local view = visible()
        redraw = redraw or (view ~= nil and ev.buf == view.buf)
      end
      request_reconcile()
    end
  end,
})

local function current_console()
  local buf = api.nvim_get_current_buf()
  return console.get(buf) or console.get(vim.b[buf].omp_console)
end

api.nvim_create_autocmd({ "BufEnter", "BufLeave" }, {
  group = group,
  callback = function()
    local c = current_console()
    if c then
      c.visited = now()
    end
  end,
})

--- Remember the last visit to a persistent session after its console buffer is gone.
function M.detached(c)
  local visited = current_console() == c and now() or c.visited
  if visited then
    detached_visits[c.host.id] = visited
  end
end

local function from_sidebar(view)
  local origin = view.origin
  if api.nvim_win_is_valid(origin) and api.nvim_win_get_tabpage(origin) == view.tab then
    api.nvim_set_current_win(origin)
    return
  end
  for _, win in ipairs(api.nvim_tabpage_list_wins(view.tab)) do
    if win ~= view.win and api.nvim_win_get_config(win).relative == "" then
      api.nvim_set_current_win(win)
      return
    end
  end
  api.nvim_set_current_win(view.win)
end

--- Show a running session in a console.
local function show(item)
  local c = item.console
  if c and (console.get(c.buf) ~= c or not api.nvim_buf_is_valid(c.buf)) then
    return
  end
  local view = visible()
  if view and api.nvim_get_current_win() == view.win then
    from_sidebar(view)
  end
  local id = item.collab and item.collab.instanceId
  local ended = id and finished[id]
  local function opened(opened_console)
    if ended and finished[id] == ended and current_console() == opened_console then
      finished[id] = nil
    end
  end
  if c then
    console.focus(c)
    opened(c)
  elseif item.host then
    console.reattach(item.host, nil, opened)
  else
    attach.join(item.collab, opened)
  end
end

--- The next session waiting for input after the current one, else one that finished and was not looked at since.
local function next_item(list)
  local here = current_console()
  local first = 1
  for i, item in ipairs(list) do
    if here and item.console == here then
      first = i + 1
    end
  end
  local done
  for i = 0, #list - 1 do
    local item = list[(first + i - 1) % #list + 1]
    local c, h = item.console, item.collab
    if h and not (c and c == here) then
      if status(h) == "input required" then
        return item
      end
      local ended = finished[h.instanceId]
      if not done and ended then
        local host = item.host or (c and c.host)
        local visited = (c and c.visited) or (host and detached_visits[host.id])
        if not visited or visited < ended then
          done = item
        end
      end
    end
  end
  return done
end

attend = function(list, events, jumping)
  local target = jumping and next_item(list)
  if target and not (target.console or target.host) and unverified(target.collab) then
    -- Joining a session of this editor would open a second copy of it.
    target = nil
    vim.notify("omp: could not check whether the waiting session is already open here", vim.log.levels.WARN)
  elseif target then
    show(target)
  elseif jumping then
    vim.notify("omp: no other session is waiting", vim.log.levels.INFO)
  end
  if not watching() then
    return
  end
  local here = focus.focused and current_console() or nil
  for _, h in ipairs(events) do
    -- A poll that failed in the meantime leaves no published session to match; report the change all the same.
    local item = { collab = h }
    for _, candidate in ipairs(list) do
      if candidate.collab and candidate.collab.instanceId == h.instanceId then
        item = candidate
        break
      end
    end
    if item ~= target and not (here and item.console == here) then
      local input = status(h) == "input required"
      local timeout = require("omp_term").config.notify_timeout[input and "input" or "finished"]
      vim.notify(
        ("omp: %s %s"):format(describe(item), input and "needs your input" or "finished"),
        input and vim.log.levels.WARN or vim.log.levels.INFO,
        timeout and { timeout = timeout } or nil
      )
    end
  end
end

local function reset_window_options()
  vim.cmd("setlocal winfixwidth< number< relativenumber< signcolumn< wrap< cursorline< statuscolumn<")
  vim.cmd("setlocal foldenable< foldmethod< foldminlines< foldtext< foldcolumn< fillchars< winhighlight<")
end

-- 'fillchars' takes only single-cell characters, and setcellwidths() can widen any glyph. The preferred ones do not
-- depend on 'ambiwidth', which could not be changed while the sidebar is open otherwise.
local function fill_char(glyph, fallback)
  return vim.fn.strdisplaywidth(glyph) == 1 and glyph or fallback
end

local function set_sidebar_window_options(win)
  -- Local values only: the window's global ones apply to whatever buffer it or its splits show next.
  local opts = vim.wo[win][0]
  opts.winfixwidth = true
  opts.number = false
  opts.relativenumber = false
  opts.signcolumn = "no"
  opts.wrap = false
  opts.cursorline = true
  -- A custom column would hide the fold column, which shows the tree.
  opts.statuscolumn = ""
  opts.foldenable = true
  opts.foldmethod = "manual"
  opts.foldminlines = 1
  opts.foldtext = ""
  opts.foldcolumn = "2"
  opts.fillchars = ("foldopen:%s,foldclose:%s,foldsep:%s,fold: ,eob: "):format(
    fill_char("▾", "-"),
    fill_char("▸", "+"),
    fill_char("╎", "|")
  )
  opts.winhighlight = "Folded:Normal"
end

local function no_split_room(err)
  return tostring(err):find("E36:", 1, true) ~= nil
end

local function open_side_split(view)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  local ok, win = pcall(api.nvim_open_win, buf, true, { split = "right", win = view.win })
  if ok then
    api.nvim_win_set_width(view.win, require("omp_term").config.sessions_width)
  else
    api.nvim_buf_delete(buf, { force = true })
    if not no_split_room(win) then
      error(win, 0)
    end
    -- A narrow editor may still have room for a new tab, even if it cannot split.
    vim.cmd("tabnew")
  end
  reset_window_options()
end

local function restore_sidebar(side, saved)
  if not api.nvim_buf_is_valid(side.buf) then
    return
  end
  vim.bo[side.buf].bufhidden = saved.hidden
  if api.nvim_win_is_valid(side.win) then
    if api.nvim_win_get_buf(side.win) ~= side.buf then
      -- Bypass winfixbuf without abandoning edits made by the opener.
      api.nvim_win_call(side.win, function()
        vim.cmd("hide buffer! " .. side.buf)
      end)
      set_sidebar_window_options(side.win)
      api.nvim_win_set_cursor(side.win, saved.cursor)
    end
  elseif saved.hidden == "wipe" and #vim.fn.win_findbuf(side.buf) == 0 then
    api.nvim_buf_delete(side.buf, { force = true })
  end
end

function M.open_content(opener)
  if not next(views) then
    vim.cmd(opener)
    return
  end
  -- An opener can switch tabs and reuse the destination window. Keep sidebar
  -- buffers until it returns so even a compound opener runs to completion.
  local guarded = {}
  for _, side in pairs(views) do
    if valid(side) and not side.opening_content then
      guarded[side] = { hidden = vim.bo[side.buf].bufhidden, cursor = api.nvim_win_get_cursor(side.win) }
      side.opening_content = true
      vim.bo[side.buf].bufhidden = "hide"
    end
  end
  local opened, err = pcall(vim.cmd, opener)
  for side, saved in pairs(guarded) do
    local restored, restore_err = pcall(restore_sidebar, side, saved)
    side.opening_content = nil
    if opened and not restored then
      opened, err = false, restore_err
    end
  end

  if not opened then
    error(err, 0)
  end
  local dest = visible()
  if dest and api.nvim_get_current_win() == dest.win then
    open_side_split(dest)
  end
end

local function warn_external()
  vim.notify("omp: session is running in another client; publish it via collab to attach", vim.log.levels.WARN)
end

local function open_external(view, entry)
  local config = require("omp_term").config
  if not config.deck and not config.deck_url then
    return warn_external()
  end
  if view.opening then
    return
  end
  view.opening = true
  require("omp_term.deck").attach(config.deck_url, entry.session, function(show, err)
    view.opening = false
    if visible() ~= view or api.nvim_get_current_win() ~= view.win then
      return
    end
    local selected = view.entries[cursor_line(view)]
    if not selected or selected.key ~= entry.key then
      return
    end
    if show then
      from_sidebar(view)
      show()
    elseif err then
      vim.notify("omp-deck: " .. err, vim.log.levels.WARN)
    else
      warn_external()
    end
  end)
end

local function open_browser(view)
  local entry = view.entries[cursor_line(view)]
  local function active()
    if visible() ~= view or api.nvim_get_current_win() ~= view.win then
      return false
    end
    local selected = view.entries[cursor_line(view)]
    return selected and selected.key == entry.key
  end
  if entry and entry.magi_chat and view.magi then
    require("omp_term.magi_chat").open_browser(view.magi.scope, entry.magi_chat.id, active)
  elseif entry and entry.external then
    require("omp_term.deck").open_browser(entry.session, active)
  else
    vim.notify("omp: this row has no chat to open in the browser", vim.log.levels.WARN)
  end
end

--- Change the note of the row under the cursor.
---@param change fun(id: string, done: fun())
local function annotate(view, change)
  local entry = view.entries[cursor_line(view)]
  local id = entry and note_id(entry)
  if not id then
    return vim.notify("omp: this row has no saved session to put a note on", vim.log.levels.WARN)
  end
  change(id, function()
    redraw = true
    request_reconcile(view)
  end)
end

local function edit_note(id, done)
  local note = notes.reader()(id) or {}
  vim.ui.input({ prompt = "Note: ", default = note.text or "" }, function(text)
    if text then
      notes.set_text(id, sessions.label(text))
      done()
    end
  end)
end

local function toggle_mark(id, done)
  notes.toggle_mark(id)
  done()
end

local function open_row(view)
  local entry = view.entries[cursor_line(view)]
  if not entry then
    return
  end
  if entry.header then
    vim.cmd("normal! za")
    return
  end
  if entry.magi_chat then
    local scope = magi_scope()
    if view.magi and scope == view.magi.scope then
      from_sidebar(view)
      require("omp_term.magi_chat").open(scope, entry.magi_chat)
    end
  elseif entry.magi_more then
    if view.magi and not magi_pending then
      view.magi.action = "more"
      request_reconcile(view)
    end
  elseif entry.console or entry.host or entry.collab then
    show(entry)
  elseif entry.external then
    open_external(view, entry)
  else
    local s = entry.session
    local _, paths, ids = running(local_items())
    local item = paths[sessions.path_key(s.path)]
    if item and item.console then
      from_sidebar(view)
      console.focus(item.console)
    elseif item then
      from_sidebar(view)
      console.reattach(item.host)
    elseif ids[s.id] then
      vim.notify("omp: session is already running; select it under Running", vim.log.levels.WARN)
      manual_refresh(view)
    else
      if view.opening then
        return
      end
      view.opening = true
      sessions.lease({ s.id }, function(held, unknown)
        view.opening = false
        if
          views[view.tab] ~= view
          or api.nvim_get_current_tabpage() ~= view.tab
          or not api.nvim_win_is_valid(view.win)
          or api.nvim_win_get_buf(view.win) ~= view.buf
        then
          return
        end
        if not held or held[s.id] or unknown[s.id] then
          vim.notify("omp: session is running or ownership could not be checked; not resuming", vim.log.levels.WARN)
          M.changed()
        elseif vim.uv.fs_stat(s.path) then
          from_sidebar(view)
          local stat = vim.uv.fs_stat(s.cwd)
          require("omp_term").open({ "--resume", s.path }, true, stat and stat.type == "directory" and s.cwd or nil)
        else
          vim.notify("omp: session no longer exists", vim.log.levels.WARN)
          M.changed()
        end
      end)
    end
  end
  redraw = true
  request_reconcile()
end

function M.toggle()
  local tab = api.nvim_get_current_tabpage()
  local view = views[tab]
  if view and api.nvim_win_is_valid(view.win) and api.nvim_win_get_buf(view.win) == view.buf then
    if #api.nvim_tabpage_list_wins(tab) == 1 then
      api.nvim_win_call(view.win, function()
        vim.cmd("enew")
        reset_window_options()
      end)
    else
      api.nvim_win_close(view.win, false)
    end
    views[tab] = nil
    reconcile()
    return
  end
  local origin = api.nvim_get_current_win()
  local here = current_console()
  local cwd = here and here.cwd or vim.fn.getcwd()
  local config = require("omp_term").config
  vim.cmd("stopinsert")
  vim.cmd("topleft " .. config.sessions_width .. "vsplit")
  local win = api.nvim_get_current_win()
  local buf = api.nvim_create_buf(false, true)
  api.nvim_win_set_buf(win, buf)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "omp-sessions"
  vim.bo[buf].modifiable = false
  set_sidebar_window_options(win)
  view = { tab = tab, win = win, buf = buf, origin = origin, cwd = cwd, open = {}, guessed = {}, entries = {} }
  views[tab] = view
  local function map(key, callback, desc)
    -- Do not wait for longer global mappings such as `cs`.
    vim.keymap.set("n", key, callback, { buffer = buf, nowait = true, desc = "omp: " .. desc })
  end
  map("<CR>", function()
    open_row(view)
  end, "open session or fold repository")
  require("omp_term.chat_buffer").bind_browser(buf, function()
    open_browser(view)
  end)
  map("a", function()
    from_sidebar(view)
    require("omp_term").open({}, true)
  end, "new session")
  map("c", function()
    annotate(view, edit_note)
  end, "edit session note")
  map("x", function()
    annotate(view, toggle_mark)
  end, "toggle session mark")
  map("r", function()
    manual_refresh(view)
  end, "refresh sessions")
  map("q", M.toggle, "close sessions")
  local_dirty, redraw = true, true
  reconcile(view)
end

--- Jump to the next session waiting for the user.
function M.next_waiting()
  jump_pending = true
  if not status_pending then
    poll()
  end
end

--- Find out which session each console and persistent host runs. A published session tells it by its process; the
--- others are known by their breadcrumb only.
---@param callback fun(items: table[], checked: boolean) `checked` is false when published sessions could not be matched
function M.identify(callback)
  poll_waiters[#poll_waiters + 1] = function()
    locate(function(_, items)
      local ours = {}
      for _, item in ipairs(items) do
        -- A Collab guest shows a session that another process runs.
        if item.collab and not item.replica then
          ours[item.collab.instanceId] = true
        end
      end
      local checked = published_known
      for _, h in ipairs(published_hosts) do
        checked = checked and (ours[h.instanceId] or not unverified(h))
      end
      callback(items, checked)
    end)
  end
  if not status_pending then
    poll()
  end
end

--- Start polling for notifications.
function M.watch()
  request_reconcile()
end

function M.changed()
  history_due = 0
  local_dirty, redraw = true, true
  if next(views) then
    request_reconcile()
  end
end

return M
