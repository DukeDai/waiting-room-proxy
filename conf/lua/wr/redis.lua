-- Redis client: direct connection or Sentinel-aware failover.
local redis = require "resty.redis"

local _M = {}

local function cache()
  return ngx.shared.wr_cache
end

-- Resolve the current master address through Sentinel.
-- SENTINEL get-master-addr-by-name -> {host, port}
local function sentinel_addr(cfg)
  local c = cache()
  local cached = c and c:get("sentinel_addr")
  if cached then return cached end

  local s = redis:new()
  s:set_timeout(cfg.redis_timeout)
  local ok, err = s:connect(cfg.sentinel_host, cfg.sentinel_port)
  if not ok then return nil, "sentinel connect: " .. tostring(err) end

  local res, rerr = s:redis("SENTINEL", "get-master-addr-by-name", cfg.sentinel_master)
  s:set_keepalive(cfg.redis_keepalive, 10)

  if type(res) ~= "table" or #res < 2 then
    return nil, "sentinel: master not found (" .. tostring(rerr or "unknown") .. ")"
  end

  local addr = tostring(res[1]) .. ":" .. tostring(res[2])
  if c then c:set("sentinel_addr", addr, 30) end
  return addr
end

local function split_addr(addr)
  local host, port = string.match(addr, "^(.-):(%d+)$")
  if not host then return nil, nil end
  return host, tonumber(port)
end

function _M.connect(cfg)
  local red = redis:new()
  red:set_timeout(cfg.redis_timeout)

  local ok, err
  if cfg.sentinel_master and cfg.sentinel_master ~= "" then
    local addr, aerr = sentinel_addr(cfg)
    if not addr then return nil, aerr end
    local host, port = split_addr(addr)
    ok, err = red:connect(host, port)
    if not ok then
      -- the cached master may be stale (failover): drop it and resolve again
      local c = cache()
      if c then c:delete("sentinel_addr") end
      addr, aerr = sentinel_addr(cfg)
      if not addr then return nil, aerr end
      host, port = split_addr(addr)
      ok, err = red:connect(host, port)
    end
  else
    ok, err = red:connect(cfg.redis_host, cfg.redis_port)
  end
  if not ok then return nil, err end

  if cfg.redis_password and cfg.redis_password ~= "" then
    local aok, aerr = red:auth(cfg.redis_password)
    if not aok then red:close(); return nil, aerr end
  end
  if cfg.redis_db and cfg.redis_db ~= 0 then
    local sok, serr = red:select(cfg.redis_db)
    if not sok then red:close(); return nil, serr end
  end
  return red
end

function _M.release(red, cfg)
  if not red then return end
  red:set_keepalive(cfg.redis_keepalive, 100)
end

function _M.close(red)
  if red then pcall(function() red:close() end) end
end

return _M
