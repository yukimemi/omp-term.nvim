local M = {}
local uv = vim.uv
local cached_reads = {}
local HEADER = 32768
-- Reuse active prefixes while the bytes read cannot have changed.
local active_reads, crumbs = {}, {}
-- Directory -> root of its git repository, or false outside one; "owner/name" -> root of that repository.
-- `removed` holds the directories that no longer exist.
local repos, slugs, removed = {}, {}, {}
-- Directory -> callbacks waiting for its lookup, and the directories still to look up.
local looking, lookups = {}, {}
-- Directory -> the root it had, while a moved repository makes it look again.
local rechecks = {}
-- Volumes with a lookup in progress. An unresponsive share holds one libuv worker per volume at most,
-- and the lookups together leave one worker for reading the history: with a single worker, nothing is looked up.
local busy, running = {}, 0
local LOOKUPS = (tonumber(vim.env.UV_THREADPOOL_SIZE) or 4) - 1

local function storage(kind, profile)
  profile = profile or vim.env.OMP_PROFILE or vim.env.PI_PROFILE
  local named = profile and profile ~= "" and profile ~= "default"
  local config_dir = vim.env.PI_CONFIG_DIR
  local root = vim.fs.joinpath(uv.os_homedir(), config_dir and config_dir ~= "" and config_dir or ".omp")
  if named then
    root = vim.fs.joinpath(root, "profiles", profile)
  end
  local agent = not named and vim.env.PI_CODING_AGENT_DIR or nil
  if agent and agent ~= "" then
    return vim.fs.joinpath(agent, kind == "data" and "sessions" or "terminal-sessions")
  end
  local xdg = vim.env[kind == "data" and "XDG_DATA_HOME" or "XDG_STATE_HOME"]
  if vim.fn.has("win32") == 0 and xdg and xdg ~= "" then
    local base = vim.fs.joinpath(xdg, "omp")
    if named then
      base = vim.fs.joinpath(base, "profiles", profile)
    end
    if uv.fs_stat(base) then
      return vim.fs.joinpath(base, kind == "data" and "sessions" or "terminal-sessions")
    end
  end
  return vim.fs.joinpath(root, "agent", kind == "data" and "sessions" or "terminal-sessions")
end

local function sync(op, ...)
  return op(...)
end

local function async(op, ...)
  local args = { ... }
  return coroutine.yield(function(resume)
    args[#args + 1] = function(err, value)
      vim.schedule(function()
        resume(value, err)
      end)
    end
    local req, err = op(unpack(args))
    if not req then
      resume(nil, err)
    end
  end)
end

local ABORT = {}

local function run(task, callback, allowed)
  local deadline
  local function check()
    if allowed and not allowed() then
      error(ABORT, 0)
    end
  end
  local work = coroutine.wrap(function()
    check()
    return task(function()
      check()
      if uv.hrtime() >= deadline then
        coroutine.yield(function(resume)
          vim.defer_fn(resume, 1)
        end)
        check()
      end
    end)
  end)
  local function step(...)
    deadline = uv.hrtime() + 8e6
    local ok, next_step, result, live = pcall(work, ...)
    if not ok then
      if next_step ~= ABORT then
        error(next_step, 0)
      end
      callback(nil)
    elseif next_step then
      next_step(step)
    else
      callback(result, live)
    end
  end
  vim.schedule(step)
end

local function prefix(path, fs)
  local fd = fs(uv.fs_open, path, "r", 438)
  if not fd then
    return nil
  end
  local data = fs(uv.fs_read, fd, HEADER, 0)
  fs(uv.fs_close, fd)
  return data
end

function M.label(text)
  return vim.trim((text or ""):match("[^\r\n]*"):gsub("%c", " "))
end

local function title(text)
  return type(text) == "string" and M.label(text) or ""
end

local function conversation(entry)
  return type(entry) == "table"
    and (entry.type == "message" or entry.type == "compaction" or entry.type == "branch_summary")
end

--- Read only the beginning of a transcript; omp owns all loading and migration on resume.
local function read(path, fs)
  local data = prefix(path, fs)
  if not data then
    return nil
  end
  local header, name, first
  local complete, has_messages = #data < HEADER, false
  local offset = 1
  while offset <= #data do
    local newline = data:find("\n", offset, true)
    if not newline and not complete then
      break
    end
    local line = data:sub(offset, newline and newline - 1 or #data)
    offset = newline and newline + 1 or #data + 1
    if line ~= "" then
      local ok, entry = pcall(vim.json.decode, line)
      if ok and type(entry) == "table" then
        if not header and entry.type == "title" then
          name = title(entry.title)
        elseif not header and entry.type == "session" then
          if type(entry.cwd) ~= "string" or type(entry.id) ~= "string" then
            return nil
          end
          header = entry
          if name == nil then
            name = title(entry.title)
          end
        elseif not header then
          return nil
        elseif conversation(entry) then
          has_messages = true
          if name ~= "" then
            break
          end
          if entry.type == "message" and type(entry.message) == "table" and entry.message.role == "user" then
            local content = entry.message.content
            if type(content) == "string" then
              first = title(content)
            elseif type(content) == "table" then
              for _, block in ipairs(content) do
                if type(block) == "table" and block.type == "text" then
                  first = title(block.text)
                  if first ~= "" then
                    break
                  end
                end
              end
            end
            if first and first ~= "" then
              break
            end
          end
        end
      elseif not header then
        return nil
      else
        complete = false
      end
    end
  end
  if not header then
    return nil
  end
  if not has_messages and not complete then
    has_messages = nil
  end
  return {
    id = header.id,
    path = path,
    cwd = header.cwd,
    name = name ~= "" and name or (first and first ~= "" and first or "Untitled"),
    has_messages = has_messages,
    collab_parent = header.forkTrigger == "collab" and vim.fs.basename(vim.fs.dirname(path)) == "collab" and type(
      header.parentSession
    ) == "string" and header.parentSession or nil,
  }
end

--- Read the session identity from the transcript, not from its filename.
---@param path string
---@return string?
function M.transcript_id(path)
  local session = read(path, sync)
  return session and session.id
end

---@param profile string?
---@return string
local function data_dir(profile)
  local dir = require("omp_term").config.sessions_dir
  return vim.fn.fnamemodify(dir and vim.fn.expand(dir) or storage("data", profile), ":p")
end

--- Look a saved session up by its ID.
---@param id string
---@param profile string the profile its omp was started with
---@return table?
function M.find(id, profile)
  local root, suffix = data_dir(profile), "_" .. id .. ".jsonl"
  for name, kind in vim.fs.dir(root, { depth = 2 }) do
    if kind == "file" and vim.endswith(name, suffix) then
      local session = read(vim.fs.joinpath(root, name), sync)
      if session and session.id == id then
        return session
      end
    end
  end
end

--- Scan beyond the title window without reading or decoding an unbounded JSONL entry.
local function read_conversation(fd, checkpoint)
  local complete = true
  local pending = ""
  local position = 0
  while true do
    checkpoint()
    local chunk, err = async(uv.fs_read, fd, HEADER, position)
    if not chunk or chunk == "" then
      if err then
        return nil
      end
      if pending and pending ~= "" then
        local ok, entry = pcall(vim.json.decode, pending)
        if ok and conversation(entry) then
          return true
        end
        complete = complete and ok and type(entry) == "table"
      end
      if complete then
        return false
      end
      return nil, true
    end
    position = position + #chunk
    local offset = 1
    while offset <= #chunk do
      local newline = chunk:find("\n", offset, true)
      local last = newline and newline - 1 or #chunk
      if pending and #pending + last - offset + 1 <= HEADER then
        pending = pending .. chunk:sub(offset, last)
      else
        -- An oversized entry is unknown, not proof that the transcript is empty.
        pending = nil
        complete = false
      end
      if newline then
        if pending and pending ~= "" then
          local ok, entry = pcall(vim.json.decode, pending)
          if ok and conversation(entry) then
            return true
          end
          complete = complete and ok and type(entry) == "table"
        end
        pending = ""
      end
      offset = last + (newline and 2 or 1)
      checkpoint()
    end
  end
end

local function has_conversation(path, checkpoint)
  local fd = async(uv.fs_open, path, "r", 438)
  if not fd then
    return nil
  end
  local ok, result, checked = pcall(read_conversation, fd, checkpoint)
  async(uv.fs_close, fd)
  if not ok then
    error(result, 0)
  end
  return result, checked
end

function M.path_key(path)
  local normalized = vim.fs.normalize(path)
  return vim.fn.has("win32") == 1 and normalized:lower() or normalized
end

local lookup, next_lookup

local function find_repo(cwd)
  local previous = rechecks[cwd]
  rechecks[cwd] = nil
  local dir = vim.fs.normalize(vim.fs.abspath(cwd))
  while true do
    -- Not vim.fs.joinpath(): it drops a slash from the leading `//` of a UNC path.
    local link = dir .. "/.git"
    local stat = async(uv.fs_stat, link)
    if stat then
      if stat.type == "file" then
        -- A linked worktree belongs to the repository that owns it; a submodule is one of its own.
        local target = vim.fs.normalize((prefix(link, async) or ""):match("^gitdir: ([^\r\n]+)") or "")
        if not target:match("^%a:") and target:sub(1, 1) ~= "/" then
          target = vim.fs.normalize(dir .. "/" .. target)
        end
        local common = target:match("^(.+)/worktrees/[^/]+$")
        dir = common and (common:match("^(.+)/%.git$") or common) or dir
      end
      repos[cwd] = dir
      local slug = dir:match("([^/]+/[^/]+)$")
      -- A directory that kept its repository tells nothing about a move: another copy stays where it was found.
      if slug and dir ~= previous then
        -- The last one found wins: the repository may have been moved.
        local key = M.path_key(slug)
        local old = slugs[key]
        slugs[key] = dir
        if old and old ~= dir then
          -- Directories found in the old location look again, so a removed one follows the repository.
          for other, root in pairs(repos) do
            if root == old then
              repos[other], rechecks[other] = nil, old
              lookup(other)
            end
          end
        end
      end
      return
    end
    local parent = vim.fs.dirname(dir)
    if parent == dir then
      local _, err = async(uv.fs_stat, cwd)
      removed[cwd] = err and (err:find("^ENOENT") or err:find("^ENOTDIR")) and true or nil
      repos[cwd] = false
      return
    end
    dir = parent
  end
end

--- The share, drive or top-level directory a path lives on.
local function volume(cwd)
  local key = M.path_key(vim.fs.abspath(cwd))
  return key:match("^//[^/]+/[^/]+") or key:match("^%a:") or key:match("^/[^/]*") or key
end

--- Look up one directory at a time per volume: an unresponsive share must hold back neither the lookups
--- elsewhere nor, by taking every libuv worker, other file access.
function next_lookup()
  local i = 1
  while running < LOOKUPS and i <= #lookups do
    local cwd = lookups[i]
    local where = volume(cwd)
    if busy[where] then
      i = i + 1
    else
      table.remove(lookups, i)
      busy[where], running = true, running + 1
      run(function()
        find_repo(cwd)
      end, function()
        busy[where], running = nil, running - 1
        local waiting = looking[cwd]
        looking[cwd] = nil
        next_lookup()
        for _, callback in ipairs(waiting) do
          callback()
        end
      end)
    end
  end
end

--- Look a directory up in the background; the callbacks waiting on it run when it is done.
function lookup(cwd)
  if LOOKUPS < 1 then
    -- Every directory stands for itself.
    repos[cwd] = false
    return {}
  end
  if not looking[cwd] then
    looking[cwd] = {}
    lookups[#lookups + 1] = cwd
    next_lookup()
  end
  return looking[cwd]
end

--- The repository a directory belongs to, or the directory itself outside one.
--- A removed worktree no longer links to its repository, but worktree tools put <owner>/<name> in its path.
--- The lookup never blocks: an unknown directory stands for itself until `on_found` reports it is known.
---@param cwd string
---@param on_found fun()?
---@return string root
---@return boolean known
function M.repo(cwd, on_found)
  local waiting = repos[cwd] == nil and lookup(cwd)
  if repos[cwd] == nil then
    if on_found and not vim.tbl_contains(waiting, on_found) then
      waiting[#waiting + 1] = on_found
    end
    return vim.fs.normalize(cwd), false
  end
  if repos[cwd] then
    return repos[cwd], true
  end
  if removed[cwd] then
    local parent
    for part in M.path_key(cwd):gmatch("[^/]+") do
      local root = parent and slugs[parent .. "/" .. part]
      if root then
        return root, true
      end
      parent = part
    end
  end
  return vim.fs.normalize(cwd), true
end

--- Ask omp about ownership, without taking a lease or reading the transcripts.
function M.lease(ids, callback, allowed)
  local held, unknown = {}, {}
  local exe = require("omp_term").exe()
  local limit = exe:lower():match("%.cmd$") and 7000 or 24000
  local i = 1
  local function batch()
    if allowed and not allowed() then
      return callback(nil)
    end
    if i > #ids then
      return callback(held, unknown)
    end
    local args = { exe, "session", "lease", "--json", "--" }
    local bytes = #exe + 32
    repeat
      args[#args + 1] = ids[i]
      bytes = bytes + #ids[i] + 3
      i = i + 1
    until i > #ids or bytes + #ids[i] + 3 > limit
    local ok = pcall(vim.system, args, { text = true, timeout = 5000 }, function(res)
      vim.schedule(function()
        if allowed and not allowed() then
          return callback(nil)
        end
        local decoded, data = pcall(vim.json.decode, res.stdout)
        if
          res.code ~= 0
          or not decoded
          or type(data) ~= "table"
          or type(data.held) ~= "table"
          or type(data.unknown) ~= "table"
        then
          return callback(nil)
        end
        for _, id in ipairs(data.held) do
          held[id] = true
        end
        for _, id in ipairs(data.unknown) do
          unknown[id] = true
        end
        batch()
      end)
    end)
    if not ok then
      callback(nil)
    end
  end
  batch()
end

local function collect(excluded, checkpoint, probe)
  local config = require("omp_term").config
  local root = data_dir()
  local candidates = {}
  local ids = {}
  local function scan(dir, buckets)
    local handle = async(uv.fs_scandir, dir)
    checkpoint()
    if not handle then
      return
    end
    while true do
      local name, kind = uv.fs_scandir_next(handle)
      if not name then
        break
      end
      local path = vim.fs.joinpath(dir, name)
      if kind == "directory" and buckets then
        scan(path, false)
      elseif kind == "file" and name:sub(-6) == ".jsonl" and (not next(excluded) or not excluded[M.path_key(path)]) then
        local stat = async(uv.fs_stat, path)
        if stat then
          local id = name:match("^[^_]+_([%w_-]+)%.jsonl$")
          if id and #id <= 128 then
            ids[#ids + 1] = id
          end
          candidates[#candidates + 1] = { path = path, mtime = stat.mtime, size = stat.size, id = id }
        end
      end
      checkpoint()
    end
  end
  scan(root, true)
  local held = probe(ids)
  table.sort(candidates, function(a, b)
    if a.mtime.sec ~= b.mtime.sec then
      return a.mtime.sec > b.mtime.sec
    end
    if a.mtime.nsec ~= b.mtime.nsec then
      return a.mtime.nsec > b.mtime.nsec
    end
    return a.path < b.path
  end)
  local out, reads, live = {}, {}, {}
  local looked_up = {}
  for _, candidate in ipairs(candidates) do
    local owned = held and candidate.id and held[candidate.id]
    if owned or #out < config.sessions_limit then
      local cached = cached_reads[candidate.path]
      local session
      if
        cached
        and cached.size == candidate.size
        and cached.mtime.sec == candidate.mtime.sec
        and cached.mtime.nsec == candidate.mtime.nsec
      then
        session = cached.session
        candidate.checked = cached.checked
      else
        session = read(candidate.path, async)
        if session then
          session.modified = candidate.mtime.sec
          session.key = M.path_key(candidate.path)
        end
      end
      if session then
        candidate.session = session
        reads[candidate.path] = candidate
        -- Look again where there was no repository: one may have been created since.
        -- In the background, so a slow directory never holds the history back.
        if not repos[session.cwd] and not looked_up[session.cwd] then
          looked_up[session.cwd] = true
          lookup(session.cwd)
        end
        if held and held[session.id] then
          live[#live + 1] = session
        else
          if session.has_messages == nil and not candidate.checked then
            local found, checked = has_conversation(candidate.path, checkpoint)
            candidate.checked = checked
            if found ~= nil then
              -- A cancelled scan must not mutate an entry in the previous cache.
              session = vim.tbl_extend("force", session, { has_messages = found })
              candidate.session = session
            end
          end
          if session.has_messages ~= false and #out < config.sessions_limit then
            out[#out + 1] = session
          end
        end
      end
    end
    checkpoint()
  end
  cached_reads = reads
  return out, held and live or nil
end

--- Scan with asynchronous filesystem I/O; a nil result means cancellation, not an empty history.
---@param allowed (fun(): boolean)? checked when work starts or resumes
function M.list(excluded, callback, allowed)
  run(function(checkpoint)
    local result, live = collect(excluded, checkpoint, function(ids)
      local held = coroutine.yield(function(resume)
        M.lease(ids, resume, allowed)
      end)
      checkpoint()
      return held
    end)
    return nil, result, live
  end, callback, allowed)
end

--- omp uses the PTY name on Unix and terminal-specific environment variables on Windows.
--- Give each Neovim ConPTY a distinct identifier, rather than sharing WT_SESSION with every console.
function M.terminal_env()
  if vim.fn.has("win32") == 0 then
    return nil, nil
  end
  local id = ("nvim-%d-%s"):format(uv.os_getpid(), tostring(uv.hrtime()))
  local env = { TERM_SESSION_ID = id }
  for _, key in ipairs({ "ZELLIJ_PANE_ID", "TMUX_PANE", "CMUX_SURFACE_ID", "KITTY_WINDOW_ID", "WEZTERM_PANE" }) do
    env[key] = ""
  end
  return env, "apple-" .. id
end

--- Effective profile at launch, including the default so it cannot be mistaken for the editor's current profile.
---@param cmd string[]
---@param env table<string, string>?
---@return string
function M.launch_profile(cmd, env)
  local profile
  for i, arg in ipairs(cmd) do
    if arg == "--" then
      break
    elseif arg == "--profile" then
      profile = cmd[i + 1]
      break
    elseif arg:match("^--profile=") then
      profile = arg:sub(11)
      break
    end
  end
  profile = profile
    or (env and env.OMP_PROFILE or vim.env.OMP_PROFILE)
    or (env and env.PI_PROFILE or vim.env.PI_PROFILE)
  return profile and profile ~= "" and profile or "default"
end

local function breadcrumb(c)
  local id = c.terminal_id
  if not id then
    local pty = vim.api.nvim_get_chan_info(c.job).pty
    if not pty or pty:sub(1, 5) ~= "/dev/" then
      return nil
    end
    id = pty:sub(6):gsub("/", "-")
  end
  return vim.fs.joinpath(storage("state", c.profile or M.launch_profile(c.cmd)), id)
end

local function active(c, fs)
  local file = breadcrumb(c)
  local stat = file and fs(uv.fs_stat, file)
  -- A reused Unix PTY can still have a breadcrumb from its previous process.
  if
    not stat
    or (
      not c.terminal_id
      and (
        stat.mtime.sec < c.started_sec or (stat.mtime.sec == c.started_sec and stat.mtime.nsec < c.started_usec * 1000)
      )
    )
  then
    return nil
  end
  local crumb = crumbs[file]
  if not (crumb and crumb.size == stat.size and crumb.sec == stat.mtime.sec and crumb.nsec == stat.mtime.nsec) then
    local data = prefix(file, fs)
    if not data then
      return nil
    end
    local cwd, path = data:match("^([^\r\n]+)\r?\n([^\r\n]+)")
    crumb = { size = stat.size, sec = stat.mtime.sec, nsec = stat.mtime.nsec, cwd = cwd, path = path }
    crumbs[file] = crumb
  end
  if not crumb.path then
    return nil
  end
  -- Normal transcripts append; Collab snapshots can atomically replace the file with a new parent.
  local info = fs(uv.fs_stat, crumb.path)
  local size = info and info.size or 0
  local cached = active_reads[crumb.path]
  if
    not (
      cached
      and info
      and cached.ino == info.ino
      and (cached.size == size or (cached.size >= HEADER and size >= cached.size))
    )
  then
    local session = read(crumb.path, fs)
    cached = session and { size = size, ino = info and info.ino, session = session }
    active_reads[crumb.path] = cached
  end
  return cached and cached.session or { path = crumb.path, cwd = crumb.cwd, name = "Untitled" }
end

function M.active(c)
  return active(c, sync)
end

function M.resolve_active(items, callback, allowed)
  run(function(checkpoint)
    local result = {}
    for _, item in ipairs(items) do
      local c = item.console or item.host
      if item.console or c.terminal_id then
        result[item.key] = active(c, async)
        checkpoint()
      end
    end
    return nil, result
  end, callback, allowed)
end

function M.cleanup(c)
  if c.terminal_id then
    uv.fs_unlink(breadcrumb(c))
  end
end

return M
