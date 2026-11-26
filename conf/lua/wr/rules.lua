-- Bypass rules, evaluated in order. Hit => request passes straight through.
local config = require "wr.config"
local util = require "wr.util"

local _M = {}

-- returns true, reason
function _M.bypass()
  local cfg = config.get()
  local headers = ngx.req.get_headers()

  if cfg.bypass_secret ~= "" then
    local h = headers[cfg.bypass_header]
    if type(h) == "table" then h = h[1] end
    if h and h == cfg.bypass_secret then
      return true, "header"
    end
  end

  local ip = util.client_ip(cfg)
  for _, cidr in ipairs(cfg.bypass_ips) do
    if util.ip_in_cidr(ip, cidr) then
      return true, "ip"
    end
  end

  local bv = util.get_cookie(cfg.bypass_cookie)
  if bv then
    for _, v in ipairs(cfg.bypass_cookies) do
      if v == bv then return true, "cookie" end
    end
  end

  local ua = util.user_agent()
  if ua ~= "" then
    for _, pat in ipairs(cfg.bypass_ua) do
      local ok, m = pcall(ngx.re.find, ua, pat)
      if ok and m then return true, "ua" end
    end
  end

  return false
end

return _M
