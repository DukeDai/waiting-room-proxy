-- Orchestration layer: maps engine replies to service semantics.
local redisx = require "wr.redis"
local engine = require "wr.engine"
local util = require "wr.util"

local _M = {}

local function keys(cfg)
  local p = cfg.key_prefix
  return {
    p .. ':sessions',
    p .. ':queue',
    p .. ':seq',
    p .. ':bucket',
    p .. ':queue_ts',
    p .. ':queue_hb',
  }
end

local function parse(res)
  if type(res) ~= "table" then return nil, "unexpected engine reply" end
  local t = {
    state     = res[1],
    active    = tonumber(res[2]) or 0,
    ahead     = tonumber(res[3]) or 0,
    eta       = tonumber(res[4]) or 0,
    ticket    = tonumber(res[5]) or 0,
    queue_len = tonumber(res[6]) or 0,
    remaining = tonumber(res[7]) or 0,
    renewed   = tonumber(res[8]) or 0,
  }
  return t
end

-- Run the atomic engine script. Returns parsed result or nil, err.
function _M.run(cfg, cmd, sid, ip, ua)
  local red, cerr = redisx.connect(cfg)
  if not red then return nil, cerr end

  local k = keys(cfg)
  local args = {
    cmd,
    tostring(util.now_ms()),
    sid,
    tostring(cfg.session_ttl * 1000),
    tostring(cfg.promo_ttl * 1000),
    tostring(cfg.max_active),
    tostring(cfg.admit_rate),
    tostring(cfg.burst),
    tostring(cfg.avg_session * 1000),
    cfg.key_prefix,
    ip or "",
    ua or "",
    tostring(cfg.max_queue),
    tostring(cfg.queue_ttl * 1000),
    tostring(cfg.bind_ip and 1 or 0),
    tostring(cfg.heartbeat_timeout * 1000),
    tostring(cfg.reap_batch),
    tostring(cfg.promote_batch),
  }

  local function do_eval(script, is_sha)
    local res, err
    if is_sha then
      res, err = red:evalsha(script, 6, k[1], k[2], k[3], k[4], k[5], k[6], unpack(args))
    else
      res, err = red:eval(script, 6, k[1], k[2], k[3], k[4], k[5], k[6], unpack(args))
    end
    return res, err
  end

  local res, err
  if engine.sha then
    res, err = do_eval(engine.sha, true)
    if not res then
      -- NOSCRIPT (cache miss / restart) or transport error -> fall back to full EVAL
      res, err = do_eval(engine.SCRIPT, false)
    end
  else
    res, err = do_eval(engine.SCRIPT, false)
  end

  if not res then
    redisx.close(red)
    return nil, err or "engine eval failed"
  end

  redisx.release(red, cfg)
  return parse(res)
end

function _M.admit(cfg, sid, ip, ua)
  return _M.run(cfg, "admit", sid, ip, ua)
end

function _M.poll(cfg, sid, ip, ua)
  return _M.run(cfg, "poll", sid, ip, ua)
end

function _M.renew(cfg, sid, ip, ua)
  return _M.run(cfg, "renew", sid, ip, ua)
end

-- heartbeat: keeps a queued visitor in the queue, renews an admitted session
function _M.heartbeat(cfg, sid, ip, ua)
  return _M.run(cfg, "hb", sid, ip, ua)
end

function _M.release_slot(cfg, sid, ip, ua)
  return _M.run(cfg, "release", sid, ip, ua)
end

function _M.reap(cfg)
  return _M.run(cfg, "reap", "reaper", "", "")
end

-- runtime metrics for /__wr/stats
function _M.stats(cfg)
  local red, err = redisx.connect(cfg)
  if not red then return nil, err end

  local p = cfg.key_prefix
  local active = red:zcard(p .. ':sessions')
  local queued = red:zcard(p .. ':queue')
  local beats = red:zcard(p .. ':queue_hb')
  local tokens = red:hget(p .. ':bucket', 'tokens')
  local ts = red:hget(p .. ':bucket', 'ts')
  local seq = red:get(p .. ':seq')

  redisx.release(red, cfg)

  if not active then return nil, "redis read failed" end
  return {
    active = active,
    queued = queued,
    beats = beats,
    tokens = tonumber(tokens) or 0,
    bucket_ts = tonumber(ts) or 0,
    issued = tonumber(seq) or 0,
  }
end

return _M
