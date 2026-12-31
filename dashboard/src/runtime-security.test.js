const test = require('node:test');
const assert = require('node:assert/strict');
const vm = require('node:vm');
const fs = require('node:fs');
const RuntimeCore = require('./runtime-core.js');

function element(tag = 'div') {
  const e = { tag, children: [], style: {}, dataset: {}, classList: { toggle() {}, add() {}, remove() {} },
    setAttribute() {}, addEventListener() {}, appendChild(child) { this.children.push(child); },
    remove() { this.removed = true; }, postMessage(message) { this.messages.push(message); }, messages: [] };
  if (tag === 'iframe') e.contentWindow = { messages: [], postMessage(message) { this.messages.push(message); } };
  return e;
}
async function start(widgets, options = {}) {
  const nodes = Object.fromEntries(['grid', 'overlay', 'boot'].map(id => [id, element()]));
  const listeners = {};
  const calls = [];
  const cfg = { background: {}, grid: { columns: 1, rows: 1, gutterPx: 0 },
    carousel: { intervalSec: 0 }, actions: options.actions || [{ id: 'safe', label: 'Safe' }],
    widgets: [...widgets.map(w => w.id), ...(options.placementsWithoutWidget || [])].map((id, i) => ({ widgetId: id, instanceId: `instance-${i}`,
      enabled: true, page: 0, slot: { col: 0, row: 0, cols: 1, rows: 1 },
      settings: options.padActions ? { actions: options.padActions } : {} })) };
  const document = { body: element(), head: element(), documentElement: { classList: { add() {}, remove() {} } },
    getElementById(id) { return nodes[id]; }, createElement: element,
    createTextNode(text) { return { textContent: text }; }, addEventListener() {} };
  const hostCalls = [];
  const host = { postMessage(message) {
    hostCalls.push(message);
    if (message.method === 'bootstrap') return options.bootstrap ? options.bootstrap() : Promise.resolve({ widgetScheme: 'vardek-widget' });
    return options.openLink ? options.openLink(message) : Promise.resolve({ opened: true });
  } };
  const window = { innerWidth: 100, innerHeight: 100, addEventListener(type, fn) { (listeners[type] ||= []).push(fn); },
    open() { throw new Error('window.open must never be used'); }, isVardekNative: true,
    vardekNavigationEnforced: true,
    webkit: options.noHost ? undefined : { messageHandlers: { vardekHost: host } } };
  function fetch(url, opts) {
    calls.push({ url, opts });
    if (url === '/api/config') return Promise.resolve({ json: async () => cfg });
    // `options.library` (a function) replaces the reply, e.g. to fail or delay it.
    if (url === '/api/widgets') return (options.library || Promise.resolve.bind(Promise))({ ok: true, json: async () => ({ widgets: [...widgets] }) });
    if (options.helper && url.endsWith("/helper")) return options.helper(url, opts);
    if (options.actionStatus && url.includes("/run")) return Promise.resolve({ status: options.actionStatus });
    return Promise.resolve({ ok: true, status: 204, json: async () => ({ keys: [] }) });
  }
  let socket;
  class WebSocket { static OPEN = 1; readyState = 1; send() {} constructor() { socket = this; } }
  // The runtime posts to widgets through a MessageChannel hop. By default the stand-in delivers
  // at once, so tests read a frame's messages right after the call; pass `options.hops` (an
  // array) to hold each hop until the test runs it.
  class MessageChannel {
    constructor() {
      const port1 = { close() { this.closed = true; } };
      this.port1 = port1;
      if (options.channels) options.channels.push(this);
      this.port2 = { postMessage(data) {
        const deliver = () => { if (!port1.closed) port1.onmessage({ data }); };
        if (options.hops) options.hops.push(deliver); else deliver();
      } };
    }
  }
  vm.runInNewContext(fs.readFileSync(__dirname + '/runtime.js', 'utf8'),
    { document, window, fetch, WebSocket, MessageChannel, RuntimeCore, location: { host: '127.0.0.1:8137' },
      console, URL, clearTimeout, clearInterval,
      // `options.timeouts` (an array) collects one-shot timers for the test to run by hand.
      setTimeout: options.timeouts ? (fn, ms) => { options.timeouts.push({ fn, ms }); return 0; } : setTimeout,
      // `options.intervals` (an array) collects interval callbacks for the test to run by hand.
      // Otherwise timers are real but unref'd: the runtime's queue watchdog runs for the life
      // of the page and must not keep the test process alive.
      setInterval: options.intervals ? (fn, ms) => { options.intervals.push({ fn, ms }); return 0; }
        : (fn, ms) => setInterval(fn, ms).unref() });
  await new Promise(resolve => setImmediate(resolve));
  return { nodes, listeners, calls, hostCalls, cfg, get socket() { return socket; }, message(source, data) { for (const fn of listeners.message || []) fn({ source, data }); } };
}
const tick = () => new Promise(resolve => setImmediate(resolve));
// `approved` mirrors GET /api/widgets: true for bundled widgets and for approved user installations.
const widget = (id, source, installationID, approved = true) => ({ id, source, installationID, approved,
  entry: 'index.html', version: '1', sizes: [{ cols: 1, rows: 1 }], subscriptions: [] });

test('a user installation is mounted only while it is approved', async () => {
  const widgets = [widget('user.one', 'user', 'digest-a', false), widget('__proto__', 'user', 'digest-p', false)];
  const app = await start(widgets);
  assert.equal(app.nodes.grid.children.length, 0);
  assert.equal(app.nodes.overlay.children.length, 2);
  assert.match(app.nodes.overlay.children[0].textContent, /needs approval/);

  widgets[0] = widget('user.one', 'user', 'digest-a', true);
  app.socket.onmessage({ data: JSON.stringify({ type: 'data', channel: 'widgets', payload: {} }) });
  await tick();
  const cell = app.nodes.grid.children[0];
  assert.match(cell.children[0].src, /\/widgets\/user.one\/digest-a\/index.html/);

  // Revoking tears the frame down, and the old window can no longer relay.
  widgets[0] = widget('user.one', 'user', 'digest-a', false);
  app.socket.onmessage({ data: JSON.stringify({ type: 'data', channel: 'widgets', payload: {} }) });
  await tick();
  assert.equal(cell.removed, true);
  app.calls.length = 0;
  app.message(cell.children[0].contentWindow, { type: 'xemd:request', id: 1, method: 'proxy.fetch', payload: { url: 'https://example.com' } });
  assert.equal(app.calls.length, 0);
});

const libraryChanged = (app) => app.socket.onmessage({ data: JSON.stringify({ type: 'data', channel: 'widgets', payload: {} }) });

// The message that announces a revoke is all the dashboard gets. If the list cannot be read
// afterwards, the old answer must not keep a revoked widget running.
for (const [name, failure] of [['fails', () => Promise.reject(new Error('busy'))],
                               ['is refused', () => Promise.resolve({ ok: false, status: 429, json: async () => ({ widgets: [] }) })]]) {
  test('user widgets stop when the library read ' + name + ', and return once it works', async () => {
    const options = { timeouts: [] };
    const app = await start([widget('user.one', 'user', 'digest-a'), widget('com.vardek.clock', 'bundled', 'digest-c')], options);
    const [user, bundled] = app.nodes.grid.children;
    options.library = failure;
    libraryChanged(app);
    await tick();
    assert.equal(user.removed, true);
    assert.notEqual(bundled.removed, true);
    assert.match(app.nodes.overlay.children.at(-1).textContent, /stopped until its approval can be checked/);

    options.library = null;
    assert.equal(options.timeouts.length, 1);
    options.timeouts.shift().fn();
    await tick();
    assert.match(app.nodes.grid.children.at(-1).children[0].src, /\/digest-a\/index.html/);
    assert.equal(options.timeouts.length, 0);
  });
}

test('an older library reply cannot bring a revoked widget back', async () => {
  const widgets = [widget('user.one', 'user', 'digest-a')];
  const options = {};
  const app = await start(widgets, options);
  let answerLate;
  options.library = (reply) => new Promise(resolve => { answerLate = () => resolve({ ok: true, json: async () => ({ widgets: [widget('user.one', 'user', 'digest-a')] }) }); });
  libraryChanged(app);
  options.library = null;
  widgets[0] = widget('user.one', 'user', 'digest-a', false);
  libraryChanged(app);
  await tick();
  const mounted = app.nodes.grid.children.length;
  assert.equal(app.nodes.grid.children[0].removed, true);
  answerLate();
  await tick();
  assert.equal(app.nodes.grid.children.length, mounted);
});

// The daemon folds "bundled" into `approved`, so `approved` is the one rule the client applies.
test('the client mounts a widget only when the daemon says approved, whatever its source', async () => {
  const app = await start([widget('com.vardek.clock', 'bundled', 'digest-c', false)]);
  assert.equal(app.nodes.grid.children.length, 0);
  assert.match(app.nodes.overlay.children[0].textContent, /needs approval/);
});

// A placement naming an Object.prototype member must resolve like any other missing widget. With a
// plain `{}` map, `constructor` finds Object (and `__proto__` finds the prototype, which also reads
// as missing), so only `constructor` distinguishes `{}` from Object.create(null).
test('a placement named after an Object.prototype member is an unknown widget', async () => {
  const app = await start([], { placementsWithoutWidget: ['constructor', 'toString', 'hasOwnProperty'] });
  assert.equal(app.nodes.grid.children.length, 0);
  const texts = app.nodes.overlay.children.map(c => c.textContent);
  assert.equal(texts.length, 3);
  for (const [i, name] of ['constructor', 'toString', 'hasOwnProperty'].entries()) {
    assert.match(texts[i], new RegExp('unknown widget ' + name), texts[i]);
  }
});

test('proxy and secret requests use the source frame installation, ignoring claimed IDs', async () => {
  const app = await start([widget('user.one', 'user', 'digest-a'), widget('user.two', 'user', 'digest-b')]);
  const frames = app.nodes.grid.children.map(c => c.children[0]);
  assert.match(frames[0].src, /\/widgets\/user.one\/digest-a\/index.html/);
  app.message(frames[0].contentWindow, { type: 'xemd:request', id: 1, method: 'proxy.fetch',
    payload: { widgetId: 'user.two', installationID: 'digest-b', url: 'https://example.com' } });
  const proxy = app.calls.find(c => c.url === '/api/proxy');
  assert.equal(JSON.parse(proxy.opts.body).widgetId, 'user.one');
  assert.equal(JSON.parse(proxy.opts.body).installationID, 'digest-a');
  app.message(frames[0].contentWindow, { type: 'xemd:request', id: 2, method: 'secrets.get',
    payload: { widgetId: 'user.two', installationID: 'digest-b', key: 'KEY' } });
  const secret = app.calls.find(c => c.url === '/api/secrets/user.one');
  assert.equal(secret.opts.headers['X-Vardek-Installation'], 'digest-a');
  app.message({}, { type: 'xemd:request', id: 3, method: 'secrets.get', payload: { key: 'KEY' } });
  assert.equal(app.calls.filter(c => c.url.startsWith('/api/secrets/')).length, 1);
});

test('only bundled macro installation receives actions and can invoke widget action route', async () => {
  const app = await start([widget('com.vardek.macro-pad', 'user', 'fake'),
    widget('com.vardek.macro-pad.bogus', 'bundled', 'other')]);
  const frames = app.nodes.grid.children.map(c => c.children[0]);
  app.message(frames[0].contentWindow, { vardek: 'ready' });
  assert.equal(frames[0].contentWindow.messages.find(m => m.vardek === 'init').actions, undefined);
  app.message(frames[0].contentWindow, { vardek: 'action', id: 'safe' });
  assert.equal(app.calls.filter(c => c.url.includes('/run')).length, 0);
});


test('library replacement removes the stale frame before it can relay again', async () => {
  const widgets = [widget('user.one', 'user', 'digest-a')];
  const app = await start(widgets);
  const oldCell = app.nodes.grid.children[0];
  const oldSource = oldCell.children[0].contentWindow;
  widgets[0] = widget('user.one', 'user', 'digest-b');
  app.socket.onmessage({ data: JSON.stringify({ type: 'data', channel: 'widgets', payload: {} }) });
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(oldCell.removed, true);
  const fresh = app.nodes.grid.children.at(-1).children[0];
  assert.match(fresh.src, /\/digest-b\/index.html/);
  app.calls.length = 0;
  app.message(oldSource, { type: 'xemd:request', id: 1, method: 'proxy.fetch', payload: { url: 'https://example.com' } });
  assert.equal(app.calls.length, 0);
  app.message(fresh.contentWindow, { type: 'xemd:request', id: 2, method: 'proxy.fetch', payload: { url: 'https://example.com' } });
  assert.equal(JSON.parse(app.calls[0].opts.body).installationID, 'digest-b');
});

test('bundled Macro Pad uses installation-bound action endpoint', async () => {
  const app = await start([widget('com.vardek.macro-pad', 'bundled', 'digest-m')]);
  const frame = app.nodes.grid.children[0].children[0];
  app.message(frame.contentWindow, { vardek: 'ready' });
  assert.equal(frame.contentWindow.messages.find(m => m.vardek === 'init').actions[0].id, 'safe');
  app.message(frame.contentWindow, { vardek: 'action', id: 'safe' });
  const call = app.calls.find(c => c.url.endsWith('/run'));
  assert.equal(call.url, '/api/widget-actions/com.vardek.macro-pad/safe/run');
  assert.equal(call.opts.headers['X-Vardek-Installation'], 'digest-m');
  assert.equal(call.opts.headers['X-Vardek-Instance'], 'instance-0');
});

test('Macro Pad receives only the actions its placement lists', async () => {
  const app = await start([widget('com.vardek.macro-pad', 'bundled', 'digest-m')],
    { actions: [{ id: 'safe', label: 'Safe' }, { id: 'other', label: 'Other' }], padActions: ' other , ' });
  const frame = app.nodes.grid.children[0].children[0];
  app.message(frame.contentWindow, { vardek: 'ready' });
  assert.deepEqual(frame.contentWindow.messages.find(m => m.vardek === 'init').actions.map(a => a.id), ['other']);
});

test('missing or failed native bootstrap never fetches or renders widgets', async () => {
  for (const options of [{ noHost: true }, { bootstrap: () => Promise.reject(new Error('denied')) },
    { bootstrap: () => Promise.resolve({ widgetScheme: 'wrong' }) }]) {
    const app = await start([widget('user.one', 'user', 'digest-a')], options);
    assert.equal(app.calls.length, 0);
    assert.equal(app.nodes.grid.children.length, 0);
    assert.equal(app.socket, undefined);
    assert.equal(app.nodes.boot.children.at(-1).href, '/admin');
  }
});

test('JavaScript flags and user agent claims cannot enable the dashboard', async () => {
  const app = await start([widget('user.one', 'user', 'digest-a')], { noHost: true });
  assert.equal(app.calls.length, 0);
  assert.equal(app.nodes.grid.children.length, 0);
});

test('native widget URL uses the approved installation snapshot', async () => {
  const app = await start([widget('user.one', 'user', 'digest-a')]);
  assert.match(app.nodes.grid.children[0].children[0].src,
    /^vardek-widget:\/\/local\/widgets\/user\.one\/digest-a\/index\.html$/);
  assert.equal(app.hostCalls[0].method, 'bootstrap');
});

test('openLink sends trusted identity and canonical URL to native host', async () => {
  const app = await start([widget('user.one', 'user', 'digest-a')]);
  const frame = app.nodes.grid.children[0].children[0];
  app.message(frame.contentWindow, { vardek: 'ready' });
  app.message(frame.contentWindow, { type: 'xemd:request', id: 1, method: 'openLink',
    payload: { widgetID: 'forged', installationID: 'forged', gesture: true,
      url: 'HTTPS://Example.COM/path' } });
  await tick();
  assert.equal(app.hostCalls[1].widgetID, 'user.one');
  assert.equal(app.hostCalls[1].installationID, 'digest-a');
  assert.equal(app.hostCalls[1].url, 'https://example.com/path');
  assert.equal(frame.contentWindow.messages.at(-1).result, null);
});

test('openLink rejects unsafe URLs before native host invocation', async () => {
  const app = await start([widget('user.one', 'user', 'digest-a')]);
  const frame = app.nodes.grid.children[0].children[0];
  for (const url of ['javascript:alert(1)', 'file:///tmp/a', 'https://user:pass@example.com/',
    'https://example.com/\nother', 'https://example.com/' + 'x'.repeat(2048)]) {
    app.message(frame.contentWindow, { type: 'xemd:request', id: 1, method: 'openLink', payload: { url } });
    assert.equal(typeof frame.contentWindow.messages.at(-1).error, 'string');
  }
  assert.equal(app.hostCalls.length, 1);
});

test('openLink cancellation, busy request, and native error fail closed', async () => {
  let finish;
  const app = await start([widget('user.one', 'user', 'digest-a')], {
    openLink: () => new Promise(resolve => { finish = resolve; }) });
  const frame = app.nodes.grid.children[0].children[0];
  app.message(frame.contentWindow, { vardek: 'ready' });
  const request = id => app.message(frame.contentWindow, { type: 'xemd:request', id,
    method: 'openLink', payload: { url: 'https://example.com/' } });
  const before = app.hostCalls.length;
  request(1);
  await tick();
  request(2);
  assert.match(frame.contentWindow.messages.at(-1).error, /pending/);
  assert.equal(app.hostCalls.length, before + 1);
  finish(Promise.reject(new Error('native error')));
  await tick();
  assert.match(frame.contentWindow.messages.at(-1).error, /opening failed/);
  request(3);
  await tick();
  finish({ opened: true });
  await tick();
  assert.equal(frame.contentWindow.messages.at(-1).result, null);
  request(4);
  await tick();
  finish({ opened: false });
  await tick();
  assert.equal(frame.contentWindow.messages.at(-1).error, 'opening canceled');
  // Cooldown after a cancel: refused in JS, native sheet not shown again.
  const calls = app.hostCalls.length;
  request(5);
  await tick();
  assert.match(frame.contentWindow.messages.at(-1).error, /wait/);
  assert.equal(app.hostCalls.length, calls);
});

test('openLink refused for a widget that has not completed ready', async () => {
  const app = await start([widget('user.one', 'user', 'digest-a')]);
  const frame = app.nodes.grid.children[0].children[0];
  const calls = app.hostCalls.length;
  app.message(frame.contentWindow, { type: 'xemd:request', id: 1, method: 'openLink',
    payload: { url: 'https://example.com/' } });
  await tick();
  assert.match(frame.contentWindow.messages.at(-1).error, /not visible/);
  assert.equal(app.hostCalls.length, calls);
});

test('widget command messages are ignored (no command channels)', async () => {
  const sent = [];
  const app = await start([{ ...widget('user.one', 'user', 'digest-a'), subscriptions: ['sensors'] }]);
  const frame = app.nodes.grid.children[0].children[0];
  app.message(frame.contentWindow, { vardek: 'ready' });
  app.socket.send = m => sent.push(JSON.parse(m));
  app.message(frame.contentWindow, { vardek: 'command', channel: 'media', action: 'next' });
  app.message(frame.contentWindow, { vardek: 'command', channel: 'sensors', action: 'x' });
  assert.equal(sent.filter(m => m.type === 'command').length, 0);
});

// WebKit hands a user gesture on to a postMessage made inside its handler. A pager tap or a
// page swipe must not give a widget that gesture, so nothing is posted to a widget inside the
// task that asked for it, and one queue keeps every sender in order.
test('messages to a widget leave through one queue, never inside the caller', async () => {
  const hops = [];
  const app = await start([widget('user.one', 'user', 'digest-a')], { hops });
  const frame = app.nodes.grid.children[0].children[0].contentWindow;
  hops.splice(0).forEach(run => run());
  frame.messages.length = 0;

  // The xemd handshake posts the visibility event and then the reply, by two different paths.
  app.message(frame, { type: 'xemd:request', id: 7, method: 'ready' });
  app.message(frame, { type: 'xemd:request', id: 8, method: 'settings.get', payload: {} });
  assert.equal(frame.messages.length, 0, 'posted inside the handler');
  assert.ok(hops.length >= 3);
  hops.splice(0).forEach(run => run());
  const kinds = frame.messages.map(m => m.type === 'xemd:response' ? 'response:' + m.id : m.name);
  assert.deepEqual(kinds, ['pageVisibility', 'response:7', 'response:8']);

  // A frame that is gone by the time its turn comes gets nothing.
  app.message(frame, { type: 'xemd:request', id: 9, method: 'settings.get', payload: {} });
  const cell = app.nodes.grid.children[0];
  cell.children[0].contentWindow = null;
  assert.doesNotThrow(() => hops.splice(0).forEach(run => run()));
  assert.equal(frame.messages.length, 3);
});

test('the widget queue is the only way to a widget frame, and outlives a dead channel', async () => {
  // Guard for the rule in ARCHITECTURE: a second direct post on a gesture path would hand
  // widgets the gesture again, and no behaviour test covers every sender.
  const source = fs.readFileSync(__dirname + '/runtime.js', 'utf8');
  assert.equal(source.match(/contentWindow\.postMessage/g).length, 1);
  // Every postMessage in the file, however the window is named: the one to a widget frame,
  // two port kicks, two calls to the native host. A new one must be looked at.
  assert.equal(source.match(/\.postMessage\(/g).length, 5);

  // WebKit runs port tasks through its network process. If that process exits, the channel
  // never delivers again, so a watchdog replaces a channel whose queue head has not moved.
  const hops = [], intervals = [], channels = [];
  const app = await start([widget('user.one', 'user', 'digest-a')], { hops, intervals, channels });
  const frame = app.nodes.grid.children[0].children[0].contentWindow;
  hops.splice(0).forEach(run => run());
  frame.messages.length = 0;
  const watchdog = intervals.find(i => i.ms === 2000);

  // A healthy, empty queue is left alone.
  watchdog.fn(); watchdog.fn();
  assert.equal(hops.length, 0);

  app.message(frame, { type: 'xemd:request', id: 1, method: 'settings.get', payload: {} });
  app.message(frame, { type: 'xemd:request', id: 2, method: 'settings.get', payload: {} });
  hops.length = 0;            // the channel died: its two tasks never run
  watchdog.fn();              // first look remembers the head
  assert.equal(hops.length, 0);
  watchdog.fn();              // head has not moved: a new channel, one task per waiting message
  hops.splice(0).forEach(run => run());
  assert.deepEqual(frame.messages.map(m => m.id), [1, 2]);

  // The new channel carries what comes next.
  app.message(frame, { type: 'xemd:request', id: 3, method: 'settings.get', payload: {} });
  hops.splice(0).forEach(run => run());
  assert.deepEqual(frame.messages.map(m => m.id), [1, 2, 3]);

  // A channel that was only slow is closed when it is replaced, so its late tasks do nothing
  // and each message still arrives once, in order.
  assert.equal(channels.length, 2);
  assert.equal(channels[0].port1.closed, true);
  app.message(frame, { type: 'xemd:request', id: 4, method: 'settings.get', payload: {} });
  app.message(frame, { type: 'xemd:request', id: 5, method: 'settings.get', payload: {} });
  const late = hops.splice(0);
  watchdog.fn(); watchdog.fn();
  assert.equal(channels[1].port1.closed, true);
  hops.splice(0).forEach(run => run());
  late.forEach(run => run());
  assert.deepEqual(frame.messages.map(m => m.id), [1, 2, 3, 4, 5]);
});

test('message flood is bounded per widget', async () => {
  const app = await start([widget('user.one', 'user', 'digest-a')]);
  const frame = app.nodes.grid.children[0].children[0];
  app.message(frame.contentWindow, { vardek: 'ready' });
  for (let i = 0; i < 200; i++) {
    app.message(frame.contentWindow, { type: 'xemd:request', id: i, method: 'settings.get', payload: {} });
  }
  const limited = frame.contentWindow.messages.filter(m => m.error === 'rate limited').length;
  assert.ok(limited >= 150, 'expected most of a 200-message burst to be rate limited, got ' + limited);
});

test('action results distinguish launch acceptance, busy, failure, and invalid input', async () => {
  for (const [status, state] of [[204, 'started'], [429, 'busy'], [500, 'launchFailed'], [400, 'invalid'], [403, 'failed']]) {
    const app = await start([widget('com.vardek.macro-pad', 'bundled', 'digest')], { actionStatus: status });
    const frame = app.nodes.grid.children[0].children[0];
    app.message(frame.contentWindow, { vardek: 'action', id: 'safe' });
    await tick();
    const reply = frame.contentWindow.messages.find(m => m.vardek === 'action-result');
    assert.equal(reply.state, state);
    assert.equal(reply.ok, status === 204);
  }
});

test('a helper result reaches only the widget that owns the helper', async () => {
  const mine = { ...widget('user.one', 'user', 'digest-a'), permissions: { proxy: [], secrets: [], helper: { scripts: ['h.js'], every: 300 } } };
  const result = { state: 'ok', at: 1, reason: null, data: { n: 1 } };
  const app = await start([mine, widget('user.two', 'user', 'digest-b')],
    { helper: () => Promise.resolve({ ok: true, json: async () => result }) });
  const [one, two] = app.nodes.grid.children.map(cell => cell.children[0].contentWindow);
  const helperMessages = w => w.messages.filter(m => m.vardek === 'helper');
  app.message(one, { vardek: 'ready' });
  app.message(two, { vardek: 'ready' });
  await tick();
  const asked = app.calls.filter(c => c.url.endsWith('/helper'));
  assert.deepEqual(asked.map(c => c.url), ['/api/widgets/user.one/helper']);
  assert.equal(asked[0].opts.headers['X-Vardek-Installation'], 'digest-a');
  assert.deepEqual(helperMessages(one).map(m => m.result), [result]);

  app.socket.onmessage({ data: JSON.stringify({ type: 'data', channel: 'helper', payload: { widgetId: 'user.one' } }) });
  await tick();
  assert.equal(helperMessages(one).length, 2);
  assert.equal(helperMessages(two).length, 0);
});

test('after a reconnect the helper result is read again, for its own widget only', async () => {
  const mine = { ...widget('user.one', 'user', 'digest-a'), permissions: { proxy: [], secrets: [], helper: { scripts: ['h.js'], every: 300 } } };
  const app = await start([mine, widget('user.two', 'user', 'digest-b')],
    { helper: () => Promise.resolve({ ok: true, json: async () => ({ state: 'off', data: null }) }) });
  app.nodes.grid.children.forEach(cell => app.message(cell.children[0].contentWindow, { vardek: 'ready' }));
  await tick();
  app.calls.length = 0;
  app.socket.onopen();
  assert.deepEqual(app.calls.map(c => c.url), ['/api/widgets/user.one/helper']);
});

test('a hidden widget gets its helper result when its page shows', async () => {
  const mine = { ...widget('user.one', 'user', 'digest-a'), permissions: { proxy: [], secrets: [], helper: { scripts: ['h.js'], every: 300 } } };
  const app = await start([mine, widget('user.two', 'user', 'digest-b')],
    { helper: () => Promise.resolve({ ok: true, json: async () => ({ state: 'ok', data: 1 }) }) });
  app.cfg.widgets[0].page = 1;
  app.socket.onmessage({ data: JSON.stringify({ type: 'data', channel: 'config', payload: app.cfg }) });
  const [one, two] = app.nodes.grid.children.map(cell => cell.children[0].contentWindow);
  app.message(one, { vardek: 'ready' });
  app.message(two, { vardek: 'ready' });
  await tick();
  assert.equal(app.calls.filter(c => c.url.endsWith('/helper')).length, 0);
  app.calls.length = 0;
  app.socket.onmessage({ data: JSON.stringify({ type: 'data', channel: 'helper', payload: { widgetId: 'user.one' } }) });
  assert.equal(app.calls.length, 0);
  app.message(two, { vardek: 'gesture', type: 'swipe', dir: 'left' });
  assert.deepEqual(app.calls.map(c => c.url), ['/api/widgets/user.one/helper']);
});

test('a helper reply for a remounted widget reaches neither frame', async () => {
  const widgets = [{ ...widget('user.one', 'user', 'digest-a'), permissions: { proxy: [], secrets: [], helper: { scripts: ['h.js'], every: 300 } } }];
  let answer;
  const app = await start(widgets, { helper: () => new Promise(resolve => { answer = resolve; }) });
  const old = app.nodes.grid.children[0].children[0].contentWindow;
  app.message(old, { vardek: 'ready' });
  widgets[0] = { ...widgets[0], installationID: 'digest-b' };
  app.socket.onmessage({ data: JSON.stringify({ type: 'data', channel: 'widgets', payload: {} }) });
  await tick();
  const fresh = app.nodes.grid.children.at(-1).children[0].contentWindow;
  assert.notEqual(fresh, old);
  answer({ ok: true, json: async () => ({ state: 'ok', data: 'for digest-a' }) });
  await tick();
  assert.deepEqual([...old.messages, ...fresh.messages].filter(m => m.vardek === 'helper'), []);
});

test('a failed or late helper read posts nothing', async () => {
  const mine = { ...widget('user.one', 'user', 'digest-a'), permissions: { proxy: [], secrets: [], helper: { scripts: ['h.js'], every: 300 } } };
  const replies = [];
  const app = await start([mine], { helper: () => new Promise(resolve => replies.push(resolve)) });
  const frame = app.nodes.grid.children[0].children[0].contentWindow;
  app.message(frame, { vardek: 'ready' });
  app.socket.onmessage({ data: JSON.stringify({ type: 'data', channel: 'helper', payload: { widgetId: 'user.one' } }) });
  replies[1]({ ok: true, json: async () => ({ state: 'ok', data: 'new' }) });
  await tick();
  replies[0]({ ok: true, json: async () => ({ state: 'ok', data: 'old' }) });
  await tick();
  assert.deepEqual(frame.messages.filter(m => m.vardek === 'helper').map(m => m.result.data), ['new']);
  app.socket.onmessage({ data: JSON.stringify({ type: 'data', channel: 'helper', payload: { widgetId: 'user.one' } }) });
  replies[2]({ ok: false, status: 429, json: async () => ({}) });
  await tick();
  assert.equal(frame.messages.filter(m => m.vardek === 'helper').length, 1);
});
