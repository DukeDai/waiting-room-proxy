-- HTTP API: status / release / heartbeat / health / stats
local config = require "wr.config"
local session = require "wr.session"
local redisx = require "wr.redis"
local util = require "wr.util"

local cjson = require "cjson.safe"
local _M = {}

local function json(t)
  local s = cjson.encode(t)
  return s or "{}"
end

local function no_store()
  ngx.header["Cache-Control"] = "no-store, no-cache, must-revalidate"
  ngx.header["Pragma"] = "no-cache"
end

local function target_of(cfg)
  return util.safe_target(ngx.var.arg_u, cfg.default_target)
end

function _M.status()
  local cfg = config.get()
  no_store()
  ngx.header["Content-Type"] = "application/json; charset=utf-8"

  local sid = util.get_cookie(cfg.sid_cookie)
  local target = target_of(cfg)
  if not sid or sid == "" then
    ngx.say(json({ state = "unknown", admitted = false, target = target,
                   poll_ms = cfg.poll_ms, active = 0, max_active = cfg.max_active }))
    return
  end

  local ip = util.client_ip(cfg)
  local ua = util.user_agent()
  local res, err = session.poll(cfg, sid, ip, ua)
  if not res then
    ngx.log(ngx.ERR, "wr: status backend failure: ", tostring(err))
    ngx.status = 503
    ngx.say(json({ state = "error", admitted = false, target = target, error = tostring(err) }))
    return
  end

  local admitted = (res.state == "admitted")
  if admitted and res.renewed == 1 then
    -- the lease was extended: refresh the cookie with the same Max-Age so
    -- both expire at the same moment
    util.set_cookie(cfg, cfg.sid_cookie, sid, cfg.session_ttl)
  end

  local position = res.ahead + 1
  local out = {
    state      = res.state,
    admitted   = admitted,
    position   = position,
    ahead      = res.ahead,
    eta        = res.eta,
    active     = res.active,
    queue_len  = res.queue_len,
    max_active = cfg.max_active,
    -- adaptive: the closer to the front, the faster we come back
    poll_ms    = util.poll_interval(cfg, position, res.queue_len, res.eta),
    heartbeat_interval = cfg.heartbeat_interval,
    target     = target,
  }
  ngx.say(json(out))
end

function _M.release()
  local cfg = config.get()
  no_store()
  ngx.header["Content-Type"] = "application/json; charset=utf-8"

  local sid = util.get_cookie(cfg.sid_cookie)
  if not sid or sid == "" then
    ngx.say(json({ released = false, reason = "no session" }))
    return
  end

  local ip = util.client_ip(cfg)
  local ua = util.user_agent()
  local res, err = session.release_slot(cfg, sid, ip, ua)
  if not res then
    ngx.log(ngx.ERR, "wr: release backend failure: ", tostring(err))
    ngx.status = 503
    ngx.say(json({ released = false, error = tostring(err) }))
    return
  end

  util.clear_cookie(cfg, cfg.sid_cookie)
  ngx.say(json({ released = true, active = res.active, promoted = res.ahead }))
end

function _M.heartbeat()
  local cfg = config.get()
  no_store()
  ngx.header["Content-Type"] = "application/json; charset=utf-8"

  local sid = util.get_cookie(cfg.sid_cookie)
  if not sid or sid == "" then
    ngx.status = 404
    ngx.say(json({ ok = false, reason = "no session" }))
    return
  end

  local ip = util.client_ip(cfg)
  local ua = util.user_agent()
  local res, err = session.heartbeat(cfg, sid, ip, ua)
  if not res then
    ngx.status = 503
    ngx.say(json({ ok = false, error = tostring(err) }))
    return
  end

  if res.state == "missing" or res.state == "expired" then
    -- the queue entry is gone (heartbeat timeout, released or expired)
    ngx.status = 404
    ngx.say(json({ ok = false, state = res.state, reason = "not in queue" }))
    return
  end
  if res.state == "ip_mismatch" then
    ngx.status = 403
    ngx.say(json({ ok = false, state = res.state }))
    return
  end

  if res.renewed == 1 then
    util.set_cookie(cfg, cfg.sid_cookie, sid, cfg.session_ttl)
  end

  local position = res.ahead + 1
  ngx.say(json({
    ok             = true,
    state          = res.state,
    position       = position,
    eta            = res.eta,
    active         = res.active,
    queue_len      = res.queue_len,
    ttl            = cfg.session_ttl,
    poll_ms        = util.poll_interval(cfg, position, res.queue_len, res.eta),
  }))
end

function _M.health()
  local cfg = config.get()
  ngx.header["Content-Type"] = "application/json; charset=utf-8"

  local red, err = redisx.connect(cfg)
  if not red then
    ngx.status = 503
    ngx.say(json({ status = "degraded", redis = "down", error = tostring(err) }))
    return
  end
  local pong = red:ping()
  if not pong then
    redisx.close(red)
    ngx.status = 503
    ngx.say(json({ status = "degraded", redis = "down" }))
    return
  end
  redisx.release(red, cfg)
  ngx.say(json({ status = "ok", redis = "up", fail_mode = cfg.fail_mode }))
end

function _M.stats()
  local cfg = config.get()
  ngx.header["Content-Type"] = "application/json; charset=utf-8"

  local st, err = session.stats(cfg)
  if not st then
    ngx.status = 503
    ngx.say(json({ error = tostring(err) }))
    return
  end

  ngx.shared.wr_cache:set("last_stats", st, 30)
  ngx.say(json({
    active       = st.active,
    queued       = st.queued,
    beats        = st.beats,
    tokens       = st.tokens,
    issued       = st.issued,
    max_active   = cfg.max_active,
    admit_rate   = cfg.admit_rate,
    burst        = cfg.burst,
    session_ttl  = cfg.session_ttl,
    poll_min_ms  = cfg.poll_min_ms,
    poll_max_ms  = cfg.poll_max_ms,
    promote_batch = cfg.promote_batch,
    reap_batch   = cfg.reap_batch,
    heartbeat_timeout = cfg.heartbeat_timeout,
    fail_mode    = cfg.fail_mode,
    key_prefix   = cfg.key_prefix,
    timestamp    = util.now_ms(),
  }))
end

return _M
