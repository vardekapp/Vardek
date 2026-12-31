// Pure core of the Admin hero-map interaction session (drag / arrow-key move /
// click-to-place). No DOM, no globals — every transition is a function of the
// current session, an event, and the config it's placing widgets into.
//
// nextSession(session, event, ctx) -> session'
//   For every event except COMMIT, the return value is the next session (or
//   null). COMMIT is the one event with a decision to report back, so it
//   alone returns { session, outcome } — outcome is one of:
//     { type: "apply", mode, widgetId, instanceId, page, slot }  — valid; caller
//       builds the config patch (new instance id, settings defaults, ...) and
//       ends the session.
//     { type: "stay", message }   — invalid, non-drag: session stays alive
//       (sticky), caller announces `message` and lets the user try again.
//     { type: "reject" }          — invalid, drag: caller snaps back and ends
//       the session (session is already null in the return).
//     { type: "noop" }            — COMMIT with no active session.
//
// "Only one session at a time" is enforced here: START on an already-active
// session is a no-op.
//
// Grid-fit prediction (fits/occupiedCells/firstFreeSlot) lives here too —
// this is the client-side *prediction* copy for drag-preview only.
// ConfigStore is the real enforcer (ADR-0001); these never reject a write,
// they only paint/guess.
(function (root, factory) {
  if (typeof module === "object" && module.exports) module.exports = factory();
  else root.SessionReducer = factory();
})(typeof self !== "undefined" ? self : this, function () {
  "use strict";

  function occupiedCells(widgets, except, page) {
    const taken = new Set();
    widgets.forEach((inst) => {
      if (inst.instanceId === except) return;
      if ((inst.page ?? 0) !== page) return;
      for (let c = inst.slot.col; c < inst.slot.col + inst.slot.cols; c++)
        for (let r = inst.slot.row; r < inst.slot.row + inst.slot.rows; r++)
          taken.add(c + "," + r);
    });
    return taken;
  }

  function fits(col, row, size, grid, taken) {
    if (col + size.cols > grid.columns || row + size.rows > grid.rows) return false;
    for (let c = col; c < col + size.cols; c++)
      for (let r = row; r < row + size.rows; r++)
        if (taken.has(c + "," + r)) return false;
    return true;
  }

  // heroGrids always renders one page past the highest used page (a blank
  // "New page" drop target), so the carryable page range is maxUsedPage(widgets) + 1.
  function maxPage(widgets) {
    return widgets.reduce((m, w) => Math.max(m, w.page ?? 0), 0);
  }

  function firstFreeSlot(widgets, grid, size) {
    const mp = maxPage(widgets);
    for (let page = 0; page <= mp + 1; page++) {
      const taken = occupiedCells(widgets, null, page);
      for (let r = 0; r + size.rows <= grid.rows; r++)
        for (let c = 0; c + size.cols <= grid.columns; c++)
          if (fits(c, r, size, grid, taken))
            return { page, slot: { col: c, row: r, cols: size.cols, rows: size.rows } };
    }
    return null;
  }

  function clampAndValidate(session, ctx, page, col, row) {
    const size = session.size;
    const col2 = Math.max(0, Math.min(col, ctx.grid.columns - size.cols));
    const row2 = Math.max(0, Math.min(row, ctx.grid.rows - size.rows));
    const taken = occupiedCells(ctx.widgets, session.instanceId, page);
    const valid = fits(col2, row2, size, ctx.grid, taken);
    return Object.assign({}, session, { page, col: col2, row: row2, valid, offMap: false });
  }

  function nextSession(session, event, ctx) {
    switch (event.type) {
      case "START": {
        if (session) return session;
        const started = Object.assign({ valid: false, offMap: false }, event.opts);
        return clampAndValidate(started, ctx, started.page, started.col, started.row);
      }

      case "MOVE_TO":
        if (!session) return session;
        return clampAndValidate(session, ctx, event.page, event.col, event.row);

      case "MOVE_BY": {
        if (!session) return session;
        const mp = maxPage(ctx.widgets) + 1;
        let page = session.page;
        let col = session.col + event.dc, row = session.row + event.dr;
        // Walking off the left/right edge carries the tile to the neighboring page.
        if (col < 0 && page > 0) { page--; col = ctx.grid.columns - session.size.cols; }
        else if (col > ctx.grid.columns - session.size.cols && page < mp) { page++; col = 0; }
        return clampAndValidate(session, ctx, page, col, row);
      }

      case "PAGE_JUMP": {
        if (!session) return session;
        const mp = maxPage(ctx.widgets) + 1;
        const page = Math.max(0, Math.min(session.page + event.direction, mp));
        return clampAndValidate(session, ctx, page, session.col, session.row);
      }

      case "OFF_MAP":
        if (!session) return session;
        return Object.assign({}, session, { offMap: true, valid: false });

      case "COMMIT": {
        if (!session) return { session: null, outcome: { type: "noop" } };
        if (session.offMap || !session.valid) {
          if (session.drag) return { session: null, outcome: { type: "reject" } };
          return { session, outcome: { type: "stay", message: "Doesn't fit there" } };
        }
        return {
          session: null,
          outcome: {
            type: "apply",
            mode: session.mode,
            widgetId: session.widgetId,
            instanceId: session.instanceId,
            page: session.page,
            slot: { col: session.col, row: session.row, cols: session.size.cols, rows: session.size.rows },
          },
        };
      }

      default:
        return session;
    }
  }

  return { nextSession, occupiedCells, fits, firstFreeSlot, maxPage };
});
