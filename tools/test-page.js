#!/usr/bin/env node
/* Smoke test for tailscale/web/tailscale.js without a browser.
 *
 * Runs the real script against a tiny fake DOM and a fake API, then checks the
 * things that broke before: the script boots without errors, the "Update app"
 * button in the banner still works after the banner was rebuilt, and controls
 * get their real state back after an action.
 *
 *   node tools/test-page.js
 */
'use strict';
const fs = require('fs');
const path = require('path');
const src = fs.readFileSync(path.join(__dirname, '..', 'tailscale', 'web', 'tailscale.js'), 'utf8');

let pass = 0, failed = 0;
function ok(desc, cond, extra) {
  if (cond) { pass++; console.log('ok    ' + desc); }
  else { failed++; console.log('FAIL  ' + desc + (extra ? '\n      ' + extra : '')); }
}
const tick = (ms) => new Promise((r) => setTimeout(r, ms || 0));

// ---- fake DOM ---------------------------------------------------------------
const elements = {};
function el(id, tag) {
  if (elements[id]) return elements[id];
  const e = {
    id, tagName: (tag || 'div').toUpperCase(), type: '', name: '', value: '', checked: false, disabled: false,
    textContent: '', _html: '', className: '', style: {}, dataset: {}, listeners: {}, elements: {},
    addEventListener(ev, fn) { (this.listeners[ev] = this.listeners[ev] || []).push(fn); },
    fire(ev, target) { (this.listeners[ev] || []).forEach((fn) => fn({ target: target || this })); },
    querySelectorAll(sel) { return queryAll(sel, this); },
    scrollIntoView() {},
  };
  Object.defineProperty(e, 'innerHTML', {
    get() { return this._html; },
    set(v) {
      this._html = String(v);
      // Buttons written as HTML become new elements, like in a browser.
      this.children = [];
      const re = /<button[^>]*\bid="([^"]+)"[^>]*>/g; let m;
      while ((m = re.exec(this._html))) { const b = { id: m[1], tagName: 'BUTTON', disabled: false, dataset: {} }; this.children.push(b); }
    },
  });
  e.children = [];
  elements[id] = e;
  return e;
}
const BUTTONS = ['ts-login-btn', 'ts-loginurl-btn', 'ts-logout-btn', 'ts-login-show-btn', 'ts-save-btn', 'ts-check-btn',
  'ts-update-btn', 'ts-rollback-btn', 'ts-notify-save-btn', 'ts-notify-test-btn', 'ts-notify-check-btn', 'ts-log-btn'];
const ACT = ['start', 'stop', 'restart', 'status'].map((a) => { const b = el('act-' + a, 'button'); b.dataset.act = a; return b; });
BUTTONS.forEach((id) => el(id, 'button'));
['ts-serve', 'ts-auto-update'].forEach((id) => { el(id, 'input').type = 'checkbox'; });
el('ts-notify', 'select');
const form = el('ts-settings-form', 'form');
['TS_HOSTNAME', 'TS_ACCEPT_ROUTES', 'TS_ACCEPT_DNS', 'TS_ADVERTISE_EXIT_NODE', 'TS_SSH', 'TS_ADVERTISE_ROUTES',
  'TS_EXTRA_UP_ARGS', 'TS_EXTRA_DAEMON_ARGS', 'TS_CHANNEL'].forEach((n) => {
  const f = el('f-' + n, 'input'); f.name = n; f.type = /ROUTES$|HOSTNAME|ARGS|CHANNEL/.test(n) && n !== 'TS_ACCEPT_ROUTES' ? 'text' : 'checkbox';
  form.elements[n] = f;
});
function queryAll(sel, scope) {
  const all = Object.values(elements);
  if (scope && scope.id === 'ts-banner') return sel === 'button' ? scope.children : [];
  if (sel === 'button[data-act]') return ACT;
  if (sel === 'button') return all.filter((e) => e.tagName === 'BUTTON').concat(elements['ts-banner'] ? elements['ts-banner'].children : []);
  if (sel === 'button, input[type=checkbox], select') {
    return all.filter((e) => e.tagName === 'BUTTON' || e.tagName === 'SELECT' || (e.tagName === 'INPUT' && e.type === 'checkbox'))
      .concat(elements['ts-banner'] ? elements['ts-banner'].children : []);
  }
  return [];
}
const root = el('ts-app');
const document = {
  getElementById: (id) => (id === 'ts-app' ? root : el(id)),
  body: { contains: () => true },
};

// ---- fake API ---------------------------------------------------------------
const calls = [];
const state = { previous: '1.80.1', appUpdate: true, appUpdateState: 'idle' };
function reply(action) {
  switch (action) {
    case 'status': return { ok: true, daemon_running: true, tun: true, nat: false, arch: 'arm', installed_version: '1.82.0',
      previous_version: state.previous, updating: false, app_version: '1.0.0',
      status: { BackendState: 'Running', TailscaleIPs: ['100.64.0.7'], Health: [],
        Self: { UserID: 42, DNSName: 'nas.tail0.ts.net.', KeyExpiry: '2099-01-01T00:00:00Z' }, User: { 42: { ID: 42, LoginName: 'me@example.com' } } } };
    case 'settings': return { ok: true, settings: { TS_HOSTNAME: '', TS_ACCEPT_ROUTES: '0', TS_ACCEPT_DNS: '0', TS_ADVERTISE_EXIT_NODE: '0', TS_SSH: '0',
      TS_ADVERTISE_ROUTES: '', TS_EXTRA_UP_ARGS: '', TS_EXTRA_DAEMON_ARGS: '', TS_CHANNEL: 'stable' } };
    case 'notify_status': return { ok: true, mode: 'monthly', auto_update: false, loop_running: true, last_check: '', last_notified: '',
      last_notified_version: '', last_bulletin: '', key_days_left: '', alert_tool: true };
    case 'serve_status': return { ok: true, enabled: false, active: false, url: '', fqdn: '' };
    case 'log': return { ok: true, log: 'log line' };
    case 'check_app_update': return { ok: true, installed: '1.0.0', latest: '1.0.1', update_available: state.appUpdate, url: 'https://example.com/releases' };
    case 'app_update_status': return { ok: true, state: state.appUpdateState, message: 'Downloading…' };
    case 'app_update': state.appUpdateState = 'running'; return { ok: true, output: 'app update started' };
    case 'check_update': return { ok: true, installed: '1.82.0', latest: '1.82.0', update_available: false, downgrade_available: false, channel: 'stable', arch: 'arm' };
    default: return { ok: true, output: action + ' done' };
  }
}
function fetch(url, opts) {
  const action = decodeURIComponent(url.split('action=')[1]);
  calls.push({ action, method: opts.method });
  const j = reply(action);
  return Promise.resolve({ status: 200, text: () => Promise.resolve(JSON.stringify(j)) });
}
const window = { confirm: () => true };
const location = { reload() { location.reloaded = true; } };
const intervals = [];
const fakeSetInterval = (fn, ms) => { intervals.push(fn); return intervals.length; };
const fakeClearInterval = (id) => { intervals[id - 1] = null; };

// ---- run --------------------------------------------------------------------
(async () => {
  let bootError = null;
  try {
    new Function('document', 'window', 'fetch', 'location', 'URLSearchParams', 'setInterval', 'clearInterval', 'setTimeout', 'clearTimeout', src)(
      document, window, fetch, location, URLSearchParams, fakeSetInterval, fakeClearInterval, setTimeout, clearTimeout);
  } catch (e) { bootError = e; }
  ok('script boots without an error', !bootError, bootError && bootError.stack);
  await tick(20);

  const banner = el('ts-banner');
  ok('the banner offers the app update', /ts-app-update-btn/.test(banner.innerHTML), banner.innerHTML);
  ok('login card shows the account', el('ts-login-user').textContent === 'me@example.com', el('ts-login-user').textContent);
  ok('exit-node box is off on a NAS without NAT', form.elements.TS_ADVERTISE_EXIT_NODE.disabled === true);
  ok('roll back is available when there is a previous version', el('ts-rollback-btn').disabled === false);

  // Refresh rebuilds the banner (this is what used to kill the button).
  el('act-status').fire('click');
  await tick(20);
  const before = calls.filter((c) => c.action === 'app_update').length;
  ok('the banner still has the button after a refresh', banner.children.some((b) => b.id === 'ts-app-update-btn'));
  banner.fire('click', banner.children.find((b) => b.id === 'ts-app-update-btn'));
  await tick(20);
  ok('clicking "Update app" after a refresh starts the update', calls.filter((c) => c.action === 'app_update').length === before + 1,
    'app_update calls: ' + calls.filter((c) => c.action === 'app_update').length);
  ok('the update is sent as a POST', (calls.find((c) => c.action === 'app_update') || {}).method === 'POST');
  ok('progress is shown in the banner', /Updating this app/.test(banner.innerHTML), banner.innerHTML);
  ok('controls are off during the app update', el('ts-save-btn').disabled === true && el('ts-serve').disabled === true);

  // While the app update runs, a late answer of the update check must not replace the progress banner.
  el('act-status').fire('click');
  await tick(20);
  ok('progress banner survives a status refresh', /Updating this app/.test(banner.innerHTML), banner.innerHTML);

  // The installer fails: controls come back with their real state.
  state.appUpdateState = 'failed';
  intervals.filter(Boolean).forEach((fn) => fn());
  await tick(20);
  ok('a failed app update is shown', /App update failed/.test(banner.innerHTML), banner.innerHTML);
  ok('controls are back on after the failure', el('ts-save-btn').disabled === false && el('ts-serve').disabled === false);
  ok('"Update now" stays off when there is nothing to update', el('ts-update-btn').disabled === true);
  ok('exit-node box stays off after the controls come back', form.elements.TS_ADVERTISE_EXIT_NODE.disabled === true);

  // No previous version: roll back must stay off after any action.
  state.previous = '';
  el('act-status').fire('click');
  await tick(20);
  el('ts-check-btn').fire('click');
  await tick(20);
  ok('roll back stays off without a previous version', el('ts-rollback-btn').disabled === true);

  console.log('\n== ' + pass + ' passed, ' + failed + ' failed');
  process.exit(failed ? 1 : 0);
})();
