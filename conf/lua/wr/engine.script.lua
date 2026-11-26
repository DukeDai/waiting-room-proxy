-- ============================================================
-- Waiting-room engine (runs inside Redis, atomic).
-- Single source of truth: loaded by wr/engine.lua and also
-- directly executable with:  redis-cli --eval engine.script.lua ...
--
-- KEYS: sessions queue seq bucket queue_ts queue_hb
-- ARGV: cmd now sid ttl_ms promo_ms max_active rate burst avg_ms
--       prefix ip ua max_queue queue_ttl bind_ip
--       hb_timeout_ms reap_batch promote_batch
-- RET:  { state, active, ahead, eta|ticket, ttl|ticket, queue_len }
--
-- states: admitted | queued | expired | missing | released
--         ip_mismatch | queue_full | reaped | ok
-- ============================================================
local cmd        = ARGV[1]
local now        = tonumber(ARGV[2])
local sid        = ARGV[3]
local ttl_ms     = tonumber(ARGV[4])
local promo_ms   = tonumber(ARGV[5])
local max_active = tonumber(ARGV[6])
local rate       = tonumber(ARGV[7])
local burst      = tonumber(ARGV[8])
local avg_ms     = tonumber(ARGV[9])
local prefix     = ARGV[10]
local ip         = ARGV[11]
local ua         = ARGV[12]
local max_queue  = tonumber(ARGV[13])
local queue_ttl  = tonumber(ARGV[14])
local bind_ip    = tonumber(ARGV[15]) or 0
local hb_timeout = tonumber(ARGV[16]) or 30000
local reap_batch = tonumber(ARGV[17]) or 1000
local promote_batch = tonumber(ARGV[18]) or 500

local sessions = KEYS[1]
local queue    = KEYS[2]
local seq      = KEYS[3]
local bucket   = KEYS[4]
local queue_ts = KEYS[5]
local queue_hb = KEYS[6]

local function i(n) return string.format('%d', n) end
local now_s   = i(now)
local ttl_s   = i(ttl_ms)
local promo_s = i(promo_ms)

local function sk(id) return prefix .. ':session:' .. id end

local function active() return redis.call('ZCARD', sessions) end
local function queue_len() return redis.call('ZCARD', queue) end

-- Reclaim expired leases and stale queue entries.
-- Both cleanups are BATCHED: without a limit a backlog of 100k expired
-- entries would block the single threaded redis for tens of milliseconds.
local function reap()
  redis.call('ZREMRANGEBYSCORE', sessions, '-inf', now_s)

  -- queue entries that waited longer than queue_ttl
  -- NOTE: ZREMRANGEBYSCORE has no LIMIT option, so the batch is selected
  -- with ZRANGEBYSCORE and removed member by member.
  local stale = redis.call('ZRANGEBYSCORE', queue_ts, '-inf', i(now - queue_ttl),
                           'LIMIT', 0, reap_batch)
  for n = 1, #stale do
    redis.call('ZREM', queue, stale[n])
    redis.call('ZREM', queue_ts, stale[n])
    redis.call('ZREM', queue_hb, stale[n])
    redis.call('DEL', sk(stale[n]))
  end

  -- queued visitors that stopped sending heartbeats
  local dead = redis.call('ZRANGEBYSCORE', queue_hb, '-inf', i(now - hb_timeout),
                           'LIMIT', 0, reap_batch)
  for n = 1, #dead do
    redis.call('ZREM', queue, dead[n])
    redis.call('ZREM', queue_ts, dead[n])
    redis.call('ZREM', queue_hb, dead[n])
    redis.call('DEL', sk(dead[n]))
  end
end

-- token bucket: refilled at rate tokens/second, capped at burst
local function take_tokens(n)
  if rate <= 0 then return n end
  local tokens = tonumber(redis.call('HGET', bucket, 'tokens'))
  local ts     = tonumber(redis.call('HGET', bucket, 'ts'))
  if not tokens or not ts then
    tokens = burst
    ts = now
  end
  local elapsed = (now - ts) / 1000.0
  if elapsed > 0 then
    tokens = math.min(burst, tokens + elapsed * rate)
  end
  local got = math.floor(tokens)
  if got > n then got = n end
  tokens = tokens - got
  redis.call('HSET', bucket, 'tokens', tostring(tokens), 'ts', now_s)
  redis.call('PEXPIRE', bucket, 60000)
  return got
end

local function grant(id, ttl)
  -- a queued visitor keeps the ip/ua captured when it entered the queue:
  -- promote_heads runs on behalf of whoever triggered it
  local stored_ip = redis.call('HGET', sk(id), 'ip')
  local stored_ua = redis.call('HGET', sk(id), 'ua')
  redis.call('ZADD', sessions, i(now + ttl), id)
  if stored_ip and stored_ip ~= '' then
    redis.call('HSET', sk(id), 'admitted_at', now_s)
  else
    redis.call('HSET', sk(id), 'admitted_at', now_s, 'ip', ip, 'ua', ua)
  end
  if not stored_ua or stored_ua == '' then
    redis.call('HSET', sk(id), 'ua', ua)
  end
  redis.call('PEXPIRE', sk(id), ttl)
  redis.call('ZREM', queue, id)
  redis.call('ZREM', queue_ts, id)
  redis.call('ZREM', queue_hb, id)
end

-- promote queue heads into freed capacity: FIFO only, bounded per call
local function promote_heads()
  if queue_len() == 0 then return 0 end
  local free = max_active - active()
  if free <= 0 then return 0 end
  if free > promote_batch then free = promote_batch end
  local got = take_tokens(free)
  if got <= 0 then return 0 end
  local heads = redis.call('ZRANGE', queue, 0, got - 1)
  for n = 1, #heads do
    grant(heads[n], promo_ms)
  end
  return #heads
end

local function eta_for(ahead)
  if ahead <= 0 then return 0 end
  local by_rate = nil
  if rate > 0 then by_rate = ahead / rate end
  local by_cap = nil
  if max_active > 0 then by_cap = (ahead * avg_ms / 1000.0) / max_active end
  local e = nil
  if by_rate and by_cap then
    e = math.max(by_rate, by_cap)
  else
    e = by_rate or by_cap or ahead
  end
  return math.ceil(e)
end

-- Renew a lease, but only when less than half of it is left.
--
-- The browser cookie carries Max-Age = ttl, so the cookie and the server
-- lease expire at the SAME absolute moment. Renewing both together keeps
-- them aligned: the browser can never drop the cookie while the server
-- session is still alive (that would lose the queue position).
local function renew_lease(id, existing_score)
  local remaining = tonumber(existing_score) - now
  if remaining < ttl_ms / 2 then
    redis.call('ZADD', sessions, i(now + ttl_ms), id)
    redis.call('PEXPIRE', sk(id), ttl_ms)
    return remaining, 1
  end
  return remaining, 0
end

-- optional session pinning: a session may only be reused from the same client ip
local function ip_matches(sid)
  if bind_ip ~= 1 then return true end
  local stored = redis.call('HGET', sk(sid), 'ip')
  if not stored or stored == '' then return true end
  return stored == ip
end

reap()

if cmd == 'reap' then
  return {'reaped', i(active()), i(queue_len()), '0', '0', '0'}
end

if cmd == 'release' then
  -- leaving the queue or releasing an admission frees the slot and, when the
  -- visitor was still queued, drops the queue entry as well
  redis.call('ZREM', sessions, sid)
  redis.call('DEL', sk(sid))
  redis.call('ZREM', queue, sid)
  redis.call('ZREM', queue_ts, sid)
  redis.call('ZREM', queue_hb, sid)
  local promoted = promote_heads()
  return {'released', i(active()), i(promoted), '0', '0', i(queue_len())}
end

local existing = redis.call('ZSCORE', sessions, sid)

if cmd == 'hb' then
  -- heartbeat: keeps a queued visitor alive, renews an admitted session
  if existing then
    if not ip_matches(sid) then
      return {'ip_mismatch', i(active()), '0', '0', '0', i(queue_len())}
    end
    local remaining, renewed = renew_lease(sid, existing)
    return {'ok', i(active()), '0', '0', i(ttl_ms / 1000), i(queue_len()),
            i(remaining), tostring(renewed)}
  end
  local r = redis.call('ZRANK', queue, sid)
  if r == false then
    return {'missing', i(active()), '0', '0', '0', i(queue_len())}
  end
  redis.call('ZADD', queue_hb, now_s, sid)
  redis.call('PEXPIRE', sk(sid), queue_ttl)
  return {'queued', i(active()), i(r), i(eta_for(r)), '0', i(queue_len()),
          i(queue_ttl * 1000 - now), '0'}
end

if cmd == 'renew' then
  if existing then
    if not ip_matches(sid) then
      return {'ip_mismatch', i(active()), '0', '0', '0', i(queue_len())}
    end
    local remaining, renewed = renew_lease(sid, existing)
    return {'ok', i(active()), '0', '0', i(ttl_ms / 1000), i(queue_len()),
            i(remaining), tostring(renewed)}
  end
  return {'missing', i(active()), '0', '0', '0', i(queue_len())}
end

-- already admitted: renew the lease (a promoted visitor gets the full ttl)
if existing then
  if not ip_matches(sid) then
    return {'ip_mismatch', i(active()), '0', '0', '0', i(queue_len())}
  end
  local remaining, renewed = renew_lease(sid, existing)
  return {'admitted', i(active()), '0', '0', i(ttl_ms / 1000), i(queue_len()),
          i(remaining), tostring(renewed)}
end

local rank = redis.call('ZRANK', queue, sid)
if rank == false then rank = nil end

if rank then
  -- a poll is proof the visitor is still on the page: refresh the heartbeat
  redis.call('ZADD', queue_hb, now_s, sid)
  -- the server fills the free slots with the heads in line, so a slot freed
  -- by an expiring lease is reused without anybody waiting for a refresh
  promote_heads()
  rank = redis.call('ZRANK', queue, sid)
  if rank == false then rank = nil end
  if not rank then
    return {'admitted', i(active()), '0', '0', i(ttl_ms / 1000), i(queue_len())}
  end
  return {'queued', i(active()), i(rank), i(eta_for(rank)), '0', i(queue_len())}
end

if cmd == 'poll' then
  return {'expired', i(active()), '0', '0', '0', i(queue_len())}
end

-- cmd == 'admit', brand new arrival
if active() < max_active and take_tokens(1) >= 1 then
  grant(sid, ttl_ms)
  return {'admitted', i(active()), '0', '0', i(ttl_ms / 1000), i(queue_len())}
end

if max_queue > 0 and queue_len() >= max_queue then
  return {'queue_full', i(active()), '0', '0', '0', i(queue_len())}
end

local ticket = redis.call('INCR', seq)
redis.call('ZADD', queue, ticket, sid)
redis.call('ZADD', queue_ts, now_s, sid)
redis.call('ZADD', queue_hb, now_s, sid)
redis.call('HSET', sk(sid), 'queued_at', now_s, 'ticket', i(ticket), 'ip', ip, 'ua', ua)
redis.call('PEXPIRE', sk(sid), queue_ttl)
local newrank = redis.call('ZRANK', queue, sid)
return {'queued', i(active()), i(newrank), i(eta_for(newrank)), i(ticket), i(queue_len())}
