-- Access gate for protected locations. Allow through, or redirect to the queue.
local config = require "wr.config"
local rules = require "wr.rules"
local session = require "wr.session"
local util = require "wr.util"

local _M = {}

local function degraded(cfg, err)
  ngx.log(ngx.ERR, "wr: backend failure (", tostring(err), ") fail_mode=", cfg.fail_mode)
  if cfg.fail_mode == "closed" then
    ngx.status = 503
    ngx.header["Content-Type"] = "text/html; charset=utf-8"
    ngx.header["Retry-After"] = "5"
    ngx.say([[<meta charset="utf-8"><h1>503</h1><p>Waiting room temporarily unavailable. Please retry shortly.</p>]])
    return ngx.exit(503)
  end
  -- fail open: availability wins, the origin absorbs the extra load
end

function _M.gate()
  local cfg = config.get()
  if not cfg.enabled then return end

  local ok, reason = rules.bypass()
  if ok then
    ngx.log(ngx.DEBUG, "wr: bypass via ", reason)
    return
  end

  local ip = util.client_ip(cfg)
  local ua = util.user_agent()
  local sid = util.get_cookie(cfg.sid_cookie)

  if sid and sid ~= "" then
    local res, err = session.renew(cfg, sid, ip, ua)
    if res and res.state == "ok" then
      -- the lease is only extended when less than half of it is left, and
      -- the cookie is refreshed in exactly the same moment, so the browser
      -- cookie and the server side session always expire together
      if res.renewed == 1 then
        util.set_cookie(cfg, cfg.sid_cookie, sid, cfg.session_ttl)
      end
      ngx.ctx.wr_sid = sid
      return
    end
    if res and res.state == "ip_mismatch" then
      ngx.log(ngx.WARN, "wr: session ", sid, " presented from a different ip, rejected")
      ngx.status = 403
      ngx.header["Content-Type"] = "text/html; charset=utf-8"
      ngx.say([[<meta charset="utf-8"><h1>403</h1><p>Session is bound to another address.</p>]])
      return ngx.exit(403)
    end
    if not res then
      degraded(cfg, err)
      return
    end
    -- session gone: fall through, reuse the same sid so queue state is preserved
  end

  local new_sid = sid
  if not new_sid or new_sid == "" then
    new_sid = util.random_id()
  end

  local res, err = session.admit(cfg, new_sid, ip, ua)
  if not res then
    degraded(cfg, err)
    return
  end

  if res.state == "admitted" then
    util.set_cookie(cfg, cfg.sid_cookie, new_sid, cfg.session_ttl)
    ngx.ctx.wr_sid = new_sid
    return
  end

  if res.state == "queue_full" then
    ngx.status = 503
    ngx.header["Content-Type"] = "text/html; charset=utf-8"
    ngx.header["Retry-After"] = "10"
    ngx.say([[<meta charset="utf-8"><h1>503</h1><p>The waiting room is full. Please try again later.</p>]])
    return ngx.exit(503)
  end

  -- queued: hand out the ticket cookie and send the visitor to the waiting room
  util.set_cookie(cfg, cfg.sid_cookie, new_sid, cfg.queue_ttl)
  local target = ngx.var.request_uri or cfg.default_target
  local loc = cfg.waiting_room_path .. "?u=" .. util.urlencode(target)
  ngx.status = 302
  ngx.header["Location"] = loc
  ngx.header["Cache-Control"] = "no-store"
  ngx.header["Content-Type"] = "text/html; charset=utf-8"
  ngx.say([[<meta charset="utf-8"><meta http-equiv="refresh" content="0;url=]] .. util.esc(loc) .. [[">Redirecting to the waiting room...]])
  return ngx.exit(302)
end

return _M
