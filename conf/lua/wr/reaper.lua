-- Background reaper: reclaims expired sessions and stale queue entries.
local config = require "wr.config"
local session = require "wr.session"

local _M = {}

function _M.start()
  local cfg = config.get()
  local interval = cfg.reap_interval
  if not interval or interval < 1 then interval = 5 end

  local function loop(premature)
    if premature then return end
    local ok, res = pcall(session.reap, cfg)
    if not ok then
      ngx.log(ngx.ERR, "wr: reaper error: ", tostring(res))
    end
    local tok, err = ngx.timer.at(interval, loop)
    if not tok then
      ngx.log(ngx.ERR, "wr: cannot reschedule reaper: ", tostring(err))
    end
  end

  local ok, err = ngx.timer.at(interval, loop)
  if not ok then
    ngx.log(ngx.ERR, "wr: cannot start reaper: ", tostring(err))
  end
end

return _M
