-- Small helpers: cookies, ids, client ip, CIDR matching, encoding.
local cjson = require "cjson.safe"

local _M = {}

function _M.now_ms()
  return math.floor(ngx.now() * 1000)
end

local id_counter = 0

function _M.random_id()
  -- resty.random exposes a table with a bytes() helper
  local ok, random = pcall(require, "resty.random")
  if ok and type(random) == "table" and type(random.bytes) == "function" then
    local b = random.bytes(16, true)
    if b and #b == 16 then
      return (b:gsub('.', function(c) return string.format('%02x', string.byte(c)) end))
    end
  end

  -- fallback: hash a per-worker seed (still unpredictable enough for a
  -- session id, and never derived from a fixed value)
  id_counter = id_counter + 1
  local seed = table.concat({
    tostring(ngx.now()),
    tostring(ngx.worker.pid()),
    tostring(math.random()),
    tostring(ngx.var.request_id or ""),
    tostring(id_counter),
  }, "|")
  return ngx.md5(seed) .. ngx.md5(seed .. "#2")
end

function _M.get_cookie(name)
  local headers = ngx.req.get_headers()
  local raw = headers["cookie"]
  if not raw or raw == "" then return nil end
  local pat = "([^;,%s]+)%s*=%s*([^;,]*)"
  local from = 1
  while true do
    local s, e, k, v = string.find(raw, pat, from)
    if not s then break end
    if k == name then
      v = v:gsub('^%s+', ''):gsub('%s+$', '')
      v = ngx.unescape_uri(v)
      if v ~= "" then return v end
    end
    from = e + 1
  end
  return nil
end

function _M.set_cookie(cfg, name, value, max_age)
  local same_site = cfg.same_site or "Lax"
  local parts = {
    name .. "=" .. ngx.escape_uri(value),
    "Path=/",
    "Max-Age=" .. tostring(max_age or 0),
    "HttpOnly",
    "SameSite=" .. same_site,
  }
  -- SameSite=None is only accepted by browsers together with Secure
  if cfg.secure_cookie or same_site == "None" then
    parts[#parts + 1] = "Secure"
  end
  ngx.header["Set-Cookie"] = table.concat(parts, "; ")
end

function _M.clear_cookie(cfg, name)
  local parts = {
    name .. "=",
    "Path=/",
    "Max-Age=0",
    "HttpOnly",
    "SameSite=Lax",
  }
  if cfg.secure_cookie then parts[#parts + 1] = "Secure" end
  ngx.header["Set-Cookie"] = table.concat(parts, "; ")
end

function _M.client_ip(cfg)
  if cfg.trust_xff then
    local xff = ngx.req.get_headers()["x-forwarded-for"]
    if xff and xff ~= "" then
      local first = string.match(xff, "^([^,%s]+)")
      if first then return first end
    end
  end
  return ngx.var.remote_addr or "0.0.0.0"
end

function _M.user_agent()
  local ua = ngx.req.get_headers()["user-agent"]
  if type(ua) == "table" then ua = ua[1] end
  return ua or ""
end

local function ip2num(ip)
  if type(ip) ~= "string" then return nil end
  local a, b, c, d = string.match(ip, "^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if not a then return nil end
  a, b, c, d = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
  if a > 255 or b > 255 or c > 255 or d > 255 then return nil end
  return a * 16777216 + b * 65536 + c * 256 + d
end

local function cidr_mask(bits)
  if bits <= 0 or bits >= 32 then return 0xFFFFFFFF end
  return bit.bnot(bit.lshift(1, 32 - bits) - 1) & 0xFFFFFFFF
end

-- IPv4 CIDR aware; IPv6 falls back to exact match
function _M.ip_in_cidr(ip, cidr)
  if not ip or not cidr then return false end
  local net, bits = string.match(cidr, "^(.+)/(%d+)$")
  if not net then return ip == cidr end
  bits = tonumber(bits)
  local nip = ip2num(ip)
  local nnet = ip2num(net)
  if not nip or not nnet then return ip == net end
  local mask = cidr_mask(bits)
  return bit.band(nip, mask) == bit.band(nnet, mask)
end

function _M.urlencode(s)
  s = string.gsub(s, "([^%w%-%.%_~])", function(c)
    return string.format("%%%02X", string.byte(c))
  end)
  return s
end

-- Only same-origin relative paths are allowed as post-queue targets (no open redirect)
function _M.safe_target(raw, fallback)
  if not raw or raw == "" then return fallback end
  raw = ngx.unescape_uri(raw)
  raw = raw:gsub("[\r\n]", "")
  if raw:sub(1, 2) == "//" then
    raw = "/" .. raw:gsub("^/+", "")
  end
  if raw:sub(1, 1) ~= "/" then return fallback end
  if raw:find("://", 1, true) then return fallback end
  return raw
end

-- Adaptive polling interval: the closer to the front of the queue, the
-- faster we poll. The ETA acts as a cap so we never sleep past the moment
-- we are expected to be admitted.
function _M.poll_interval(cfg, position, queue_len, eta)
  if not cfg.poll_adaptive then return cfg.poll_ms end

  local min_ms = cfg.poll_min_ms or 1000
  local max_ms = cfg.poll_max_ms or 10000
  if max_ms < min_ms then max_ms = min_ms end

  local ratio = 0
  if queue_len and queue_len > 1 then
    ratio = (position - 1) / (queue_len - 1)
    if ratio < 0 then ratio = 0 end
    if ratio > 1 then ratio = 1 end
  end

  local poll = min_ms + ratio * (max_ms - min_ms)

  if eta and eta > 0 then
    local eta_ms = eta * 1000
    if eta_ms < poll then poll = eta_ms end
  end

  if poll < min_ms then poll = min_ms end
  if poll > max_ms then poll = max_ms end
  return math.floor(poll)
end

function _M.json(t)
  local s, err = cjson.encode(t)
  if not s then return "{}" end
  return s
end

function _M.esc(s)
  s = tostring(s or "")
  s = s:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;")
  return s
end

return _M
