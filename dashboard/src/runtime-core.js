// Pure runtime helpers, DOM-free so they unit-test under node:
//  - bounded pending-message store for widgets that have not completed the
//    ready handshake (latest resize + latest frame per data channel, so a
//    broken or hostile widget that never sends ready cannot grow the parent's
//    memory or trigger a replay burst)
//  - live-frame delivery decision + visible-only channel computation.
// Keys/channels derive ONLY from parent-constructed messages and validated
// manifest subscriptions — never from widget-supplied fields.
(function (root, factory) {
  if (typeof module === "object" && module.exports) module.exports = factory();
  else root.RuntimeCore = factory();
})(typeof self !== "undefined" ? self : this, function () {
  "use strict";

  var PENDING_CAP = 50;   // hard bound for unkeyed messages (none today; safety net)

  function pendingKey(msg) {
    if (msg.vardek === "resize") return "resize";
    if (msg.vardek === "data") return "data:" + msg.channel;
    return null;
  }

  /* Mutates `pending` (the entry's queue array). Keyed messages replace their
     predecessor in place, preserving first-seen order for replay. */
  function putPending(pending, msg) {
    var key = pendingKey(msg);
    if (key !== null) {
      for (var i = 0; i < pending.length; i++) {
        if (pendingKey(pending[i]) === key) { pending[i] = msg; return; }
      }
    }
    pending.push(msg);
    if (pending.length > PENDING_CAP) pending.shift();
  }

  /* Where an incoming live-data frame goes for one widget entry: non-ready
     widgets queue (coalesced, so latest state is there when ready fires);
     ready+visible post immediately; ready+hidden skip — the runtime's
     lastFrames cache delivers current state when the page shows. */
  function routeAction(entry) {
    if (!entry.ready) return "queue";
    return entry.visible ? "post" : "skip";
  }

  /* Channels the runtime needs from the daemon: control channels always, data
     channels only for widgets on the visible carousel page — hidden pages must
     not keep hardware sampling alive. */
  function neededChannels(entries) {
    var channels = { config: true, secrets: true, widgets: true, helper: true };
    entries.forEach(function (entry) {
      if (!entry.visible) return;
      ((entry.widget && entry.widget.subscriptions) || []).forEach(function (channel) {
        channels[channel] = true;
      });
    });
    return channels;
  }

  // Per-widget token bucket shared by both message listeners. Entry objects are
  // parent-owned (resolved from event.source), so a widget cannot reset its budget.
  var MSG_BUDGET = 30, MSG_REFILL_PER_SEC = 10;
  function allowMessage(entry, now) {
    var b = entry._msgBucket || (entry._msgBucket = { tokens: MSG_BUDGET, at: now });
    b.tokens = Math.min(MSG_BUDGET, b.tokens + (now - b.at) / 1000 * MSG_REFILL_PER_SEC);
    b.at = now;
    if (b.tokens < 1) return false;
    b.tokens -= 1;
    return true;
  }

  // Escalating wait after each canceled external-link sheet, per widget.
  var LINK_COOLDOWNS = [0, 10000, 30000, 120000];
  function linkCooldownMs(cancelCount) {
    return LINK_COOLDOWNS[Math.min(cancelCount, LINK_COOLDOWNS.length - 1)];
  }

  return { putPending: putPending, pendingKey: pendingKey, PENDING_CAP: PENDING_CAP,
           routeAction: routeAction, neededChannels: neededChannels,
           allowMessage: allowMessage,
           linkCooldownMs: linkCooldownMs, MSG_BUDGET: MSG_BUDGET, MSG_REFILL_PER_SEC: MSG_REFILL_PER_SEC };
});
