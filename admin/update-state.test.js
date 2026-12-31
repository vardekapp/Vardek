const { test } = require('node:test');
const assert = require('node:assert/strict');
const { classify } = require('./update-state.js');
const base = { currentVersion: '1.0.17' };
test('only explicit successful state reports up to date', () => {
  assert.equal(classify({ ...base, state: 'upToDate' }), 'upToDate');
  for (const result of [null, {}, { ...base, available: false }, { ...base, state: 'unknown' }, { ...base, state: 'failed' }]) {
    assert.equal(classify(result), 'failed');
  }
});
test('updates require validated release destination', () => {
  const result = { ...base, state: 'updateAvailable', latestVersion: '1.0.18', releaseURL: 'https://github.com/vardekapp/Vardek/releases/tag/v1.0.18' };
  assert.equal(classify(result), 'updateAvailable');
  for (const releaseURL of [undefined, 'javascript:alert(1)', 'https://evil.example/', result.releaseURL + '\n', result.releaseURL + '?redirect=evil']) {
    assert.equal(classify({ ...result, releaseURL }), 'failed');
  }
});
const fs = require('node:fs');
const vm = require('node:vm');
test('Admin blocks overlapping checks, clears stale install, and recovers from HTTP failure', async () => {
  const html = fs.readFileSync(__dirname + '/index.html', 'utf8');
  const js = fs.readFileSync(__dirname + '/system.js', 'utf8');
  const start = js.indexOf('  el("upd-check").addEventListener');
  const end = js.indexOf('  window.addEventListener("vardek:config"', start);
  const nodes = {};
  const el = (id) => nodes[id] ||= { addEventListener: function (_, fn) { this.click = fn; }, removeAttribute: function (name) { delete this[name]; } };
  let resolve, calls = 0, opens = 0;
  const ADMIN = { 'X-Vardek-Relay': '1', 'X-Vardek-Admin': '1' };   // the real one is a top-level const in system.js
  vm.runInNewContext(js.slice(start, end), {
    el, ADMIN, UpdateState: { classify }, window: { open: () => opens++ },
    fetch: (url, opts) => {
      calls++;
      assert.equal(url, '/api/update/check');
      assert.equal(opts.headers, ADMIN);   // the route is Admin-only
      return new Promise(r => { resolve = r; });
    },
  });
  el('upd-install').href = 'https://stale.example/';
  el('upd-check').click();
  el('upd-check').click();
  assert.equal(calls, 1);
  assert.equal(el('upd-install').href, undefined);
  resolve({ ok: false });
  await new Promise(setImmediate);
  assert.equal(el('upd-check').disabled, false);
  assert.match(el('upd-status').textContent, /Check failed/);
  assert.equal(el('upd-result').hidden, true);
  el('upd-check').click();
  resolve({ ok: true, json: async () => ({ ...base, state: 'updateAvailable', latestVersion: '1.0.18', notes: '<img onerror="evil()">', releaseURL: 'https://github.com/vardekapp/Vardek/releases/tag/v1.0.18' }) });
  await new Promise(setImmediate);
  assert.equal(el('upd-notes').textContent, '<img onerror="evil()">');
  assert.equal(el('upd-result').hidden, false);
  assert.equal(opens, 0);
  assert.equal(el('upd-install').href, 'https://github.com/vardekapp/Vardek/releases/tag/v1.0.18');
  assert.match(html, /<a id="upd-install" target="_self" rel="noopener noreferrer">/);
});
