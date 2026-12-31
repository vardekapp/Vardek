const test = require("node:test");
const assert = require("node:assert/strict");
const { restoreInstances, restoreProfile, restoreLayout, createSaver } = require("./config-edits.js");

const inst = (id, col) => ({ widgetId: "w", instanceId: id, enabled: true, slot: { col, row: 0, cols: 1, rows: 1 }, settings: {} });

test("undo remove re-adds only the removed placement, keeping later edits", () => {
  const current = { widgets: [inst("b", 1), inst("c", 2)], carousel: { intervalSec: 99 } };  // c added after the removal
  const next = restoreInstances(current, [inst("a", 0)]);
  assert.deepEqual(next.widgets.map((w) => w.instanceId), ["b", "c", "a"]);
  assert.equal(next.carousel.intervalSec, 99);
  assert.deepEqual(restoreInstances(next, [inst("a", 0)]).widgets.length, 3);  // idempotent
});

test("undo delete profile re-adds it once and restores active only if free", () => {
  const p = { name: "night", widgets: [], carousel: { intervalSec: 0 } };
  const next = restoreProfile({ widgets: [], profiles: [] }, p, true);
  assert.deepEqual(next.profiles.map((x) => x.name), ["night"]);
  assert.equal(next.activeProfile, "night");
  assert.equal(restoreProfile({ widgets: [], profiles: [], activeProfile: "day" }, p, true).activeProfile, "day");
});

test("undo profile activation restores layout fields only", () => {
  const prev = { widgets: [inst("a", 0)], carousel: { intervalSec: 30 }, brightness: { day: 1 } };
  const current = { widgets: [inst("z", 0)], carousel: { intervalSec: 0 }, activeProfile: "night",
                    brightness: { day: 80 }, profiles: [{ name: "night" }] };
  const next = restoreLayout(current, prev);
  assert.deepEqual(next.widgets.map((w) => w.instanceId), ["a"]);
  assert.equal(next.carousel.intervalSec, 30);
  assert.equal(next.activeProfile, undefined);
  assert.equal(next.brightness.day, 80);            // unrelated later edit kept
  assert.equal(next.profiles.length, 1);
});

function fakeDaemon() {
  let rev = 1, config = { widgets: [], n: 0 };
  const res = (status, body, headers = {}) => ({
    ok: status >= 200 && status < 300, status,
    headers: { get: (k) => headers[k] ?? null }, json: async () => body });
  return {
    get config() { return config; },
    bump(c) { config = c; rev++; },
    fetch: async (url, init) => {
      if (!init || init.method !== "PUT") return res(200, config, { "X-Vardek-Revision": String(rev) });
      if (init.headers["If-Match"] && init.headers["If-Match"] !== String(rev)) return res(409, { error: "changed" });
      config = JSON.parse(init.body); rev++;
      return res(204, null, { "X-Vardek-Revision": String(rev) });
    },
  };
}

test("saver: sequential saves carry the new revision; a stale edit gets 409 and a refresh", async () => {
  const d = fakeDaemon();
  const applied = [];
  const saver = createSaver({ fetch: d.fetch, onApplied: (c) => applied.push(c) });
  await saver.load();
  assert.deepEqual(await saver.save({ widgets: [], n: 1 }, {}), { ok: true });
  assert.deepEqual(await saver.save({ widgets: [], n: 2 }, {}), { ok: true });
  d.bump({ widgets: [], n: 99 });                    // someone else writes
  const r = await saver.save({ widgets: [], n: 3 }, {});
  assert.equal(r.ok, false);
  assert.equal(r.conflict, true);
  assert.equal(d.config.n, 99);                      // not overwritten
  assert.equal(applied.at(-1).n, 99);                // view refreshed to latest
  assert.deepEqual(await saver.save({ widgets: [], n: 4 }, {}), { ok: true });  // retry works
});

test("load reads the config with the Admin marker, so action command text comes back for editing", async () => {
  const calls = [];
  const saver = createSaver({
    fetch: (url, init) => {
      calls.push({ url, init });
      return Promise.resolve({ ok: true, headers: { get: () => "rev-1" }, json: () => Promise.resolve({ actions: [] }) });
    },
    onApplied() {},
  });
  await saver.load();
  assert.equal(calls[0].url, "/api/config");
  assert.equal(calls[0].init.headers["X-Vardek-Admin"], "1");
});
