// The iCUE shim parses <meta data-default> literals without eval (widget CSP
// has no 'unsafe-eval', so Function() always failed and every default became a string).
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");

function loadShim() {
  const window = { addEventListener() {}, parent: { postMessage() {} } };
  window.fetch = () => Promise.resolve({ ok: false, json: async () => null });
  const document = { querySelectorAll: () => [], addEventListener() {}, readyState: "complete" };
  const ctx = { window, document, URL, setTimeout, Promise };
  ctx.self = window;
  vm.runInNewContext(fs.readFileSync(__dirname + "/../sdk/icue-shim.js", "utf8"), ctx);
  return window;
}

test("parseDefault handles iCUE literal defaults without eval", () => {
  const { parseDefault } = loadShim().VardekIcue;
  assert.equal(parseDefault("false"), false);
  assert.equal(parseDefault("true"), true);
  assert.equal(parseDefault("0"), 0);
  assert.equal(parseDefault("-1.5"), -1.5);
  assert.equal(parseDefault("null"), null);
  assert.equal(parseDefault("'hello'"), "hello");
  assert.equal(parseDefault('"hello"'), "hello");
  assert.equal(parseDefault("'it\\'s'"), "it's");
  assert.deepEqual(Array.from(parseDefault("['A','B']")), ["A", "B"]);
  assert.deepEqual(Array.from(parseDefault('["A","B"]')), ["A", "B"]);
  assert.equal(parseDefault("plain words"), "plain words");
  assert.equal(parseDefault(""), undefined);
  assert.equal(parseDefault(null), undefined);
});

test("no code runs from a default value", () => {
  const w = loadShim();
  w.pwned = false;
  const out = w.VardekIcue.parseDefault("(function(){ window.pwned = true; return 1 })()");
  assert.equal(w.pwned, false);
  assert.equal(typeof out, "string");
});
