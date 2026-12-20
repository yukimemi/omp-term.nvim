local api, uv = vim.api, vim.uv
local omp = require("omp_term")
local test = require("mini.test")
local eq = test.expect.equality
local original = { config = omp.config, notify = vim.notify, home = vim.env.MAGI_HOME }
local id = "task-20261220-010203-deadbeef"
local path = "/api/talks/" .. id
local pid = uv.os_getpid()
local root, sockets

local function close(socket)
  sockets[socket] = nil
  if not socket:is_closing() then
    socket:close()
  end
end

local function start_server(handler)
  local listener = assert(uv.new_tcp())
  sockets[listener] = true
  assert(listener:bind("127.0.0.1", 0))
  local port = assert(listener:getsockname()).port
  assert(listener:listen(16, function(err)
    assert(not err, err)
    local socket = assert(uv.new_tcp())
    sockets[socket] = true
    assert(listener:accept(socket))
    local received = ""
    local function read(read_err, chunk)
      if read_err or not chunk then
        return close(socket)
      end
      received = received .. chunk
      local head, body = received:match("^(.-)\r\n\r\n(.*)$")
      if not head then
        return
      end
      local length = tonumber(head:lower():match("content%-length:%s*(%d+)")) or 0
      if #body < length then
        return
      end
      socket:read_stop()
      received = ""
      vim.schedule(function()
        if socket:is_closing() then
          return
        end
        local method, route = head:match("^(%u+) (%S+)")
        handler(method, route, body:sub(1, length), function(status, data, keep_alive)
          if not status then
            return close(socket)
          end
          local payload = vim.json.encode(data)
          socket:write(
            ("HTTP/1.1 %d Test\r\nContent-Length: %d\r\nConnection: %s\r\n\r\n%s"):format(
              status,
              #payload,
              keep_alive and "keep-alive" or "close",
              payload
            ),
            function(write_err)
              if write_err or not keep_alive then
                close(socket)
              elseif not socket:is_closing() then
                socket:read_start(read)
              end
            end
          )
        end)
      end)
    end
    socket:read_start(read)
  end))
  return "http://127.0.0.1:" .. port, listener
end

local function core(text)
  return { id = id, status = "open", thinking = false, turns = { { who = "operator", body = text } } }
end

local function listener(instance, get_core, say)
  return start_server(function(method, route, body, reply)
    if method == "GET" and route == "/api/local-listener" then
      reply(200, { pid = pid, instance = instance }, true)
    elseif method == "GET" and route == path .. "/core" then
      reply(200, get_core())
    elseif method == "POST" and route == path .. "/say" then
      say(vim.json.decode(body).text, reply)
    else
      reply(404, {})
    end
  end)
end

local function advertise(url, instance)
  local ad = { pid = pid, version = 1, instance = instance, url = url }
  vim.fn.writefile({ vim.json.encode(ad) }, vim.fs.joinpath(root, "web-listeners", pid .. ".json"))
end

local function text(buf)
  return table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

local function await(label, predicate)
  assert(vim.wait(4500, predicate, 10), "timed out waiting for " .. label)
end

local function expect_text(buf, expected)
  await(expected, function()
    return text(buf):find(expected, 1, true) ~= nil
  end)
end

local function key(keys)
  api.nvim_feedkeys(api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

local function open(config, expected)
  omp.setup(config)
  local scope = require("omp_term.magi_client").scope(omp.config)
  require("omp_term.magi_chat").open(scope, { id = id, title = "Existing Web conversation" })
  local chat = api.nvim_get_current_buf()
  expect_text(chat, expected)
  key("<CR>")
  return chat, api.nvim_get_current_buf()
end

local T = test.new_set({
  hooks = {
    pre_case = function()
      vim.cmd("silent! only | enew!")
      sockets, root = {}, vim.fn.tempname()
      vim.fn.mkdir(vim.fs.joinpath(root, "web-listeners"), "p")
      vim.env.MAGI_HOME = root
      omp.config = vim.deepcopy(original.config)
      omp.setup({ opener = "enew", keymaps = true })
      vim.notify = function() end
    end,
    post_case = function()
      vim.cmd("silent! only | enew!")
      for _, buf in ipairs(api.nvim_list_bufs()) do
        if vim.bo[buf].filetype:match("^omp%-magi") then
          api.nvim_buf_delete(buf, { force = true })
        end
      end
      for socket in pairs(sockets) do
        close(socket)
      end
      omp.config, vim.notify, vim.env.MAGI_HOME = original.config, original.notify, original.home
      vim.fn.delete(root, "rf")
    end,
  },
})

T["keeps an uncertain multiline draft and never replays it after the local listener rebinds"] = function()
  local first_instance, second_instance = "aaaaaaaaaaaaaaaa", "bbbbbbbbbbbbbbbb"
  local first_posts, second_posts = {}, {}
  local first_url, first_server = listener(first_instance, function()
    return core("Original history")
  end, function(message, reply)
    first_posts[#first_posts + 1] = message
    reply() -- The server has the complete POST, but the connection closes without a response.
  end)
  advertise(first_url, first_instance)
  local chat, draft = open({ magi = true }, "Original history")
  api.nvim_buf_set_lines(draft, 0, -1, false, { "Uncertain send", "Second line" })
  key("<CR>")
  expect_text(chat, "disconnected:")
  expect_text(chat, "delivery not confirmed")
  eq(first_posts, { "Uncertain send\nSecond line" })
  eq(text(draft), first_posts[1])

  local reads = 0
  local second_url = listener(second_instance, function()
    reads = reads + 1
    return core(second_posts[1] or "History from rebound listener")
  end, function(message, reply)
    second_posts[#second_posts + 1] = message
    reply(202, { id = id })
  end)
  assert(first_url ~= second_url, "listeners must bind different ports")
  close(first_server)
  advertise(second_url, second_instance)
  expect_text(chat, "History from rebound listener")
  await("another poll on the rebound listener", function()
    return reads >= 2
  end)
  eq(first_posts, { "Uncertain send\nSecond line" })
  eq(second_posts, {})
  eq(text(draft), first_posts[1])
  eq(text(chat):find("disconnected:", 1, true), nil)

  api.nvim_buf_set_lines(draft, 0, -1, false, { "Explicit new submission" })
  key("<CR>")
  expect_text(chat, "Explicit new submission")
  eq(second_posts, { "Explicit new submission" })
  eq(text(draft), "")
end

T["distinguishes rejection from uncertain delivery and keeps edits made during a confirmed send"] = function()
  local posts, respond = {}, nil
  local history = "Existing history"
  local url = listener("cccccccccccccccc", function()
    return core(history)
  end, function(message, reply)
    posts[#posts + 1] = message
    respond = reply
  end)
  local chat, draft = open({ magi_url = url }, history)
  api.nvim_buf_set_lines(draft, 0, -1, false, { "Draft" })

  local function submit(index, status, data, warning)
    respond = nil
    key("<CR>")
    await("POST " .. index, function()
      return respond ~= nil
    end)
    eq(#posts, index)
    eq(posts[index], "Draft")
    history = "Refreshed after send " .. index
    respond(status, data)
    expect_text(chat, history)
    eq(text(draft), "Draft")
    expect_text(chat, warning)
  end

  submit(1, 409, {}, "send rejected (HTTP 409); draft kept")
  submit(2, 500, {}, "delivery not confirmed")
  submit(3, 202, { id = "wrong-chat" }, "delivery not confirmed")

  respond = nil
  key("<CR>")
  await("POST before editing the draft", function()
    return respond ~= nil
  end)
  eq(posts, { "Draft", "Draft", "Draft", "Draft" })
  api.nvim_buf_set_lines(draft, 0, -1, false, { "Edited while the POST was in flight" })
  history = "Accepted by Magi: " .. posts[4]
  respond(202, { id = id })
  expect_text(chat, history)
  eq(text(draft), "Edited while the POST was in flight")
  eq(text(chat):find("delivery not confirmed", 1, true), nil)
end

return T
