const test = require("node:test");
const assert = require("node:assert/strict");
const { nextSession, fits, occupiedCells, firstFreeSlot, maxPage } = require("./session-reducer.js");

const GRID = { columns: 8, rows: 2 };

function widget(instanceId, page, col, row, cols, rows) {
  return { instanceId, widgetId: "w", page, slot: { col, row, cols, rows } };
}

function ctx(widgets) {
  return { widgets, grid: GRID };
}

// ---- grid-fit prediction ---------------------------------------------------

test("occupiedCells excludes the given instance and other pages", () => {
  const widgets = [widget("a", 0, 0, 0, 2, 2), widget("b", 1, 0, 0, 2, 2)];
  const taken = occupiedCells(widgets, "a", 0);
  assert.equal(taken.has("0,0"), false);
  assert.equal(taken.has("1,1"), false); // page 1 not counted on page 0
});

test("fits rejects overlap and out-of-bounds", () => {
  const taken = new Set(["0,0"]);
  assert.equal(fits(0, 0, { cols: 1, rows: 1 }, GRID, taken), false);
  assert.equal(fits(1, 0, { cols: 1, rows: 1 }, GRID, taken), true);
  assert.equal(fits(7, 0, { cols: 2, rows: 1 }, GRID, taken), false); // off the right edge
});

test("firstFreeSlot finds the first open cell, falling onto a new page when full", () => {
  const full = [widget("a", 0, 0, 0, 8, 2)];
  const slot = firstFreeSlot(full, GRID, { cols: 1, rows: 1 });
  assert.deepEqual(slot, { page: 1, slot: { col: 0, row: 0, cols: 1, rows: 1 } });
});

test("maxPage is the highest used page, defaulting to 0", () => {
  assert.equal(maxPage([]), 0);
  assert.equal(maxPage([widget("a", 3, 0, 0, 1, 1)]), 3);
});

// ---- START ------------------------------------------------------------------

test("START creates a session and validates its initial position", () => {
  const session = nextSession(null, {
    type: "START",
    opts: { mode: "move", widgetId: "w", instanceId: "a", size: { cols: 2, rows: 2 },
             page: 0, col: 0, row: 0, drag: true },
  }, ctx([widget("a", 0, 0, 0, 2, 2)]));
  assert.equal(session.valid, true);
  assert.equal(session.page, 0);
});

test("START is a no-op when a session is already active", () => {
  const active = { mode: "move", instanceId: "a", size: { cols: 1, rows: 1 }, page: 0, col: 0, row: 0 };
  const result = nextSession(active, {
    type: "START",
    opts: { mode: "place", widgetId: "x", instanceId: null, size: { cols: 1, rows: 1 },
             page: 0, col: 5, row: 0, drag: false },
  }, ctx([]));
  assert.equal(result, active);
});

// ---- MOVE_TO / MOVE_BY / PAGE_JUMP ------------------------------------------

test("MOVE_TO clamps to grid bounds and recomputes validity", () => {
  const session = { mode: "move", instanceId: "a", size: { cols: 2, rows: 2 }, page: 0, col: 0, row: 0 };
  const next = nextSession(session, { type: "MOVE_TO", page: 0, col: 99, row: 99 }, ctx([]));
  assert.equal(next.col, GRID.columns - 2);
  assert.equal(next.row, GRID.rows - 2);
  assert.equal(next.valid, true);
});

test("MOVE_TO detects overlap against other widgets on the same page", () => {
  const session = { mode: "move", instanceId: "a", size: { cols: 2, rows: 2 }, page: 0, col: 0, row: 0 };
  const blocked = ctx([widget("b", 0, 2, 0, 2, 2)]);
  const next = nextSession(session, { type: "MOVE_TO", page: 0, col: 2, row: 0 }, blocked);
  assert.equal(next.valid, false);
});

test("MOVE_BY carries off the left edge onto the previous page", () => {
  const session = { mode: "move", instanceId: "a", size: { cols: 2, rows: 2 }, page: 1, col: 0, row: 0 };
  const next = nextSession(session, { type: "MOVE_BY", dc: -1, dr: 0 }, ctx([widget("a", 1, 0, 0, 2, 2)]));
  assert.equal(next.page, 0);
  assert.equal(next.col, GRID.columns - 2);
});

test("MOVE_BY carries off the right edge onto the next page, up to maxPage+1", () => {
  const session = { mode: "move", instanceId: "a", size: { cols: 2, rows: 2 }, page: 0, col: 6, row: 0 };
  const next = nextSession(session, { type: "MOVE_BY", dc: 1, dr: 0 }, ctx([widget("a", 0, 6, 0, 2, 2)]));
  assert.equal(next.page, 1);
  assert.equal(next.col, 0);
});

test("MOVE_BY does not carry past the last carryable page", () => {
  // maxPage([a@page1]) + 1 === 2 — page 2 is the last carryable (blank "new page") target.
  const session = { mode: "move", instanceId: "a", size: { cols: 2, rows: 2 }, page: 2, col: 6, row: 0 };
  const next = nextSession(session, { type: "MOVE_BY", dc: 1, dr: 0 }, ctx([widget("a", 1, 6, 0, 2, 2)]));
  assert.equal(next.page, 2);
  assert.equal(next.col, GRID.columns - 2); // clamped, did not carry past the last page
});

test("PAGE_JUMP clamps to [0, maxPage+1]", () => {
  const session = { mode: "move", instanceId: "a", size: { cols: 1, rows: 1 }, page: 0, col: 0, row: 0 };
  const widgets = [widget("a", 0, 0, 0, 1, 1)];
  const up = nextSession(session, { type: "PAGE_JUMP", direction: -1 }, ctx(widgets));
  assert.equal(up.page, 0);
  const down = nextSession(session, { type: "PAGE_JUMP", direction: 5 }, ctx(widgets));
  assert.equal(down.page, 1); // maxPage(0) + 1
});

test("OFF_MAP marks the session unplaceable without discarding it", () => {
  const session = { mode: "move", instanceId: "a", size: { cols: 1, rows: 1 }, page: 0, col: 0, row: 0, valid: true };
  const next = nextSession(session, { type: "OFF_MAP" }, ctx([]));
  assert.equal(next.offMap, true);
  assert.equal(next.valid, false);
});

// ---- COMMIT ------------------------------------------------------------------

test("COMMIT with no session reports noop", () => {
  const { session, outcome } = nextSession(null, { type: "COMMIT" }, ctx([]));
  assert.equal(session, null);
  assert.equal(outcome.type, "noop");
});

test("COMMIT applies when valid", () => {
  const session = { mode: "move", widgetId: "w", instanceId: "a",
                     size: { cols: 2, rows: 2 }, page: 0, col: 0, row: 0, valid: true, offMap: false };
  const { session: next, outcome } = nextSession(session, { type: "COMMIT" }, ctx([]));
  assert.equal(next, null);
  assert.deepEqual(outcome, {
    type: "apply", mode: "move", widgetId: "w", instanceId: "a",
    page: 0, slot: { col: 0, row: 0, cols: 2, rows: 2 },
  });
});

test("COMMIT rejects and ends a drag session when invalid", () => {
  const session = { mode: "move", instanceId: "a", size: { cols: 1, rows: 1 },
                     page: 0, col: 0, row: 0, valid: false, offMap: false, drag: true };
  const { session: next, outcome } = nextSession(session, { type: "COMMIT" }, ctx([]));
  assert.equal(next, null);
  assert.equal(outcome.type, "reject");
});

test("COMMIT stays sticky for a keyboard session when invalid", () => {
  const session = { mode: "move", instanceId: "a", size: { cols: 1, rows: 1 },
                     page: 0, col: 0, row: 0, valid: false, offMap: false, drag: false };
  const { session: next, outcome } = nextSession(session, { type: "COMMIT" }, ctx([]));
  assert.equal(next, session);
  assert.equal(outcome.type, "stay");
  assert.equal(outcome.message, "Doesn't fit there");
});

test("COMMIT rejects an off-map drag session", () => {
  const session = { mode: "move", instanceId: "a", size: { cols: 1, rows: 1 },
                     page: 0, col: 0, row: 0, valid: true, offMap: true, drag: true };
  const { session: next, outcome } = nextSession(session, { type: "COMMIT" }, ctx([]));
  assert.equal(next, null);
  assert.equal(outcome.type, "reject");
});
