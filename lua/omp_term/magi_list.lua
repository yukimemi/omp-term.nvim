local client = require("omp_term.magi_client")
local decode = require("omp_term.http").decode
local M = {}

local function nonempty(text)
  return type(text) == "string" and vim.trim(text) ~= "" and text or nil
end

local function field(record, key)
  return type(record) == "table" and nonempty(record[key]) or nil
end

local labels = {
  needs_owner = "Decision needed",
  on_hold = "On hold",
  needs_attention = "Needs attention",
  unknown = "Unknown",
  working = "Working",
  waiting = "Waiting",
  closed = "Closed",
  completed = "Completed",
  idle = "Idle",
}

local function row(talk)
  local id = field(talk, "id")
  if not id then
    return
  end
  local purpose = field(talk.purpose, "title")
  local linked = type(talk.purpose) == "table" and type(talk.purpose.link) == "table"
  local title = field(talk.title, "text") or (linked and purpose)
  if not title and vim.islist(talk.turns) then
    for _, turn in ipairs(talk.turns) do
      if type(turn) == "table" and turn.who == "operator" then
        title = nonempty((field(turn, "body") or ""):match("^[^\r\n]*"))
        break
      end
    end
  end
  local repo = field(talk, "repo")
  local status = field(talk.chat_status, "kind")
  local reason = field(talk.chat_status, "reason")
  return {
    id = id,
    title = title or purpose or id,
    repo = repo and (repo:match("([^/\\]+)[/\\]*$") or repo) or "Unknown repo",
    status = labels[status] or "Unknown",
    status_kind = status,
    reason = reason,
  }
end

local function rows(data)
  local result = {}
  for _, talk in ipairs(data) do
    local item = row(talk)
    if item then
      result[#result + 1] = item
    end
  end
  return result
end

local function failure(code)
  return code and ("HTTP " .. code) or "connection failed"
end

-- Refresh the current page and a bounded batch of already opened history. A
-- frozen history cursor advances only on demand; each head refresh is a new walk.
function M.refresh(state, action, alive, done)
  client.resolve(state.scope, function(endpoint, err)
    if not alive() then
      return done()
    end
    if not endpoint then
      state.error = "Disconnected: " .. err
      return done()
    end
    local function accept()
      if not alive() then
        return false
      elseif not client.current(endpoint) then
        state.error = "Disconnected: Magi web listener changed"
        return false
      end
      return true
    end
    local same = endpoint == state.endpoint
    local more = action == "more" and same and state.next
    client.request(
      endpoint,
      "/api/talks/page" .. (more and "?before=" .. vim.uri_encode(more, "rfc3986") or ""),
      nil,
      function(code, body)
        if not accept() then
          return done()
        end
        if not more and code == 404 then
          return client.request(endpoint, "/api/talks", nil, function(status, text)
            if accept() then
              local data = status == 200 and decode(text) or nil
              if vim.islist(data) then
                state.head, state.history = rows(data), {}
                state.endpoint, state.error = endpoint, nil
                state.next, state.expanded, state.offset = nil, false, nil
              else
                state.error = "Disconnected: " .. (status == 200 and "invalid Magi chat list" or failure(status))
              end
            end
            done()
          end)
        end
        local page = code == 200 and decode(body) or nil
        if more and code == 409 then
          state.history, state.next, state.expanded = {}, nil, false
          state.error = "Older chat cursor expired; refresh to start again"
          return done()
        end
        if not page or not vim.islist(page.rows) then
          state.error = "Disconnected: " .. (code == 200 and "invalid Magi chat list" or failure(code))
          return done()
        end
        local next_cursor = nonempty(page.next)
        state.error, state.endpoint = nil, endpoint
        if more then
          local seen = {}
          for _, item in ipairs(state.history) do
            seen[item.id] = true
          end
          for _, item in ipairs(rows(page.rows)) do
            if not seen[item.id] then
              state.history[#state.history + 1] = item
            end
          end
          state.expanded, state.next = true, next_cursor ~= more and next_cursor or nil
          return done()
        end

        state.head = rows(page.rows)
        if not same or action == "reset" then
          state.history, state.expanded, state.offset = {}, false, nil
        end
        if not state.expanded then
          state.next = next_cursor
        end
        if #state.history == 0 then
          return done()
        end
        local first = (state.offset or 0) + 1
        if first > #state.history then
          first = 1
        end
        local last = math.min(first + 31, #state.history)
        local ids = {}
        for i = first, last do
          ids[#ids + 1] = vim.uri_encode(state.history[i].id, "rfc3986")
        end
        client.request(endpoint, "/api/talks?ids=" .. table.concat(ids, ","), nil, function(status, text)
          if accept() then
            local data = status == 200 and decode(text) or nil
            if vim.islist(data) then
              local by_id = {}
              for _, item in ipairs(rows(data)) do
                by_id[item.id] = item
              end
              local keep = {}
              for i = 1, #state.history do
                local old = state.history[i]
                if i >= first and i <= last then
                  keep[#keep + 1] = by_id[old.id]
                else
                  keep[#keep + 1] = old
                end
              end
              state.offset, state.history = first - 1 + vim.tbl_count(by_id), keep
            else
              state.error = "Older chats could not be refreshed: "
                .. (status == 200 and "invalid response" or failure(status))
            end
          end
          done()
        end)
      end
    )
  end)
end

return M
