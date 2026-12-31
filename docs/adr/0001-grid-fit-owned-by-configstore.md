---
status: accepted
---

# Grid-fit validation is owned by ConfigStore, not duplicated in Admin and the dashboard runtime

The "does this widget placement overlap another, or fall outside the grid" rule was
implemented independently in `admin/index.html`, `dashboard/src/runtime.js`, and
`ConfigStore.swift` — and the `ConfigStore` copy was the weakest of the three: it
never checked overlap or bounds at all, so `PUT /api/config` could persist an
invalid layout. We decided `ConfigStore.validate()` becomes the sole enforcer of
overlap + bounds, applied uniformly on load, hot-reload, and write; Admin's
`fits()`/`occupiedCells()` stay as drag-preview prediction only, and
`runtime.js` drops its now-redundant overlap check but keeps its
unknown-widget-id and size-allowed-by-manifest checks, since those can drift
independent of any config write (e.g. an add-on widget file is deleted after
being placed).

## Considered options

- **Give `ConfigStore` a `WidgetLibrary` dependency**, so the same check could also
  validate size-allowed-by-manifest and unknown-widget-id server-side. Rejected:
  `main.swift` constructs and validates `ConfigStore` before `WidgetLibrary`
  exists, so a manifest-aware check would require
  reordering startup or deferring validation. Scope stayed to what needs only
  grid dimensions + widget slots — overlap and bounds.
- **Reject invalid configs on load, like any other invalid file.** Rejected: the
  app already shipped (1.0.7) without this check, so an existing user could
  already have an overlapping layout on disk. Hard-failing startup would brick
  those installs.

## Decision: load, reload, and write are handled asymmetrically

- **`init()` (cold start):** auto-repairs — drops the offending instance(s),
  writes the cleaned config back to disk immediately (one-time fix, not
  re-derived every launch), logs the dropped instanceId(s) and reason. No
  Admin UI change; this is expected to be a rare cold-start edge case now that
  the write path rejects going forward, not a steady-state occurrence.
- **`reloadFromDisk()` (live daemon, file hand-edited on disk):** unchanged —
  rejects and keeps serving the last-good in-memory config. A live daemon
  never silently rewrites a hand-edit's intent.
- **`replace()` / `replace(withJSON:)` (`PUT /api/config`):** hard reject,
  `400` + reason. Admin's `commitSession` already does optimistic-update +
  revert-on-`400`, so this needed no new client
  plumbing.

## Consequences

- A future manifest-aware check (size-allowed, unknown-widget-id, server-side)
  would need to either inject `WidgetLibrary` into `ConfigStore` or reorder
  `main.swift`'s startup sequence — don't add it to `ConfigStore.validate()`
  without revisiting that ordering.
- `runtime.js`'s `validate()` is not fully redundant post-refactor — its
  unknown-widget and size-allowed checks are still load-bearing.
