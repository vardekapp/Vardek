const test = require("node:test");
const assert = require("node:assert/strict");
const { putPending, PENDING_CAP, routeAction, neededChannels,
        allowMessage, linkCooldownMs, MSG_BUDGET } = require("./runtime-core.js");

function dataMsg(channel, payload) {
  return { vardek: "data", channel: channel, payload: payload, ts: 1 };
}

// ---- pending queue (change 1) ---------------------------------------------

test("coalesces data frames per channel, keeping the latest", () => {
  const pending = [];
  putPending(pending, dataMsg("sensors", "a"));
  putPending(pending, dataMsg("widgets", "m1"));
  putPending(pending, dataMsg("sensors", "b"));
  assert.equal(pending.length, 2);
  assert.equal(pending[0].payload, "b");   // replaced in place, order kept
  assert.equal(pending[1].payload, "m1");
});

test("coalesces resize, keeping the latest", () => {
  const pending = [];
  putPending(pending, { vardek: "resize", size: { pixelWidth: 1 } });
  putPending(pending, dataMsg("sensors", "a"));
  putPending(pending, { vardek: "resize", size: { pixelWidth: 2 } });
  assert.equal(pending.length, 2);
  assert.equal(pending[0].size.pixelWidth, 2);
});

test("stays bounded under sustained frames on one channel", () => {
  const pending = [];
  for (let i = 0; i < 10000; i++) putPending(pending, dataMsg("sensors", i));
  assert.equal(pending.length, 1);
  assert.equal(pending[0].payload, 9999);
});

test("unkeyed messages append FIFO but never exceed the hard cap", () => {
  const pending = [];
  for (let i = 0; i < PENDING_CAP + 10; i++) putPending(pending, { type: "xemd:event", n: i });
  assert.equal(pending.length, PENDING_CAP);
  assert.equal(pending[0].n, 10);                    // oldest dropped
  assert.equal(pending[pending.length - 1].n, PENDING_CAP + 9);
});

// ---- live-frame routing (change 2) ----------------------------------------

test("routeAction queues for non-ready widgets regardless of visibility", () => {
  assert.equal(routeAction({ ready: false, visible: true }), "queue");
  assert.equal(routeAction({ ready: false, visible: false }), "queue");
});

test("routeAction posts to ready visible widgets, skips ready hidden ones", () => {
  assert.equal(routeAction({ ready: true, visible: true }), "post");
  assert.equal(routeAction({ ready: true, visible: false }), "skip");
});

test("neededChannels always includes runtime control channels", () => {
  assert.deepEqual(neededChannels([]), { config: true, secrets: true, widgets: true, helper: true });
});

test("neededChannels counts only visible widgets' subscriptions", () => {
  const entries = [
    { visible: true,  widget: { subscriptions: ["sensors"] } },
    { visible: false, widget: { subscriptions: ["hidden-only"] } },
    { visible: true,  widget: {} },                            // no subscriptions field
  ];
  const needed = neededChannels(entries);
  assert.equal(needed.sensors, true);
  assert.equal(needed["hidden-only"], undefined);
});

// ---- widget message gating ----------------------------------------------

test("message budget: bursts up to MSG_BUDGET then drops, refills over time", () => {
  const entry = {};
  let allowed = 0;
  for (let i = 0; i < MSG_BUDGET + 20; i++) if (allowMessage(entry, 1000)) allowed++;
  assert.equal(allowed, MSG_BUDGET);
  assert.equal(allowMessage(entry, 1000), false);
  assert.equal(allowMessage(entry, 3000), true);
});

test("link cooldown escalates and caps", () => {
  assert.equal(linkCooldownMs(0), 0);
  assert.equal(linkCooldownMs(1), 10000);
  assert.equal(linkCooldownMs(2), 30000);
  assert.equal(linkCooldownMs(3), 120000);
  assert.equal(linkCooldownMs(9), 120000);
});
