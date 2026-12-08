local M = {}
local api = vim.api
local console = require("omp_term.console")
local sessions = require("omp_term.sessions")
local attach = require("omp_term.attach")
local views = {}
local history = {}
local leased = {}
local last_scan = 0
local history_ready = false
local scanning = false
local pending = false
local active_paths = {}
local timer_running = false
local status_pending = false
local published_hosts = {}
local status_hl = {
  ["input required"] = "DiagnosticWarn",
  busy = "DiagnosticInfo",
  idle = "DiagnosticOk",
  unknown = "Comment",
}
local ns = api.nvim_create_namespace("omp_term_sessions")

-- nvim_get_proc costs about 0.1 s per call on Windows, and a live process keeps its parent: published pid -> root
-- pid -> whether the first descends from the second. Kept only for pids omp still publishes, so a pid reused after
-- its process ended starts over.
local ancestry = {}

local function update_status(res)
  published_hosts = {}
  if res.code ~= 0 then
    return
  end
  local ok, data = pcall(vim.json.decode, res.stdout)
  if not ok or type(data) ~= "table" or type(data.hosts) ~= "table" then
    return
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
end

local function descendant(pid, root)
  local known = ancestry[pid]
  if known and known[root] ~= nil then
    return known[root]
  end
  local found = attach.descendant(pid, root)
  if found == nil then
    return false
  end
  ancestry[pid] = known or {}
  ancestry[pid][root] = found
  return found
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
  return attach.find_host(published_hosts, pid, item.session and item.session.id, descendant)
end

local function status(h)
  return h
      and (h.inputRequired == true and "input required" or (h.busy == true and "busy" or (h.busy == false and "idle" or "unknown")))
    or "unknown"
end

--- Prefer the local console/host for a published process; never match processes by title.
local function running()
  local list, paths, ids = {}, {}, {}
  local shown, matched = {}, {}
  local by_session, replicas = {}, {}
  for _, h in ipairs(published_hosts) do
    if type(h.sessionId) == "string" and h.sessionId ~= "" then
      by_session[h.sessionId] = by_session[h.sessionId] == nil and h or false
    end
  end
  local function add(item)
    local s = item.session
    if s then
      paths[sessions.path_key(s.path)] = item
      if s.id then
        ids[s.id] = true
      end
    end
    local h = published(item)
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
  for _, c in ipairs(console.list()) do
    if c.host then
      shown[c.host.id] = true
    end
    add({ key = c.buf, console = c, session = sessions.active(c) })
  end
  for _, h in ipairs(require("omp_term.host").list()) do
    if not shown[h.id] then
      local ok, session = pcall(sessions.active, { cmd = h.cmd, terminal_id = h.terminal_id })
      add({ key = h.id, host = h, session = ok and session or nil })
    end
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

local function render(view, list, paths, ids)
  local lines, entries, headings, states = {}, {}, {}, {}
  local function heading(text)
    lines[#lines + 1] = text
    headings[#headings + 1] = #lines - 1
  end
  local function row(entry, label, detail)
    lines[#lines + 1] = label
    entries[#lines] = entry
    lines[#lines + 1] = "  " .. detail
    entries[#lines] = entry
  end
  heading("OMP SESSIONS")
  heading("Running")
  for _, item in ipairs(list) do
    local c, s, h, collab = item.console, item.session, item.host, item.collab
    local shown = false
    if c then
      for _, win in ipairs(api.nvim_tabpage_list_wins(view.tab)) do
        if api.nvim_win_get_buf(win) == c.buf then
          shown = true
          break
        end
      end
    end
    local cwd = (c and c.cwd) or (h and h.cwd) or (collab and collab.cwd) or s.cwd
    local name = s and s.name
      or (collab and type(collab.sessionName) == "string" and sessions.label(collab.sessionName))
      or (c and sessions.label(vim.b[c.buf].term_title))
      or ""
    if name == "" or name:sub(1, 7) == "term://" then
      name = project(cwd)
    end
    local state = status(collab)
    local visibility = c and (shown and "shown" or "hidden")
      or (h and "detached")
      or (collab and "collab" or "external")
    states[#lines + 1] = state
    row(item, "● " .. name, state .. " · " .. visibility .. " · " .. project(s and s.cwd or cwd))
  end
  if #list == 0 then
    lines[#lines + 1] = "  (none)"
  end
  lines[#lines + 1] = ""
  heading(scanning and "History (refreshing…)" or "History")
  local count = 0
  for _, s in ipairs(history) do
    if not paths[s.key] and not ids[s.id] then
      row(
        { key = s.path, session = s },
        "○ " .. s.name,
        project(s.cwd) .. " · " .. os.date("%m-%d %H:%M", s.modified)
      )
      count = count + 1
    end
  end
  if count == 0 then
    lines[#lines + 1] = scanning and "  (loading…)" or "  (none)"
  end
  local cursor = api.nvim_win_get_cursor(view.win)
  local previous = view.entries and view.entries[cursor[1]]
  view.entries = entries
  local changed = not vim.deep_equal(view.lines, lines)
  if changed then
    view.lines = lines
    vim.bo[view.buf].modifiable = true
    api.nvim_buf_set_lines(view.buf, 0, -1, false, lines)
    vim.bo[view.buf].modifiable = false
    api.nvim_buf_clear_namespace(view.buf, ns, 0, -1)
    for _, line in ipairs(headings) do
      api.nvim_buf_set_extmark(view.buf, ns, line, 0, { line_hl_group = "Title" })
    end
    for line, state in pairs(states) do
      api.nvim_buf_set_extmark(view.buf, ns, line, 2, { end_col = 2 + #state, hl_group = status_hl[state] })
    end
  end
  local target = math.min(cursor[1], #lines)
  if previous and (not entries[target] or entries[target].key ~= previous.key) then
    target = 1
    for i = 1, #lines do
      if entries[i] and entries[i].key == previous.key then
        target = i
        break
      end
    end
  end
  if changed or target ~= cursor[1] then
    api.nvim_win_set_cursor(view.win, { target, 0 })
  end
end

local function refresh(scan, poll)
  for tab, view in pairs(views) do
    if not api.nvim_win_is_valid(view.win) or api.nvim_win_get_buf(view.win) ~= view.buf then
      views[tab] = nil
    end
  end
  if not next(views) then
    return
  end
  local list, paths, ids = running()
  if poll and not status_pending then
    status_pending = true
    local ok = pcall(vim.system, { require("omp_term").exe(), "collab", "list", "--json" }, {
      text = true,
      timeout = 5000,
    }, function(res)
      vim.schedule(function()
        status_pending = false
        update_status(res)
        refresh(false)
      end)
    end)
    if not ok then
      status_pending = false
      published_hosts = {}
    end
  end
  local changed = false
  for path in pairs(paths) do
    if not active_paths[path] then
      changed = true
      break
    end
  end
  if not changed then
    for path in pairs(active_paths) do
      if not paths[path] then
        changed = true
        break
      end
    end
  end
  active_paths = paths
  if scan or changed or (not history_ready and not scanning) then
    if scanning then
      pending = pending or scan or changed
    else
      scanning = true
      last_scan = vim.uv.now()
      sessions.list(paths, function(result, live)
        history = result
        leased = live or {}
        history_ready = true
        scanning = false
        local rescan = pending
        pending = false
        refresh(rescan)
      end)
    end
  end
  for _, view in pairs(views) do
    render(view, list, paths, ids)
  end
end

local function tick()
  refresh(not scanning and vim.uv.now() - last_scan >= 10000, true)
  if next(views) then
    vim.defer_fn(tick, 2000)
  else
    timer_running = false
  end
end

local function from_sidebar(view)
  if api.nvim_win_is_valid(view.origin) and api.nvim_win_get_tabpage(view.origin) == view.tab then
    api.nvim_set_current_win(view.origin)
    return
  end
  for _, win in ipairs(api.nvim_tabpage_list_wins(view.tab)) do
    if win ~= view.win and api.nvim_win_get_config(win).relative == "" then
      api.nvim_set_current_win(win)
      return
    end
  end
end

local function open_row(view)
  local entry = view.entries[api.nvim_win_get_cursor(view.win)[1]]
  if not entry then
    return
  end
  if entry.console then
    local c = entry.console
    if console.get(c.buf) == c and api.nvim_buf_is_valid(c.buf) then
      from_sidebar(view)
      console.focus(c)
    end
  elseif entry.host then
    from_sidebar(view)
    console.reattach(entry.host)
  elseif entry.collab then
    from_sidebar(view)
    attach.join(entry.collab)
  elseif entry.external then
    vim.notify("omp: session is running in another client; publish it via collab to attach", vim.log.levels.WARN)
  else
    local s = entry.session
    local _, paths, ids = running()
    local item = paths[sessions.path_key(s.path)]
    if item and item.console then
      from_sidebar(view)
      console.focus(item.console)
    elseif item then
      from_sidebar(view)
      console.reattach(item.host)
    elseif ids[s.id] then
      vim.notify("omp: session is already running; select it under Running", vim.log.levels.WARN)
      refresh(true, true)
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
          refresh(true, true)
        elseif vim.uv.fs_stat(s.path) then
          from_sidebar(view)
          local stat = vim.uv.fs_stat(s.cwd)
          require("omp_term").open({ "--resume", s.path }, true, stat and stat.type == "directory" and s.cwd or nil)
        else
          vim.notify("omp: session no longer exists", vim.log.levels.WARN)
          refresh(true)
        end
      end)
    end
  end
  refresh(false)
end

function M.toggle()
  local tab = api.nvim_get_current_tabpage()
  local view = views[tab]
  if view and api.nvim_win_is_valid(view.win) and api.nvim_win_get_buf(view.win) == view.buf then
    if #api.nvim_tabpage_list_wins(tab) == 1 then
      api.nvim_win_call(view.win, function()
        vim.cmd("enew")
        vim.cmd("setlocal winfixwidth< number< relativenumber< signcolumn< wrap< cursorline<")
      end)
    else
      api.nvim_win_close(view.win, false)
    end
    views[tab] = nil
    return
  end
  local origin = api.nvim_get_current_win()
  local config = require("omp_term").config
  vim.cmd("stopinsert")
  vim.cmd("topleft " .. config.sessions_width .. "vsplit")
  local win = api.nvim_get_current_win()
  local buf = api.nvim_create_buf(false, true)
  api.nvim_win_set_buf(win, buf)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "omp-sessions"
  vim.bo[buf].modifiable = false
  vim.wo[win].winfixwidth = true
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
  vim.wo[win].wrap = false
  vim.wo[win].cursorline = true
  view = { tab = tab, win = win, buf = buf, origin = origin, entries = {} }
  views[tab] = view
  local function map(key, callback, desc)
    vim.keymap.set("n", key, callback, { buffer = buf, desc = "omp: " .. desc })
  end
  map("<CR>", function()
    open_row(view)
  end, "open session")
  map("n", function()
    from_sidebar(view)
    require("omp_term").open({}, true)
  end, "new session")
  map("r", function()
    refresh(true, true)
  end, "refresh sessions")
  map("q", M.toggle, "close sessions")
  api.nvim_create_autocmd("BufEnter", {
    buffer = buf,
    callback = function()
      refresh(false)
    end,
  })
  refresh(not scanning, true)
  if not timer_running then
    timer_running = true
    vim.defer_fn(tick, 2000)
  end
end

function M.changed()
  if next(views) then
    vim.schedule(function()
      refresh(true, true)
    end)
  end
end

return M
