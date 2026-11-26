-- Environment-driven configuration. Read once at init_by_lua.
local _M = {}
local conf = {}

local function env(name) return os.getenv(name) end

local function sdef(name, default)
  local v = env(name)
  if v == nil or v == '' then return default end
  return v
end

local function ndef(name, default)
  local v = tonumber(env(name))
  if v == nil then return default end
  return v
end

local function bdef(name, default)
  local v = env(name)
  if v == nil or v == '' then return default end
  v = v:lower()
  return v == '1' or v == 'true' or v == 'yes' or v == 'on'
end

local function ldef(name)
  local out = {}
  local v = env(name)
  if v == nil then return out end
  for item in string.gmatch(v, '[^,]+') do
    item = item:gsub('^%s+', ''):gsub('%s+$', '')
    if item ~= '' then out[#out + 1] = item end
  end
  return out
end

function _M.init()
  local rate = ndef('WR_ADMIT_RATE', 10)
  local fail = sdef('WR_FAIL_MODE', 'open'):lower()
  if fail ~= 'open' and fail ~= 'closed' then fail = 'open' end

  conf = {
    enabled            = bdef('WR_ENABLED', true),

    redis_host         = sdef('WR_REDIS_HOST', '127.0.0.1'),
    redis_port         = ndef('WR_REDIS_PORT', 6379),
    redis_password     = sdef('WR_REDIS_PASSWORD', ''),
    redis_db           = ndef('WR_REDIS_DB', 0),
    redis_timeout      = ndef('WR_REDIS_TIMEOUT', 500),
    redis_keepalive    = ndef('WR_REDIS_KEEPALIVE', 60000),
    sentinel_master    = sdef('WR_REDIS_SENTINEL_MASTER', ''),
    sentinel_host      = sdef('WR_REDIS_SENTINEL_HOST', '127.0.0.1'),
    sentinel_port      = ndef('WR_REDIS_SENTINEL_PORT', 26379),

    key_prefix         = sdef('WR_KEY_PREFIX', 'wr:{wr}'),

    max_active         = ndef('WR_MAX_ACTIVE', 100),
    admit_rate         = rate,
    burst              = ndef('WR_BURST', math.max(10, rate)),
    session_ttl        = ndef('WR_SESSION_TTL', 300),
    promo_ttl          = ndef('WR_PROMO_TTL', 60),
    avg_session        = ndef('WR_AVG_SESSION', 300),
    max_queue          = ndef('WR_MAX_QUEUE', 10000),
    queue_ttl          = ndef('WR_QUEUE_TTL', 1800),
    reap_interval      = ndef('WR_REAP_INTERVAL', 5),

    -- adaptive polling: the closer to the front, the faster we poll
    poll_ms            = ndef('WR_POLL_MS', 3000),
    poll_min_ms        = ndef('WR_POLL_MIN_MS', 1000),
    poll_max_ms        = ndef('WR_POLL_MAX_MS', 10000),
    poll_adaptive      = bdef('WR_POLL_ADAPTIVE', true),

    -- heartbeat: a queued visitor that stops talking leaves the queue
    heartbeat_interval = ndef('WR_HEARTBEAT_INTERVAL', 10),
    heartbeat_timeout  = ndef('WR_HEARTBEAT_TIMEOUT', 30),

    -- bounded work per EVAL, so a backlog never blocks redis for long
    reap_batch         = ndef('WR_REAP_BATCH', 1000),
    promote_batch      = ndef('WR_PROMOTE_BATCH', 500),

    fail_mode          = fail,

    sid_cookie         = sdef('WR_SID_COOKIE', 'wr_sid'),
    bypass_cookie      = sdef('WR_BYPASS_COOKIE', 'wr_bypass'),
    bypass_header      = sdef('WR_BYPASS_HEADER', 'x-wr-bypass'):lower(),
    bypass_secret      = sdef('WR_BYPASS_SECRET', ''),
    bypass_ips         = ldef('WR_BYPASS_IPS'),
    bypass_cookies     = ldef('WR_BYPASS_COOKIES'),
    bypass_ua          = ldef('WR_BYPASS_UA'),

    bind_ip            = bdef('WR_BIND_IP', false),
    trust_xff          = bdef('WR_TRUST_XFF', false),

    waiting_room_path  = sdef('WR_WAITING_ROOM_PATH', '/_wr/waiting-room'),
    default_target     = sdef('WR_DEFAULT_TARGET', '/app/'),
    poll_ms            = ndef('WR_POLL_MS', 3000),
    secure_cookie      = bdef('WR_SECURE_COOKIE', false),
    same_site          = sdef('WR_SAME_SITE', 'Lax'),
    page_title         = sdef('WR_PAGE_TITLE', '正在排队'),
  }
  return conf
end

function _M.get()
  if not conf then _M.init() end
  return conf
end

return _M
