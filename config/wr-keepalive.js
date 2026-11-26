/*!
 * waiting-room keepalive (business page side)
 * ------------------------------------------------
 * Drop this file into a page that is served BEHIND the waiting room and
 * include it once:
 *
 *     <script src="/wr-keepalive.js" defer></script>
 *
 * Why you might need it:
 *   The waiting room keeps a lease (an "admitted session") alive on every
 *   request that passes through the gate. A business page that is fully
 *   static, or that the user just stares at (waiting for a flash sale to
 *   start), sends no requests at all - the lease would expire and the slot
 *   would be reclaimed by somebody else.
 *
 *   This script reports "I am still here" on its own, so the slot is kept.
 *
 * What happens if the waiting room is removed / not deployed?
 *   Nothing breaks. The script tag simply 404s (a failed <script> never
 *   affects the rest of the page), and if the file IS served but the
 *   /_wr/heartbeat endpoint is missing, the calls fail and the script
 *   disables itself after a few failures so it does not spam the server.
 *   The business page keeps working exactly as before.
 *
 * Options (set them before the script runs):
 *   window.__WR_KEEPALIVE_INTERVAL__  seconds between reports (default 15)
 *   window.__WR_KEEPALIVE_URL__       endpoint (default /_wr/heartbeat)
 *   window.__WR_KEEPALIVE_MAX_FAILS__ failures before giving up (default 3)
 *
 * The endpoint is idempotent and the cookie is HttpOnly: nothing here needs
 * to read the session token.
 */
(function () {
  var interval = Math.max(5, window.__WR_KEEPALIVE_INTERVAL__ || 15) * 1000;
  var url = window.__WR_KEEPALIVE_URL__ || '/_wr/heartbeat';
  var maxFails = window.__WR_KEEPALIVE_MAX_FAILS__ || 3;
  var failures = 0;
  var disabled = false;
  var timer = null;

  function schedule() {
    if (disabled) return;
    timer = setTimeout(report, interval);
  }

  function report() {
    if (disabled) return;
    if (typeof fetch !== 'function') {
      disable();
      return;
    }
    try {
      fetch(url, {
        method: 'POST',
        credentials: 'same-origin',
        keepalive: true,
        headers: { 'Accept': 'application/json' }
      }).then(function (r) {
        if (!r.ok) throw new Error('status ' + r.status);
        failures = 0;
      }).catch(function () {
        failures += 1;
        if (failures >= maxFails) disable();
      }).then(schedule, schedule);
    } catch (e) {
      failures += 1;
      if (failures >= maxFails) disable();
      else schedule();
    }
  }

  function disable() {
    disabled = true;
    if (timer) clearTimeout(timer);
    timer = null;
    console.info('[waiting-room] keepalive disabled after ' + failures +
                 ' failures - the waiting room endpoint is not available');
  }

  // coming back to the tab: report right away instead of waiting for the
  // next tick (background tabs get their timers throttled by the browser)
  document.addEventListener('visibilitychange', function () {
    if (document.visibilityState === 'visible' && !disabled) {
      if (timer) clearTimeout(timer);
      report();
    }
  });

  report();
})();
