// Config writes from Admin, without lost updates.
//  - createSaver: one shared PUT path for every Admin script block. Sends the
//    revision the edit was based on (If-Match); on 409 it reloads the latest
//    config and reports the conflict instead of silently overwriting.
//  - Undo helpers apply the inverse of ONE edit to the CURRENT config, instead
//    of replaying a whole earlier snapshot (which also reverted unrelated edits).
(function (root, factory) {
  if (typeof module === "object" && module.exports) module.exports = factory();
  else root.ConfigEdits = factory();
})(typeof self !== "undefined" ? self : this, function () {
  "use strict";

  function clone(value) { return JSON.parse(JSON.stringify(value)); }

  /* Re-adds removed widget placements that aren't already back. */
  function restoreInstances(current, removed) {
    var next = clone(current);
    var have = {};
    next.widgets.forEach(function (w) { have[w.instanceId] = true; });
    removed.forEach(function (inst) { if (!have[inst.instanceId]) next.widgets.push(clone(inst)); });
    return next;
  }

  /* Re-adds a deleted profile (and its active flag if nothing else took it). */
  function restoreProfile(current, profile, wasActive) {
    var next = clone(current);
    next.profiles = next.profiles || [];
    if (!next.profiles.some(function (p) { return p.name === profile.name; })) next.profiles.push(clone(profile));
    if (wasActive && !next.activeProfile) next.activeProfile = profile.name;
    return next;
  }

  /* Undo a profile activation: only the layout fields activation replaced. */
  function restoreLayout(current, previous) {
    var next = clone(current);
    next.widgets = clone(previous.widgets);
    next.carousel = clone(previous.carousel);
    if (previous.activeProfile === undefined) delete next.activeProfile;
    else next.activeProfile = previous.activeProfile;
    return next;
  }

  /* opts: { fetch, onApplied(config) }. Returns { load, refresh, save }. */
  function createSaver(opts) {
    var revision = null;
    function load() {
      // The Admin marker is what returns Macro Pad command text; without it the daemon sends the
      // catalogue only, and saving that back would erase every command.
      return opts.fetch("/api/config", { headers: { "X-Vardek-Admin": "1" } }).then(function (r) {
        if (!r.ok) throw new Error("HTTP " + r.status);
        revision = r.headers.get("X-Vardek-Revision");
        return r.json();
      });
    }
    function refresh() {
      return load().then(function (config) { opts.onApplied(config); return config; });
    }
    function save(next, headers) {
      var h = Object.assign({}, headers);
      if (revision) h["If-Match"] = revision;
      return opts.fetch("/api/config", { method: "PUT", headers: h, body: JSON.stringify(next) })
        .then(function (r) {
          if (r.status === 204) {
            revision = r.headers.get("X-Vardek-Revision") || revision;
            opts.onApplied(next);
            return { ok: true };
          }
          return r.json().catch(function () { return {}; }).then(function (body) {
            var error = body.error || ("HTTP " + r.status);
            if (r.status !== 409) return { ok: false, error: error };
            return refresh().then(function () { return { ok: false, conflict: true, error: error }; },
                                  function () { return { ok: false, conflict: true, error: error }; });
          });
        })
        .catch(function (err) { return { ok: false, error: (err && err.message) || String(err) }; });
    }
    return { load: load, refresh: refresh, save: save };
  }

  return { restoreInstances: restoreInstances, restoreProfile: restoreProfile,
           restoreLayout: restoreLayout, createSaver: createSaver };
});
