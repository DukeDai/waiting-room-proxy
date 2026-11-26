#!/usr/bin/env node
/* Unit test for config/wr-keepalive.js: the circuit breaker must stop the
 * reporting once the waiting room endpoint is gone, so a removed waiting
 * room cannot spam the origin.
 *
 *   node scripts/_test_keepalive.js
 */
'use strict';

const fs = require('fs');
const path = require('path');
const vm = require('vm');

const SRC = path.join(__dirname, '..', 'config', 'wr-keepalive.js');

let passed = 0;
let failed = 0;

function check(name, cond) {
  if (cond) {
    console.log('  \x1b[32mPASS\x1b[0m ' + name);
    passed++;
  } else {
    console.log('  \x1b[31mFAIL\x1b[0m ' + name);
    failed++;
  }
}

function settle() {
  return new Promise((resolve) => setImmediate(() => setImmediate(resolve)));
}

function run(responder, opts) {
  opts = opts || {};
  const calls = [];
  const timers = [];
  const logs = [];

  const sandbox = {
    console: { info: (m) => logs.push(String(m)), warn: () => {}, error: () => {} },
    setTimeout: (fn) => { timers.push(fn); return timers.length; },
    clearTimeout: () => {},
    Date: Date,
    Math: Math,
    window: Object.assign({
      __WR_KEEPALIVE_INTERVAL__: 5,
      __WR_KEEPALIVE_MAX_FAILS__: 3
    }, opts.window || {}),
    document: {
      visibilityState: 'visible',
      addEventListener: () => {}
    },
    fetch: (url, init) => {
      calls.push({ url: url, init: init });
      return responder(url, init, calls.length);
    }
  };
  sandbox.window.fetch = sandbox.fetch;

  vm.createContext(sandbox);
  vm.runInContext(fs.readFileSync(SRC, 'utf8'), sandbox, { filename: SRC });

  return settle().then(() => ({ calls: calls, timers: timers, logs: logs }));
}

// fire the scheduled ticks, letting the promise chain settle in between
function drive(r, times) {
  let chain = Promise.resolve();
  for (let i = 0; i < times; i++) {
    chain = chain.then(() => {
      const fn = r.timers.shift();
      if (fn) fn();
      return settle();
    });
  }
  return chain.then(() => r);
}

async function main() {
  console.log('keepalive circuit breaker test');

  let r = await run(() => Promise.reject(new Error('404')));
  check('first report was attempted', r.calls.length === 1);
  check('endpoint is the waiting room heartbeat', r.calls[0].url === '/_wr/heartbeat');
  check('report is a POST with same-origin credentials',
        r.calls[0].init.method === 'POST' &&
        r.calls[0].init.credentials === 'same-origin');

  r = await run(() => Promise.reject(new Error('404')));
  r = await drive(r, 8);
  check('stops reporting after the failure limit', r.calls.length <= 3);
  check('disables itself with a console note',
        r.logs.some((l) => l.indexOf('keepalive disabled') >= 0));

  r = await run(() => Promise.resolve({ ok: true, status: 200 }));
  check('a healthy endpoint is reported once', r.calls.length === 1);
  check('no disable message when healthy',
        !r.logs.some((l) => l.indexOf('keepalive disabled') >= 0));

  r = await run(() => Promise.resolve({ ok: false, status: 503 }));
  r = await drive(r, 8);
  check('a failing status code also trips the breaker',
        r.logs.some((l) => l.indexOf('keepalive disabled') >= 0));

  console.log('-------------------------------------------');
  console.log('passed: ' + passed + '   failed: ' + failed);
  process.exit(failed === 0 ? 0 : 1);
}

main();
