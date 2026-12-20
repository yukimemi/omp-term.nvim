local M = {}

function M.request(url, payload, done, opts)
  local curl = vim.fn.exepath(vim.fn.has("win32") == 1 and "curl.exe" or "curl")
  if curl == "" then
    return done(nil, "curl is required")
  end
  local args = {
    curl,
    "--disable",
    "--globoff",
    "--silent",
    "--show-error",
    "--proto",
    "=http,https",
    "--max-time",
    "5",
    "--write-out",
    "\n%{http_code}",
  }
  if opts and opts.direct then
    vim.list_extend(args, { "--noproxy", "*" })
  end
  if payload then
    vim.list_extend(args, { "--header", "Content-Type: application/json", "--data-binary", "@-" })
  end
  vim.list_extend(args, { "--url", url })
  local ok, err = pcall(
    vim.system,
    args,
    { stdin = payload and vim.json.encode(payload), text = true, timeout = 6000 },
    function(res)
      vim.schedule(function()
        local body, code = (res.stdout or ""):match("^(.*)\n(%d%d%d)$")
        if res.code ~= 0 or not code then
          local error_text = vim.trim(res.stderr or "")
          done(nil, error_text ~= "" and error_text or "connection failed")
        else
          done(tonumber(code), vim.trim(body))
        end
      end)
    end
  )
  if not ok then
    done(nil, tostring(err))
  end
end

function M.decode(text)
  local ok, value = pcall(vim.json.decode, text)
  return ok and type(value) == "table" and value or nil
end

return M
