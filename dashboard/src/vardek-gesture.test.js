// Loads the injected widget bridge under a minimal fake DOM and checks that a
// swipe or drag never also "clicks" what it started on (Macro Pad safety).
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");

function load() {
  const listeners = {};           // "type:capture" -> [fn]
  const posted = [];
  const add = (type, fn, opts) => {
    const key = type + ":" + !!(opts === true || (opts && opts.capture));
    (listeners[key] = listeners[key] || []).push(fn);
  };
  const remove = (type, fn, opts) => {
    const key = type + ":" + !!(opts === true || (opts && opts.capture));
    listeners[key] = (listeners[key] || []).filter((f) => f !== fn);
  };
  const classList = { add() {}, remove() {} };
  const document = {
    readyState: "complete", head: { appendChild() {} }, documentElement: { classList },
    createElement: () => ({}), addEventListener: add, removeEventListener: remove,
    dispatchEvent() {}, scrollingElement: { scrollTop: 0 },
  };
  const received = [];
  const window = { parent: { postMessage: (m) => posted.push(m) },
                   addEventListener(type, fn) { if (type === "message") received.push(fn); } };
  const ctx = { window, document, getComputedStyle: () => ({ overflowY: "visible" }),
                setTimeout, CustomEvent: function () {} };
  vm.runInNewContext(fs.readFileSync(__dirname + "/../vardek.js", "utf8"), ctx);
  const fire = (type, x, y) => {
    const ev = { clientX: x, clientY: y, target: null, defaultPrevented: false, stopped: false,
                 preventDefault() { this.defaultPrevented = true; },
                 stopPropagation() { this.stopped = true; }, stopImmediatePropagation() { this.stopped = true; } };
    for (const fn of [...(listeners[type + ":true"] || []), ...(listeners[type + ":false"] || [])]) fn(ev);
    return ev;
  };
  const receive = (data, source = window.parent) => { for (const fn of received) fn({ data, source }); };
  return { fire, posted, window, receive };
}

test("a horizontal swipe changes page and its click is swallowed", () => {
  const { fire, posted } = load();
  fire("pointerdown", 100, 100);
  fire("pointermove", 180, 102);
  fire("pointerup", 200, 102);
  assert.deepEqual(posted.filter((m) => m.vardek === "gesture").map((m) => m.dir), ["right"]);
  assert.equal(fire("click", 200, 102).stopped, true);
});

test("a vertical drag (scroll) also swallows its click", () => {
  const { fire } = load();
  fire("pointerdown", 100, 100);
  fire("pointermove", 101, 160);
  fire("pointerup", 101, 180);
  assert.equal(fire("click", 101, 180).stopped, true);
});

test("a plain tap still clicks", () => {
  const { fire } = load();
  fire("pointerdown", 100, 100);
  fire("pointerup", 102, 101);
  assert.equal(fire("click", 102, 101).stopped, false);
});

test("pointercancel never counts as a swipe", () => {
  const { fire, posted } = load();
  fire("pointerdown", 100, 100);
  fire("pointermove", 180, 102);
  fire("pointercancel", 250, 102);
  assert.equal(posted.filter((m) => m.vardek === "gesture").length, 0);
});

test("the swallow is one-shot: the next tap clicks normally", () => {
  const { fire } = load();
  fire("pointerdown", 100, 100);
  fire("pointermove", 180, 102);
  fire("pointerup", 200, 102);
  fire("click", 200, 102);
  fire("pointerdown", 50, 50);
  fire("pointerup", 50, 50);
  assert.equal(fire("click", 50, 50).stopped, false);
});

test("Vardek.escapeHtml escapes markup for classic-script widgets", () => {
  const { window } = load();
  assert.equal(window.Vardek.escapeHtml(`<img src=x onerror="a('b')">&`),
    "&lt;img src=x onerror=&quot;a(&#39;b&#39;)&quot;&gt;&amp;");
  assert.equal(window.Vardek.escapeHtml(42), "42");
});

test("onHelper gets each result, a late callback gets the latest, and only the parent is heard", () => {
  const { window, receive } = load();
  const early = [], late = [];
  window.Vardek.onHelper((r) => early.push(r.data));
  receive({ vardek: "helper", result: { state: "ok", data: 1 } });
  receive({ vardek: "helper", result: { state: "ok", data: 9 } }, {});   // another window
  receive({ vardek: "helper", result: { state: "ok", data: 2 } });
  window.Vardek.onHelper((r) => late.push(r.data));
  assert.deepEqual(early, [1, 2]);
  assert.deepEqual(late, [2]);
});
