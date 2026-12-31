/* Vardek widget bridge. Injected into every widget iframe by the daemon
   (see BridgeInjector). Talks postMessage to the parent dashboard runtime;
   widgets never open their own WebSocket. */
(function () {
  "use strict";

  var subs = {};        // channel -> [callback]
  var resizeCbs = [];
  var helperCbs = [];
  var helperResult = null;
  var state = { ready: false, settings: {}, size: null, instanceId: null };

  window.Vardek = {
    get ready() { return state.ready; },
    get settings() { return state.settings; },
    get size() { return state.size; },
    get instanceId() { return state.instanceId; },
    subscribe: function (channel, cb) {
      (subs[channel] = subs[channel] || []).push(cb);
    },
    // Deprecated no-op: no channel accepts commands since Now Playing was
    // removed (1.0.22). Kept so older widgets that call it don't throw.
    sendCommand: function () {},
    onResize: function (cb) { resizeCbs.push(cb); },
    // The latest result of this widget's own helper (manifest permissions.helper):
    // { state: "off" | "waiting" | "ok" | "failed", at, data, reason }.
    onHelper: function (cb) {
      helperCbs.push(cb);
      if (helperResult) cb(helperResult);
    },
    // Macro-pad only: catalog of {id,label,icon} (no command text — parent strips it).
    get actions() { return state.actions; },
    // Escape text before inserting it as HTML. Classic-script widgets can't
    // import the ES-module SDK, so the same helper lives here too.
    escapeHtml: function (value) {
      return String(value).replace(/[&<>"']/g, function (c) {
        return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c];
      });
    },
    runAction: function (id) {
      window.parent.postMessage({ vardek: "action", id: id }, "*");
    },
  };

  window.addEventListener("message", function (event) {
    // ponytail: origin check removed — parent posts arrive with real origin but from opaque
    // context we can't reliably verify; event.source === window.parent is the trust anchor
    if (event.source !== window.parent) return;
    var msg = event.data;
    if (!msg || typeof msg !== "object" || !msg.vardek) return;
    if (msg.vardek === "init") {
      state.settings = msg.settings || {};
      state.size = msg.size || null;
      state.instanceId = msg.instanceId || null;
      state.actions = msg.actions || [];
      state.ready = true;
      document.dispatchEvent(new CustomEvent("vardek:ready"));
    } else if (msg.vardek === "action-result") {
      document.dispatchEvent(new CustomEvent("vardek:action-result",
        { detail: { id: msg.id, ok: msg.ok } }));
    } else if (msg.vardek === "data") {
      var cbs = subs[msg.channel] || [];
      for (var i = 0; i < cbs.length; i++) cbs[i](msg.payload, { ts: msg.ts });
    } else if (msg.vardek === "helper") {
      helperResult = msg.result;
      for (var k = 0; k < helperCbs.length; k++) helperCbs[k](helperResult);
    } else if (msg.vardek === "resize") {
      state.size = msg.size || state.size;
      for (var j = 0; j < resizeCbs.length; j++) resizeCbs[j](state.size);
    }
  });

  function announce() {
    // ponytail: "*" — opaque-origin; parent validates source identity
    window.parent.postMessage({ vardek: "ready" }, "*");
  }
  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", announce);
  } else {
    announce();
  }

  // ---- swipe-to-change-page gesture ----------------------------------
  // Runs in every widget's own document (this script is injected into all
  // of them), so touch/pointer events over a widget reach us directly —
  // they don't bubble across the iframe boundary to the parent. A locked
  // horizontal drag posts a "gesture" message the parent turns into a
  // page change; a mostly-vertical drag is left alone so a widget's own
  // overflow:auto content (e.g. a scrolling list) keeps scrolling normally.
  // touch-action:pan-y — hands vertical panning to native WKWebView scroll
  // untouched; only horizontal stays available for our own gesture below.
  // vardek-drag class kills text-selection highlight for the drag's duration.
  var swipeStyle = document.createElement("style");
  swipeStyle.textContent = "html,body{touch-action:pan-y}" +
    ".vardek-drag,.vardek-drag *{-webkit-user-select:none;user-select:none}";
  document.head.appendChild(swipeStyle);

  var SWIPE_PX = 60, LOCK_PX = 10;
  var startX = 0, startY = 0, lastY = 0, axis = null; // axis: null | "h" | "v"
  var scrollTarget = null;

  // macOS WKWebView has no native touch-drag-to-scroll (unlike iOS) — a
  // finger drag over an overflow:auto list does nothing on its own, only
  // grabbing the visible scrollbar thumb moves it. So once a drag locks
  // vertical, we drive scrollTop ourselves on the nearest scrollable ancestor.
  function findScrollable(el) {
    while (el && el !== document.documentElement) {
      var cs = getComputedStyle(el);
      if ((cs.overflowY === "auto" || cs.overflowY === "scroll") && el.scrollHeight > el.clientHeight) return el;
      el = el.parentElement;
    }
    return document.scrollingElement || document.documentElement;
  }

  document.addEventListener("pointerdown", function (e) {
    startX = e.clientX; startY = e.clientY; lastY = e.clientY; axis = null;
    scrollTarget = findScrollable(e.target);
    document.documentElement.classList.add("vardek-drag");
  }, { passive: true });

  document.addEventListener("pointermove", function (e) {
    var dx = e.clientX - startX, dy = e.clientY - startY;
    if (axis === null) {
      if (Math.abs(dx) < LOCK_PX && Math.abs(dy) < LOCK_PX) return;
      axis = Math.abs(dx) > Math.abs(dy) * 1.5 ? "h" : "v";
    }
    if (axis === "h") { e.preventDefault(); return; }
    if (scrollTarget) scrollTarget.scrollTop -= (e.clientY - lastY);
    lastY = e.clientY;
  }, { passive: false });

  // A drag that locked to an axis (swipe or scroll) must not also "click" what
  // it started on — e.g. a page swipe across the Macro Pad running an action.
  // One-shot capture-phase swallow of the click that follows pointerup.
  function swallowNextClick() {
    function swallow(ev) {
      ev.preventDefault(); ev.stopPropagation(); ev.stopImmediatePropagation();
      document.removeEventListener("click", swallow, true);
    }
    document.addEventListener("click", swallow, true);
    setTimeout(function () { document.removeEventListener("click", swallow, true); }, 50);
  }

  function endDrag(e) {
    document.documentElement.classList.remove("vardek-drag");
    var locked = axis;
    axis = null;
    if (locked !== null) swallowNextClick();
    if (locked !== "h") return;
    var dx = e.clientX - startX;
    if (Math.abs(dx) < SWIPE_PX) return;
    window.parent.postMessage(
      { vardek: "gesture", type: "swipe", dir: dx < 0 ? "left" : "right" }, "*");
  }
  function cancelDrag() {   // the system took the pointer: reset, never a swipe
    document.documentElement.classList.remove("vardek-drag");
    axis = null;
  }
  document.addEventListener("pointerup", endDrag, { passive: true });
  document.addEventListener("pointercancel", cancelDrag, { passive: true });
})();
