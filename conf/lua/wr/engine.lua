-- Loads the raw Redis engine script and pre-computes its SHA1 for EVALSHA.
-- The raw script lives in engine.script.lua so it can be unit-tested directly:
--   redis-cli --eval conf/lua/wr/engine.script.lua k1 k2 k3 k4 k5 , argv...
local _M = {}

_M.SCRIPT = nil
_M.sha = nil

local function load_file()
  local candidates = {}
  local override = os.getenv("WR_ENGINE_SCRIPT")
  if override and override ~= "" then
    candidates[#candidates + 1] = override
  end
  candidates[#candidates + 1] = ngx.config.prefix() .. "conf/lua/wr/engine.script.lua"
  candidates[#candidates + 1] = "/usr/local/openresty/nginx/conf/lua/wr/engine.script.lua"
  candidates[#candidates + 1] = "/etc/nginx/conf/lua/wr/engine.script.lua"

  for _, path in ipairs(candidates) do
    local f = io.open(path, "r")
    if f then
      local content = f:read("*a")
      f:close()
      if content and content ~= "" then
        return content, path
      end
    end
  end
  return nil, "engine.script.lua not found"
end

function _M.load()
  local content, path = load_file()
  if not content then
    ngx.log(ngx.ERR, "wr: ", path)
    error(path)
  end
  _M.SCRIPT = content
  _M.path = path

  local ok_s, str = pcall(require, "resty.string")
  local ok_h, sha1 = pcall(require, "resty.sha1")
  if ok_s and ok_h then
    local ok, hex = pcall(function() return sha1:bin_to_hex(str.to_hex(content)) end)
    if ok and hex then _M.sha = hex end
  end
  return _M.sha
end

return _M
