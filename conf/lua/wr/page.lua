-- Waiting room page: position, ETA, adaptive polling, heartbeat,
-- and "leave the queue" when the tab is closed.
local config = require "wr.config"
local session = require "wr.session"
local util = require "wr.util"

local cjson = require "cjson.safe"
local _M = {}

local function target_of(cfg)
  return util.safe_target(ngx.var.arg_u, cfg.default_target)
end

function _M.render()
  local cfg = config.get()
  ngx.header["Cache-Control"] = "no-store, no-cache, must-revalidate"
  ngx.header["Content-Type"] = "text/html; charset=utf-8"

  local target = target_of(cfg)
  local sid = util.get_cookie(cfg.sid_cookie)
  local position, eta, active, queue_len = 1, 0, 0, 0

  if not sid or sid == "" then
    -- no ticket yet: let the protected path issue one
    ngx.status = 302
    ngx.header["Location"] = target
    return ngx.exit(302)
  end

  local ip = util.client_ip(cfg)
  local ua = util.user_agent()
  local res = session.poll(cfg, sid, ip, ua)
  if res then
    if res.state == "admitted" then
      ngx.status = 302
      ngx.header["Location"] = target
      return ngx.exit(302)
    end
    position = res.ahead + 1
    eta = res.eta
    active = res.active
    queue_len = res.queue_len
  end

  local boot = {
    target = target,
    poll_ms = util.poll_interval(cfg, position, queue_len, eta),
    poll_min_ms = cfg.poll_min_ms,
    poll_max_ms = cfg.poll_max_ms,
    heartbeat_interval = cfg.heartbeat_interval,
    position = position,
    eta = eta,
    active = active,
    queue_len = queue_len,
    max_active = cfg.max_active,
    status_url = "/_wr/status",
  }

  local html = [[<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="robots" content="noindex,nofollow">
<title>]] .. util.esc(cfg.page_title) .. [[</title>
<style>
  :root { color-scheme: dark; }
  * { box-sizing: border-box; }
  body {
    margin: 0; min-height: 100vh; display: flex; align-items: center; justify-content: center;
    font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", "PingFang SC", "Hiragino Sans GB",
                 "Microsoft YaHei", Roboto, Helvetica, Arial, sans-serif;
    background: radial-gradient(1200px 600px at 20% -10%, #1d3557 0%, #0b1220 55%, #06090f 100%);
    color: #e8eef7;
  }
  .card {
    width: min(560px, 92vw); padding: 40px 36px; border-radius: 18px;
    background: rgba(255,255,255,.045); border: 1px solid rgba(255,255,255,.09);
    box-shadow: 0 24px 70px rgba(0,0,0,.45); backdrop-filter: blur(6px);
  }
  h1 { font-size: 22px; margin: 0 0 6px; letter-spacing: .5px; }
  .sub { color: #9fb0c8; font-size: 14px; margin-bottom: 26px; }
  .pos { font-size: 76px; font-weight: 700; line-height: 1; letter-spacing: -2px;
         background: linear-gradient(92deg, #7dd3fc, #a78bfa 70%);
         -webkit-background-clip: text; background-clip: text; color: transparent; }
  .pos small { font-size: 20px; color: #9fb0c8; -webkit-text-fill-color: #9fb0c8; margin-left: 8px; }
  .row { display: flex; gap: 26px; margin: 24px 0 8px; flex-wrap: wrap; }
  .metric { flex: 1 1 120px; }
  .metric .k { font-size: 12px; text-transform: uppercase; letter-spacing: 1.1px; color: #7f92ad; }
  .metric .v { font-size: 22px; font-weight: 600; margin-top: 4px; }
  .bar { height: 6px; border-radius: 999px; background: rgba(255,255,255,.08); overflow: hidden; margin: 22px 0 14px; }
  .bar > i { display: block; height: 100%; width: 35%; border-radius: 999px;
             background: linear-gradient(90deg, #38bdf8, #818cf8); animation: slide 1.6s ease-in-out infinite; }
  @keyframes slide { 0% { transform: translateX(-100%);} 100% { transform: translateX(300%);} }
  .foot { color: #6f829c; font-size: 12.5px; margin-top: 16px; line-height: 1.7; }
  .dot { display: inline-block; width: 7px; height: 7px; border-radius: 50%; background: #34d399;
         margin-right: 7px; animation: pulse 1.4s infinite; }
  @keyframes pulse { 0%,100% { opacity: .35; } 50% { opacity: 1; } }
  .btn { display: inline-block; margin-top: 18px; padding: 9px 16px; border-radius: 10px;
         border: 1px solid rgba(255,255,255,.14); color: #cfe0f5; text-decoration: none; font-size: 13px; }
  .btn:hover { background: rgba(255,255,255,.06); }
  .hidden { display: none; }
  #gone { border: 1px solid rgba(255,255,255,.12); border-radius: 12px; padding: 18px 20px;
          margin-top: 18px; background: rgba(255,255,255,.04); color: #cfe0f5; font-size: 14px; line-height: 1.8; }
  #gone h2 { font-size: 16px; margin: 0 0 6px; }
  #gone p { margin: 0 0 10px; color: #9fb0c8; }
  .dim .pos, .dim .bar { opacity: .25; }
</style>
</head>
<body>
<div class="card" id="card">
  <h1>]] .. util.esc(cfg.page_title) .. [[</h1>
  <div class="sub">当前访问量超过承载能力，已为你保留排队位置</div>

  <div class="pos"><span id="pos">]] .. tostring(position) .. [[</span><small>位</small></div>

  <div class="row">
    <div class="metric"><div class="k">预计等待</div><div class="v" id="eta">]] .. tostring(eta) .. [[ 秒</div></div>
    <div class="metric"><div class="k">在线名额</div><div class="v" id="active">]] .. tostring(active) .. [[ / ]] .. tostring(cfg.max_active) .. [[</div></div>
  </div>

  <div class="bar"><i></i></div>

  <div class="foot"><span class="dot"></span>页面会自动刷新，无需手动操作。请保持此标签页开启。<br>
    关闭页面或 ]] .. tostring(cfg.heartbeat_timeout) .. [[ 秒没有心跳，你会自动退出排队并释放位置。<br>
    下次刷新：<span id="next">]] .. tostring(boot.poll_ms / 1000) .. [[</span> 秒（位置越靠前刷新越快）</div>

  <a class="btn" href="#" id="leave">释放当前位置并离开</a>

  <div id="gone" class="hidden">
    <h2>已退出排队</h2>
    <p id="gone-msg">你的排队位置已经失效。</p>
    <a class="btn" id="again" href="]] .. util.esc(target) .. [[">重新进入</a>
  </div>
</div>
<script>
window.__WR__ = ]] .. (cjson.encode(boot) or "{}") .. [[;
(function () {
  var boot = window.__WR__;
  var posEl = document.getElementById('pos');
  var etaEl = document.getElementById('eta');
  var actEl = document.getElementById('active');
  var nextEl = document.getElementById('next');
  var leaveEl = document.getElementById('leave');
  var goneEl = document.getElementById('gone');
  var goneMsg = document.getElementById('gone-msg');
  var cardEl = document.getElementById('card');
  var timer = null;
  var admitted = false;

  function fmt(sec) {
    if (!sec || sec <= 0) return '即将进入';
    if (sec < 60) return sec + ' 秒';
    var m = Math.floor(sec / 60), s = sec % 60;
    if (m < 60) return m + ' 分 ' + s + ' 秒';
    return Math.floor(m / 60) + ' 小时 ' + (m % 60) + ' 分';
  }

  function showGone(msg) {
    if (admitted) return;
    if (timer) { clearTimeout(timer); timer = null; }
    goneMsg.textContent = msg || '你的排队位置已经失效。';
    goneEl.classList.remove('hidden');
    cardEl.classList.add('dim');
  }

  // ---- keep alive -------------------------------------------------------
  // The queue slot is kept alive by REQUESTS, not by user interaction.
  // Someone staring at the page waiting for the sale to start is still in
  // the queue even if they do not touch the mouse for minutes.
  //
  // The poll loop below already keeps sending requests, so the slot
  // survives as long as the tab is open. Two extra triggers make that
  // robust against browser background throttling (a hidden tab may get its
  // timers throttled down to once per minute):
  //   * the tab becomes visible again  -> heartbeat right away
  //   * the user interacts with the page -> heartbeat right away
  var lastBeat = 0;
  function beat(force) {
    var now = Date.now();
    if (!force && now - lastBeat < 5000) return;
    lastBeat = now;
    heartbeat();
  }

  // heartbeat: proves we are still waiting, and keeps the queue slot
  function heartbeat() {
    fetch('/_wr/heartbeat', {
      method: 'POST', credentials: 'same-origin', keepalive: true,
      headers: { 'Accept': 'application/json' }
    }).then(function (r) { return r.json(); }).then(function (d) {
      if (d && d.ok === false && (d.state === 'expired' || d.state === 'missing')) {
        showGone('心跳超时，你已自动退出排队。');
      }
    }).catch(function () {});
  }

  // A hidden tab gets throttled anyway, so poll slower but never stop:
  // a stopped tab would look exactly like a dead user.
  function beatDelay() {
    var base = Math.max(1, boot.heartbeat_interval) * 1000;
    if (document.visibilityState === 'hidden') {
      base = Math.max(base, 20000);
    }
    return base;
  }

  function scheduleBeat() {
    setTimeout(function () { beat(true); scheduleBeat(); }, beatDelay());
  }

  document.addEventListener('visibilitychange', function () {
    if (document.visibilityState === 'visible') {
      beat(true);
      tick();                       // refresh the position immediately
    }
  });

  ['pointerdown', 'keydown', 'wheel', 'touchstart'].forEach(function (ev) {
    window.addEventListener(ev, function () { beat(false); }, { passive: true });
  });

  function tick() {
    fetch(boot.status_url + '?u=' + encodeURIComponent(boot.target), {
      credentials: 'same-origin', cache: 'no-store', headers: { 'Accept': 'application/json' }
    }).then(function (r) { return r.json(); }).then(function (d) {
      if (!d) { timer = setTimeout(tick, boot.poll_ms); return; }
      if (d.admitted) {
        admitted = true;               // do not release the slot we just got
        window.location.replace(d.target || boot.target);
        return;
      }
      if (d.state === 'expired' || d.state === 'unknown') {
        showGone('你的排队位置已经失效。');
        return;
      }
      posEl.textContent = d.position;
      etaEl.textContent = fmt(d.eta);
      actEl.textContent = d.active + ' / ' + d.max_active;
      var wait = d.poll_ms || boot.poll_ms;
      nextEl.textContent = (wait / 1000).toFixed(1);
      timer = setTimeout(tick, wait);
    }).catch(function () {
      timer = setTimeout(tick, boot.poll_ms);
    });
  }

  // Leaving the queue: tell the server as soon as the tab goes away.
  //
  // sendBeacon is BEST EFFORT: the request is dropped when the browser
  // process is killed (force quit, crash, OOM) or the network is gone.
  // That is why the heartbeat timeout (WR_HEARTBEAT_TIMEOUT) stays as the
  // guaranteed fallback: the queue entry dies on its own even if this
  // signal never arrives.
  //
  // Fallback chain: sendBeacon -> fetch(keepalive) -> image GET.
  // All three hit the same idempotent endpoint, so a duplicate is harmless.
  var signalled = false;
  function signalLeave() {
    if (admitted || signalled) return;
    signalled = true;
    var url = '/_wr/release';
    if (navigator.sendBeacon) {
      try {
        if (navigator.sendBeacon(url)) return;
      } catch (e) {}
    }
    try {
      fetch(url, { method: 'POST', credentials: 'same-origin', keepalive: true });
      return;
    } catch (e) {}
    try { new Image().src = url + '?t=' + Date.now(); } catch (e) {}
  }

  // pagehide fires for a real unload AND for the bfcache snapshot; the
  // persisted flag tells the two apart. A page parked in bfcache is still
  // alive, so it must keep its queue slot.
  window.addEventListener('pagehide', function (ev) {
    if (ev && ev.persisted) return;
    signalLeave();
  });
  window.addEventListener('beforeunload', signalLeave);

  leaveEl.addEventListener('click', function (e) {
    e.preventDefault();
    fetch('/_wr/release', { credentials: 'same-origin' }).finally(function () {
      showGone('你已主动退出排队，位置已释放。');
    });
  });

  timer = setTimeout(tick, boot.poll_ms);
  scheduleBeat();
})();
</script>
</body>
</html>]]

  ngx.print(html)
end

return _M
