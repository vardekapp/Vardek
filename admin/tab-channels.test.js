const test = require("node:test");
const assert = require("node:assert/strict");
const { channelsForTab } = require("./tab-channels.js");

test("config is always subscribed, whatever the tab", () => {
  for (const tab of ["status", "widgets", "system"]) {
    assert.ok(channelsForTab(tab, false).includes("config"), tab);
  }
});

test("sensors only on the Status tab", () => {
  assert.ok(channelsForTab("status", false).includes("sensors"));
  assert.ok(!channelsForTab("widgets", false).includes("sensors"));
  assert.ok(!channelsForTab("system", false).includes("sensors"));
});

test("no tab subscribes the removed media channel", () => {
  for (const tab of ["status", "widgets", "system"]) {
    assert.ok(!channelsForTab(tab, false).includes("media"), tab);
  }
});

test("hidden document drops sensors but keeps config", () => {
  assert.deepEqual(channelsForTab("status", true), ["config"]);
  assert.deepEqual(channelsForTab("system", true), ["config"]);
});

test("unknown tab falls back to config only", () => {
  assert.deepEqual(channelsForTab("bogus", false), ["config"]);
});
