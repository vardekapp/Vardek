/* Vardek dashboard runtime: renders the widget grid from config, hosts one
   sandboxed iframe per enabled instance, and multiplexes a single WebSocket
   to all widgets via postMessage (contract shared with dashboard/vardek.js).
   Also relays xemd-protocol requests from xemd-compat widgets (Task 5). */
(function () {
  "use strict";

  var gridEl = document.getElementById("grid");
  var overlayEl = document.getElementById("overlay");
  var bootEl = document.getElementById("boot");

  var config = null;
  // No prototype: a widget id such as "__proto__" must be an ordinary key, never the object's prototype.
  var widgetsById = Object.create(null);   // widgetId -> library widget (manifest fields + source)
  var active = {};               // instanceId -> { instance, widget, iframe, cell, ready, pendingData, refreshTimer }
  var ws = null;
  var subscribed = {};           // channel -> true (what we've told the daemon)
  var nativeHost = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.vardekHost;
  var nativeLinkPending = false;
  var lastWidgetSwipeAt = 0;   // debounce widget-reported swipes (carousel hijack guard)
  var nativeReady = false;

  // carousel state
  var currentPage = 0;
  var carouselKey = null;        // re-arm key: pages.join(",") + "|" + intervalSec
  var carouselTimer = null;
  var carouselPages = [];        // sorted distinct page numbers of valid instances
  var carouselSec = 0;

  // #pager dot strip — created dynamically; hidden until pages > 1
  var pagerEl = document.createElement("div");
  pagerEl.id = "pager";
  pagerEl.hidden = true;
  document.body.appendChild(pagerEl);
  // tap anywhere on strip: advance one page and reset timer so user gets a full interval
  pagerEl.addEventListener("click", function () { advancePage(); startTimer(); });

  // ---- swipe-to-change-page (gestures starting on empty grid chrome —
  // swipes starting over a widget are detected in that iframe's own
  // document by vardek.js and relayed here via a "gesture" postMessage) ---
  (function () {
    var swipeStyle = document.createElement("style");
    swipeStyle.textContent = "html,body{touch-action:pan-y}" +
      ".vardek-drag,.vardek-drag *{-webkit-user-select:none;user-select:none}";
    document.head.appendChild(swipeStyle);

    var SWIPE_PX = 60, LOCK_PX = 10;
    var startX = 0, startY = 0, axis = null;
    document.addEventListener("pointerdown", function (e) {
      startX = e.clientX; startY = e.clientY; axis = null;
      document.documentElement.classList.add("vardek-drag");
    }, { passive: true });
    document.addEventListener("pointermove", function (e) {
      if (axis === "v") return;
      var dx = e.clientX - startX, dy = e.clientY - startY;
      if (axis === null) {
        if (Math.abs(dx) < LOCK_PX && Math.abs(dy) < LOCK_PX) return;
        axis = Math.abs(dx) > Math.abs(dy) * 1.5 ? "h" : "v";
      }
      if (axis === "h") e.preventDefault();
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
      if (Math.abs(dx) < SWIPE_PX || carouselPages.length < 2) return;
      if (dx < 0) advancePage(); else reversePage();
      startTimer();
    }
    function cancelDrag() {
      document.documentElement.classList.remove("vardek-drag");
      axis = null;
    }
    document.addEventListener("pointerup", endDrag, { passive: true });
    document.addEventListener("pointercancel", cancelDrag, { passive: true });
  })();

  // ---- validation -----------------------------------------------------------

  function sizeAllowed(widget, slot) {
    return widget.sizes.some(function (s) { return s.cols === slot.cols && s.rows === slot.rows; });
  }

  /* Returns { valid: [instance...], problems: ["text"...] }.
     Grid-fit (overlap + bounds) is ConfigStore's job (ADR-0001) — the daemon
     rejects an invalid layout before it's ever written, so a loaded config is
     trusted on that front. What's still checked here is state ConfigStore
     can't see: whether the widget referenced still exists in the library,
     and whether its manifest still offers this size — both can go stale
     without any config write, e.g. an add-on widget file gets deleted. */
  function validate(cfg) {
    var valid = [], problems = [];
    cfg.widgets.forEach(function (inst) {
      if (!inst.enabled) return;
      var widget = widgetsById[inst.widgetId];
      var slot = inst.slot;
      if (!widget) {
        problems.push(inst.instanceId + ": unknown widget " + inst.widgetId);
      } else if (!widget.installationID) {
        problems.push(inst.instanceId + ": widget installation unavailable " + inst.widgetId);
      } else if (widget.approved !== true) {
        // Not mounted until the owner approves this exact installation (the daemon reports bundled
        // widgets as approved). The daemon refuses to serve its files as well; this only says why
        // the cell is empty.
        problems.push(inst.instanceId + ": " + inst.widgetId +
                      (widget.unconfirmed ? " is stopped until its approval can be checked" : " needs approval in Settings"));
      } else if (!sizeAllowed(widget, slot)) {
        problems.push(inst.instanceId + ": size " + slot.cols + "x" + slot.rows +
                      " not allowed by " + inst.widgetId);
      } else {
        valid.push(inst);
      }
    });
    return { valid: valid, problems: problems };
  }

  // ---- carousel helpers -----------------------------------------------------

  /* Toggle .off-page on every mounted cell based on currentPage, and tell the
     widget when its own visibility actually changes (only on transition, not
     every call) so rAF-driven widgets can pause/resume cleanly instead of
     jump-cutting dt on the frame after display:none lifts. */
  function applyPageVisibility() {
    Object.keys(active).forEach(function (id) {
      var entry = active[id];
      var cell = entry.cell;
      // ponytail: display:none has ~1 s hidden-timer stale ceiling in WKWebView;
      // use visibility:hidden if timers must keep running at full rate
      var isOffPage = (parseInt(cell.dataset.page, 10) || 0) !== currentPage;
      cell.classList.toggle("off-page", isOffPage);
      var visible = !isOffPage;
      if (entry.visible !== visible) {
        entry.visible = visible;
        if (entry.ready) {
          post(entry, { type: "xemd:event", name: "pageVisibility", data: { visible: visible } });
          // frames were skipped while hidden — hand over current state now
          if (visible) { deliverCached(entry); loadHelper(entry); }
        }
      }
    });
    // hidden pages must not keep daemon-side sampling alive; visible ones must resume
    syncSubscriptions();
  }

  /* Reflect carouselPages / currentPage on the pager. Rebuild the dot strip only
     when the page count changes; a page advance just re-toggles .current (this
     runs on every carousel tick, forever). */
  var pagerDotCount = -1;
  function updatePager() {
    pagerEl.hidden = carouselPages.length < 2;
    if (carouselPages.length < 2) { pagerDotCount = carouselPages.length; return; }
    if (pagerDotCount !== carouselPages.length) {
      pagerEl.innerHTML = "";
      carouselPages.forEach(function () {
        var dot = document.createElement("span");
        dot.className = "pager-dot";
        pagerEl.appendChild(dot);
      });
      pagerDotCount = carouselPages.length;
    }
    var dots = pagerEl.children;
    for (var i = 0; i < dots.length; i++) {
      dots[i].classList.toggle("current", carouselPages[i] === currentPage);
    }
  }

  /* Move to the next/previous page in carouselPages (wraps around). */
  function advancePage() {
    var idx = carouselPages.indexOf(currentPage);
    currentPage = carouselPages[(idx + 1) % carouselPages.length];
    applyPageVisibility();
    updatePager();
  }
  function reversePage() {
    var idx = carouselPages.indexOf(currentPage);
    currentPage = carouselPages[(idx - 1 + carouselPages.length) % carouselPages.length];
    applyPageVisibility();
    updatePager();
  }

  /* (Re)start the interval timer using current carouselPages / carouselSec. */
  function startTimer() {
    if (carouselTimer) clearInterval(carouselTimer);
    carouselTimer = null;
    if (carouselPages.length > 1 && carouselSec > 0) {
      carouselTimer = setInterval(advancePage, carouselSec * 1000);
    }
  }

  /* Called from render. Re-arm key = pages.join(",") + "|" + intervalSec.
     Unchanged key leaves timer and currentPage alone (hot-reload safe). */
  function armCarousel(pages, intervalSec) {
    carouselPages = pages;
    var key = pages.join(",") + "|" + intervalSec;
    if (key === carouselKey) return;
    carouselKey = key;
    carouselSec = intervalSec;
    startTimer();
  }

  // ---- rendering ------------------------------------------------------------

  function pixelSize(cfg, slot) {
    var g = cfg.grid.gutterPx;
    var cellW = (window.innerWidth - g * (cfg.grid.columns + 1)) / cfg.grid.columns;
    var cellH = (window.innerHeight - g * (cfg.grid.rows + 1)) / cfg.grid.rows;
    return {
      cols: slot.cols, rows: slot.rows,
      pixelWidth: Math.round(cellW * slot.cols + g * (slot.cols - 1)),
      pixelHeight: Math.round(cellH * slot.rows + g * (slot.rows - 1)),
    };
  }

  /* Every message to a widget goes through here, and leaves one MessageChannel hop later.
     WebKit hands a user gesture on to a postMessage made inside its handler, so a message
     sent straight from a pager tap or a page swipe would let a widget start sound without
     its tile being touched. A message delivered from a port task carries no gesture. One
     queue for every sender keeps the order a direct post would have had; a frame that is
     gone by its turn is skipped. */
  var outbox = [];
  var outboxChannel;
  function deliverNext() {
    var next = outbox.shift();
    // ponytail: "*" target required — opaque-origin iframes can't be addressed by origin string
    if (next && next[0].iframe.contentWindow) next[0].iframe.contentWindow.postMessage(next[1], "*");
  }
  function openOutbox() {
    var fresh = new MessageChannel();   // if this throws, the old channel stays for the next look
    // A replaced channel may only have been slow; closed, its late tasks cannot also deliver.
    if (outboxChannel) outboxChannel.port1.close();
    outboxChannel = fresh;
    outboxChannel.port1.onmessage = deliverNext;
    // One task per message already waiting; a task that finds the queue empty does nothing.
    outbox.forEach(function () { outboxChannel.port2.postMessage(0); });
  }
  openOutbox();
  function post(entry, msg) {
    outbox.push([entry, msg]);
    outboxChannel.port2.postMessage(0);
  }
  /* WebKit runs port tasks through its network process. If that process exits, this channel
     never delivers again and every widget would go silent while the queue grows; a new channel
     works. So a channel whose queue head has not moved between two looks is replaced. The
     timer starts at load, outside any gesture, and only posts port tasks.
     ponytail: the queue has no cap; it relies on a new channel delivering within a look or
     two. Cap it (keep the newest per widget) if a WebKit ever keeps every channel dead. */
  var outboxHead;
  setInterval(function () {
    if (outbox.length && outbox[0] === outboxHead) openOutbox();
    outboxHead = outbox[0];
  }, 2000);

  /* Queue a message for a not-yet-ready widget. Coalesced + bounded via
     PendingQueue (latest resize, latest frame per data channel) so a widget
     that never completes the ready handshake can't grow memory without end. */
  function queuePending(entry, msg) {
    RuntimeCore.putPending(entry.pendingData, msg);
  }

  /* Sent once right after a widget's ready handshake, so a widget mounted
     directly onto a currently-hidden carousel page gets an initial `false`
     instead of defaulting to visible. Later changes come from applyPageVisibility(). */
  function sendInitialVisibility(entry) {
    var isOffPage = (parseInt(entry.cell.dataset.page, 10) || 0) !== currentPage;
    entry.visible = !isOffPage;
    post(entry, { type: "xemd:event", name: "pageVisibility", data: { visible: entry.visible } });
  }

  /* Settings filtered to exclude secret-typed fields (defense-in-depth). */
  function filteredSettings(entry) {
    var schema = entry.widget.settingsSchema || {};
    var raw = entry.instance.settings || {};
    var out = {};
    Object.keys(raw).forEach(function (k) {
      var s = schema[k];
      if (!s || s.type !== "secret") out[k] = raw[k];
    });
    return out;
  }

  function isBundledMacroPad(entry) {
    return entry.widget.id === "com.vardek.macro-pad" &&
      entry.widget.source === "bundled" && !!entry.widget.installationID;
  }

  function initMessage(entry) {
    var msg = { vardek: "init", instanceId: entry.instance.instanceId,
                widgetId: entry.instance.widgetId,
                refreshInterval: entry.widget.refreshInterval || null,
                settings: filteredSettings(entry),
                size: pixelSize(config, entry.instance.slot) };
    // Macro-pad gets the action catalog (id/label/icon ONLY — never command text).
    // Only the actions this placement lists (settings.actions); empty means all.
    // The daemon enforces the same list on run.
    if (isBundledMacroPad(entry)) {
      var listed = String((entry.instance.settings || {}).actions || "").split(",")
        .map(function (s) { return s.trim(); }).filter(Boolean);
      msg.actions = (config.actions || []).filter(function (a) {
        return !listed.length || listed.indexOf(a.id) !== -1;
      }).map(function (a) {
        return { id: a.id, label: a.label, icon: a.icon || null };
      });
    }
    return msg;
  }

  function placeCell(cell, slot) {
    cell.style.gridColumn = (slot.col + 1) + " / span " + slot.cols;
    cell.style.gridRow = (slot.row + 1) + " / span " + slot.rows;
  }

  /* Apply scale-to-fit transform on a canvas-sized iframe within its cell.
     Called on mount and on resize for canvas widgets. */
  function updateCanvasScale(iframe, canvas, size) {
    var scale = Math.min(size.pixelWidth / canvas.width, size.pixelHeight / canvas.height);
    var ox = Math.round((size.pixelWidth - canvas.width * scale) / 2);
    var oy = Math.round((size.pixelHeight - canvas.height * scale) / 2);
    iframe.style.left = ox + "px";
    iframe.style.top = oy + "px";
    iframe.style.transform = "scale(" + scale + ")";
  }

  /* Start per-widget auto-refresh timer (xemd:event refresh), page-gated.
     Stored on entry.refreshTimer so it can be cleared on unmount. */
  function startRefreshTimer(entry) {
    if (!entry.widget.refreshInterval) return;
    entry.refreshTimer = setInterval(function () {
      if ((parseInt(entry.cell.dataset.page, 10) || 0) !== currentPage) return;  // page-gated
      if (!entry.ready) return;
      post(entry, { type: "xemd:event", name: "refresh" });
    }, entry.widget.refreshInterval * 1000);
  }

  function mount(inst, widget) {
    var cell = document.createElement("div");
    cell.className = "widget-cell";
    cell.dataset.page = inst.page || 0;
    placeCell(cell, inst.slot);
    var iframe = document.createElement("iframe");
    iframe.setAttribute("sandbox", "allow-scripts");
    iframe.src = "vardek-widget://local/widgets/" + encodeURIComponent(inst.widgetId) + "/" +
                 encodeURIComponent(widget.installationID) + "/" + widget.entry;

    // Scale-to-fit: applied only when manifest declares a fixed canvas (xemd widgets).
    // V1 widgets (no canvas) fill the cell via CSS (position:absolute; inset:0; 100%/100%).
    if (widget.canvas) {
      var c = widget.canvas;
      // Override CSS inset:0 / width:100% / height:100% with fixed canvas dimensions.
      iframe.style.right = "auto";
      iframe.style.bottom = "auto";
      iframe.style.width = c.width + "px";
      iframe.style.height = c.height + "px";
      iframe.style.transformOrigin = "top left";
      updateCanvasScale(iframe, c, pixelSize(config, inst.slot));
    }

    cell.appendChild(iframe);
    gridEl.appendChild(cell);
    var entry = { instance: inst, widget: Object.freeze(Object.assign({}, widget)), iframe: iframe, cell: cell,
                  ready: false, pendingData: [], refreshTimer: null };
    startRefreshTimer(entry);
    return entry;
  }

  function settingsEqual(a, b) { return JSON.stringify(a || {}) === JSON.stringify(b || {}); }
  function slotEqual(a, b) {
    return a.col === b.col && a.row === b.row && a.cols === b.cols && a.rows === b.rows;
  }

  // Wallpaper behind the grid: color always applies, image (served from the
  // daemon's /background/ dir) layers on top when present; absent → defaults.
  function applyBackground(bg) {
    var body = document.body;
    body.style.backgroundColor = (bg && bg.color) || "";
    body.style.backgroundImage = (bg && bg.image)
      ? 'url("/background/' + encodeURIComponent(bg.image) + '")' : "";
    body.style.backgroundSize = "cover";
    body.style.backgroundPosition = "center";
    body.style.backgroundRepeat = "no-repeat";
  }

  function render(cfg) {
    config = cfg;
    applyBackground(cfg.background);
    gridEl.style.gridTemplateColumns = "repeat(" + cfg.grid.columns + ", 1fr)";
    gridEl.style.gridTemplateRows = "repeat(" + cfg.grid.rows + ", 1fr)";
    gridEl.style.gap = cfg.grid.gutterPx + "px";
    gridEl.style.padding = cfg.grid.gutterPx + "px";

    var result = validate(cfg);
    var next = {};

    result.valid.forEach(function (inst) {
      var widget = widgetsById[inst.widgetId];
      var existing = active[inst.instanceId];
      if (existing && existing.instance.widgetId === inst.widgetId &&
          settingsEqual(existing.instance.settings, inst.settings) &&
          existing.widget.installationID === widget.installationID) {
        // keep the iframe; move/resize if the slot changed
        if (!slotEqual(existing.instance.slot, inst.slot)) {
          placeCell(existing.cell, inst.slot);
          existing.instance = inst;
          var newSize = pixelSize(cfg, inst.slot);
          // update canvas scale before sending resize so widget sees correct dimensions
          if (existing.widget.canvas) updateCanvasScale(existing.iframe, existing.widget.canvas, newSize);
          var resizeMsg = { vardek: "resize", size: newSize };
          if (existing.ready) post(existing, resizeMsg);
          else queuePending(existing, resizeMsg);   // drained after init
        } else {
          existing.instance = inst;
        }
        existing.cell.dataset.page = inst.page || 0;   // page-only change: no remount/resize
        next[inst.instanceId] = existing;
        delete active[inst.instanceId];
      } else {
        if (existing) {
          if (existing.refreshTimer) clearInterval(existing.refreshTimer);
          existing.cell.remove();
          delete active[inst.instanceId];
        }
        next[inst.instanceId] = mount(inst, widget);
      }
    });
    // whatever is left in `active` is gone from config: tear down
    Object.keys(active).forEach(function (id) {
      if (active[id].refreshTimer) clearInterval(active[id].refreshTimer);
      active[id].cell.remove();
    });
    active = next;

    // carousel: compute sorted distinct pages; fall back if current page was removed
    var pages = [];
    result.valid.forEach(function (inst) {
      var p = inst.page || 0;
      if (pages.indexOf(p) === -1) pages.push(p);
    });
    pages.sort(function (a, b) { return a - b; });
    if (pages.length && pages.indexOf(currentPage) === -1) currentPage = pages[0];
    armCarousel(pages, (cfg.carousel && cfg.carousel.intervalSec) || 0);
    applyPageVisibility();
    updatePager();

    overlayEl.innerHTML = "";
    overlayEl.hidden = result.problems.length === 0;
    result.problems.forEach(function (text) {
      console.warn("vardek: skipped widget instance — " + text);
      var line = document.createElement("div");
      line.textContent = text;
      overlayEl.appendChild(line);
    });

    bootEl.remove();
    syncSubscriptions();
  }

  // ---- live resize ----------------------------------------------------------
  // Grid tracks the viewport via fr units, but canvas widgets keep a stale
  // scale transform and widgets never hear about new pixel sizes without this.

  var resizeTimer = null;
  window.addEventListener("resize", function () {
    if (resizeTimer) clearTimeout(resizeTimer);
    resizeTimer = setTimeout(function () {
      if (!config) return;
      Object.keys(active).forEach(function (id) {
        var entry = active[id];
        var size = pixelSize(config, entry.instance.slot);
        if (entry.widget.canvas) updateCanvasScale(entry.iframe, entry.widget.canvas, size);
        var msg = { vardek: "resize", size: size };
        if (entry.ready) post(entry, msg);
        else queuePending(entry, msg);
      });
    }, 150);
  });

  // ---- websocket mux --------------------------------------------------------

  function neededChannels() {
    return RuntimeCore.neededChannels(Object.keys(active).map(function (id) { return active[id]; }));
  }

  function syncSubscriptions() {
    if (!ws || ws.readyState !== WebSocket.OPEN) return;
    var needed = neededChannels();
    var toSubscribe = Object.keys(needed).filter(function (c) { return !subscribed[c]; });
    var toUnsubscribe = Object.keys(subscribed).filter(function (c) { return !needed[c]; });
    if (toSubscribe.length) ws.send(JSON.stringify({ type: "subscribe", channels: toSubscribe }));
    if (toUnsubscribe.length) ws.send(JSON.stringify({ type: "unsubscribe", channels: toUnsubscribe }));
    subscribed = needed;
  }

  /* Fire an immediate refresh on every active widget matching widgetId (secrets change). */
  // A rescan can add/remove/change widgets after this tab already fetched
  // /api/widgets once at boot; without this, a newly-added widget stays
  // "unknown" (validate() below) in every dashboard tab until it reloads.
  // The same message says a widget was revoked, so a failed read must not leave the old
  // answer in place: user widgets are stopped until a retry confirms they are approved.
  var libraryRefresh = 0;   // the newest refresh; an older reply or retry is ignored
  function refreshLibrary() {
    var refresh = ++libraryRefresh;
    var delay = 500;
    function attempt() {
      if (refresh !== libraryRefresh) return;
      fetch("/api/widgets").then(function (r) {
        if (!r.ok) throw new Error("widget list HTTP " + r.status);
        return r.json();
      }).then(function (data) {
        if (refresh !== libraryRefresh) return;
        var next = Object.create(null);
        data.widgets.forEach(function (w) { next[w.id] = w; });
        widgetsById = next;
        if (config) render(config);
      }, function () {
        if (refresh !== libraryRefresh) return;
        stopUserWidgets();
        setTimeout(attempt, delay);
        delay = Math.min(delay * 2, 5000);
      });
    }
    attempt();
  }

  function stopUserWidgets() {
    Object.keys(widgetsById).forEach(function (id) {
      if (widgetsById[id].source !== "bundled" && widgetsById[id].approved === true) {
        widgetsById[id] = Object.assign({}, widgetsById[id], { approved: false, unconfirmed: true });
      }
    });
    if (config) render(config);
  }

  function clearSecretStatus() {
    Object.keys(active).forEach(function (id) { active[id].secretStatus = null; });
  }

  function refreshAffected(widgetId) {
    Object.keys(active).forEach(function (id) {
      var entry = active[id];
      if (entry.instance.widgetId !== widgetId) return;
      if (entry.ready) post(entry, { type: "xemd:event", name: "refresh" });
    });
  }

  var lastFrames = {};   // channel -> latest data msg; bounded by daemon channel names

  function routeData(frame) {
    var msg = { vardek: "data", channel: frame.channel, payload: frame.payload, ts: frame.ts };
    lastFrames[frame.channel] = msg;
    Object.keys(active).forEach(function (id) {
      var entry = active[id];
      if ((entry.widget.subscriptions || []).indexOf(frame.channel) === -1) return;
      var action = RuntimeCore.routeAction(entry);
      if (action === "post") post(entry, msg);
      else if (action === "queue") queuePending(entry, msg);
      // "skip": hidden — deliverCached() hands over lastFrames when the page shows
    });
  }

  /* Latest cached frame for each of the entry's subscribed channels — sent when
     its page becomes visible so the widget paints current state immediately
     instead of waiting for the next daemon tick / hub replay. */
  function deliverCached(entry) {
    (entry.widget.subscriptions || []).forEach(function (channel) {
      if (lastFrames[channel]) post(entry, lastFrames[channel]);
    });
  }

  /* Hand a widget the latest result of its own helper (permissions.helper). The daemon only
     says that a result changed; the result is fetched for this exact installation, so no other
     widget's frame is ever near it. A hidden widget gets it when its page shows. */
  function loadHelper(entry) {
    if (!entry.visible || !(entry.widget.permissions || {}).helper) return;
    var load = entry.helperLoad = (entry.helperLoad || 0) + 1;   // an older reply is ignored
    fetch("/api/widgets/" + encodeURIComponent(entry.widget.id) + "/helper",
          { headers: { "X-Vardek-Relay": "1", "X-Vardek-Installation": entry.widget.installationID } })
      .then(function (r) {
        if (!r.ok) throw new Error("helper result HTTP " + r.status);
        return r.json();
      })
      .then(function (result) {
        if (load !== entry.helperLoad || active[entry.instance.instanceId] !== entry) return;
        post(entry, { vardek: "helper", result: result });
      })
      .catch(function () {});   // the next result or page change asks again
  }

  /* No widgetId means every widget: after a reconnect, when a change may have been missed. */
  function helperChanged(widgetId) {
    Object.keys(active).forEach(function (id) {
      var entry = active[id];
      if ((!widgetId || entry.instance.widgetId === widgetId) && entry.ready && entry.visible) loadHelper(entry);
    });
  }

  var reconnectDelay = 1000;   // capped exponential backoff while the daemon is down
  function connect() {
    ws = new WebSocket("ws://" + location.host + "/ws");
    ws.onopen = function () { reconnectDelay = 1000; subscribed = {}; syncSubscriptions(); helperChanged(); };
    ws.onmessage = function (event) {
      var frame = JSON.parse(event.data);
      if (frame.type !== "data") return;
      if (frame.channel === "config") render(frame.payload);
      else if (frame.channel === "secrets") { clearSecretStatus(); refreshAffected(frame.payload.widgetId); }
      else if (frame.channel === "widgets") { clearSecretStatus(); refreshLibrary(); }
      else if (frame.channel === "helper") helperChanged(frame.payload.widgetId);
      else routeData(frame);
    };
    ws.onclose = function () {
      setTimeout(connect, reconnectDelay);
      reconnectDelay = Math.min(reconnectDelay * 2, 5000);
    };
  }

  // Trust anchor shared by both message listeners below: a widget's identity
  // is resolved ONLY from event.source against the parent's own active map,
  // never from anything the message itself claims. Do not change what this
  // trusts, only where the lookup lives.
  function resolveEntry(source) {
    var entry = null;
    Object.keys(active).forEach(function (id) {
      if (active[id].iframe.contentWindow === source) entry = active[id];
    });
    return entry;
  }

  // ---- vardek widget handshake --------------------------------------------

  window.addEventListener("message", function (event) {
    // ponytail: origin check removed — iframes are opaque-origin (sandbox="allow-scripts"),
    // event.origin is "null"; trust anchor is event.source === iframe.contentWindow below
    var msg = event.data;
    if (!msg || typeof msg !== "object" || !msg.vardek) return;
    var entry = resolveEntry(event.source);
    if (!entry) return;
    if (!RuntimeCore.allowMessage(entry, Date.now())) return;
    if (msg.vardek === "ready") {
      entry.ready = true;
      sendInitialVisibility(entry);
      post(entry, initMessage(entry));
      entry.pendingData.forEach(function (queued) { post(entry, queued); });
      entry.pendingData = [];
      loadHelper(entry);
    } else if (msg.vardek === "action") {
      // SECURITY: only the macro-pad widget may invoke actions, identity from
      // the trusted event.source map; the message carries an id only — the
      // command text lives in config and is resolved daemon-side.
      if (!isBundledMacroPad(entry)) {
        console.warn("vardek: action from non-macro-pad widget " + entry.instance.instanceId);
        return;
      }
      if (typeof msg.id !== "string") return;
      fetch("/api/widget-actions/" + encodeURIComponent(entry.widget.id) + "/" +
            encodeURIComponent(msg.id) + "/run",
            { method: "POST", headers: { "X-Vardek-Relay": "1",
              "X-Vardek-Installation": entry.widget.installationID,
              "X-Vardek-Instance": entry.instance.instanceId } })
        .then(function (r) {
          var state = r.status === 204 ? "started" : r.status === 429 ? "busy" :
                      r.status === 500 ? "launchFailed" : r.status === 400 ? "invalid" : "failed";
          post(entry, { vardek: "action-result", id: msg.id, ok: state === "started", state: state });
        })
        .catch(function () {
          post(entry, { vardek: "action-result", id: msg.id, ok: false, state: "failed" });
        });
    } else if (msg.vardek === "gesture" && msg.type === "swipe" &&
               (msg.dir === "left" || msg.dir === "right") && entry.visible) {
      if (carouselPages.length < 2) return;
      var now = Date.now();
      if (now - lastWidgetSwipeAt < 400) return;
      lastWidgetSwipeAt = now;
      if (msg.dir === "left") advancePage(); else reversePage();
      startTimer(); // full interval after a manual page change, same as tapping a pager dot
    }
  });

  // ---- xemd-compat relay (Task 5) -------------------------------------------
  // Handles xemd:request messages from xemd-compat widget iframes.
  // SECURITY: widgetId is NEVER read from the message; it is resolved from the
  // trusted event.source → active[id] map. The iframe only supplies url+init.

  window.addEventListener("message", function (event) {
    var msg = event.data;
    if (!msg || typeof msg !== "object" || msg.type !== "xemd:request") return;
    var entry = resolveEntry(event.source);
    if (!entry) return;

    var reqId = msg.id;
    var method = msg.method;
    var payload = msg.payload || {};
    // Trusted widgetId resolved from the parent's active map — NEVER from the message.
    var trustedWidgetId = entry.instance.widgetId;

    function respond(result) { post(entry, { type: "xemd:response", id: reqId, result: result }); }
    function respondError(err) { post(entry, { type: "xemd:response", id: reqId, error: err }); }

    // Shared per-widget budget; answer instead of dropping so SDK promises settle.
    if (!RuntimeCore.allowMessage(entry, Date.now())) { respondError("rate limited"); return; }

    if (method === "ready") {
      // xemd-compat ready handshake: mark ready, drain pending, confirm.
      entry.ready = true;
      sendInitialVisibility(entry);
      entry.pendingData.forEach(function (queued) { post(entry, queued); });
      entry.pendingData = [];
      loadHelper(entry);
      respond(null);

    } else if (method === "settings.get") {
      respond(filteredSettings(entry));

    } else if (method === "proxy.fetch") {
      // Parent supplies trustedWidgetId — iframe never touches /api/proxy directly.
      var ok;
      fetch("/api/proxy", {
        method: "POST",
        headers: { "Content-Type": "application/json", "X-Vardek-Relay": "1" },
        body: JSON.stringify({
          widgetId: trustedWidgetId,
          installationID: entry.widget.installationID,
          url: payload.url,
          method: payload.method || "GET",
          headers: payload.headers || {},
          body: payload.body || null
        })
      }).then(function (r) {
        ok = r.ok;
        return r.json();
      }).then(function (body) {
        if (!ok) {
          respondError(typeof body.error === "string" ? body.error :
                       "proxy error");
        } else {
          respond(body);
        }
      }).catch(function (err) {
        respondError(err.message || "proxy fetch failed");
      });

    } else if (method === "secrets.get") {
      // Return "***" sentinel if key is set, null otherwise. NEVER the real value.
      // Status is cached per entry until a secrets/widgets frame clears it.
      var key = payload.key;
      (entry.secretStatus || (entry.secretStatus =
        fetch("/api/secrets/" + encodeURIComponent(trustedWidgetId),
              { headers: { "X-Vardek-Relay": "1",
                "X-Vardek-Installation": entry.widget.installationID } })
          .then(function (r) {
            if (!r.ok) throw new Error("secret status HTTP " + r.status);
            return r.json();
          })
          .catch(function (err) { entry.secretStatus = null; throw err; })))
        .then(function (data) {
          var found = (data.keys || []).some(function (k) { return k.key === key && k.set; });
          // ponytail: return {value:"***"} to match xemd shim's result?.value ?? null idiom
          respond(found ? { value: "***" } : null);
        })
        .catch(function (err) { respondError(err.message || "secret status failed"); });

    } else if (method === "openLink") {
      // Native code owns the confirmation and browser opening. Widget-supplied
      // IDs and gesture claims have no authority.
      var openUrl;
      var rawUrl = payload.url;
      if (typeof rawUrl !== "string" || rawUrl.length > 2048 || /[\u0000-\u001f\u007f]/.test(rawUrl)) {
        respondError("openLink: invalid URL");
        return;
      }
      try { openUrl = new URL(rawUrl); } catch (e) { openUrl = null; }
      if (!openUrl || (openUrl.protocol !== "http:" && openUrl.protocol !== "https:") ||
          !openUrl.hostname || openUrl.username || openUrl.password || openUrl.href.length > 2048) {
        respondError("openLink: url must be http(s) without credentials");
        return;
      }
      if (!entry.visible || !entry.ready) { respondError("openLink: widget not visible"); return; }
      var linkCool = RuntimeCore.linkCooldownMs(entry.linkCancels || 0);
      if (entry.lastLinkCancelAt && Date.now() - entry.lastLinkCancelAt < linkCool) {
        respondError("openLink: please wait before trying again");
        return;
      }
      if (nativeLinkPending) {
        respondError("openLink: another opening is pending");
        return;
      }
      nativeLinkPending = true;
      Promise.resolve().then(function () {
        return nativeHost.postMessage({ method: "openLink", widgetID: trustedWidgetId,
          installationID: entry.widget.installationID, url: openUrl.href });
      }).then(function (reply) {
        if (reply && reply.opened === true) { entry.linkCancels = 0; respond(null); }
        else {
          entry.linkCancels = (entry.linkCancels || 0) + 1;
          entry.lastLinkCancelAt = Date.now();
          respondError("opening canceled");
        }
      }).catch(function () {
        respondError("openLink: opening failed");
      }).finally(function () { nativeLinkPending = false; });

    } else {
      respondError("unknown method: " + method);
    }
  });

  // ---- boot -----------------------------------------------------------------

  function showNativeRequired() {
    bootEl.innerHTML = "";
    bootEl.appendChild(document.createTextNode("Open Vardek to view widgets. "));
    var settingsLink = document.createElement("a");
    settingsLink.href = "/admin";
    settingsLink.textContent = "Settings";
    bootEl.appendChild(settingsLink);
  }

  // Bootstrap is a UX check. Enforcement comes from the native-only scheme
  // and inert HTTP widget responses, not a JavaScript flag or this reply.
  if (!nativeHost || typeof nativeHost.postMessage !== "function") {
    showNativeRequired();
    return;
  }
  Promise.resolve().then(function () {
    return nativeHost.postMessage({ method: "bootstrap" });
  }).then(function (reply) {
    if (!reply || reply.widgetScheme !== "vardek-widget") throw new Error("native widget scheme unavailable");
    nativeReady = true;
    return Promise.all([
    fetch("/api/config").then(function (r) { return r.json(); }),
    fetch("/api/widgets").then(function (r) { return r.json(); }),
    ]);
  }).then(function (results) {
    results[1].widgets.forEach(function (w) { widgetsById[w.id] = w; });
    render(results[0]);
    connect();
  }).catch(function (error) {
    if (!nativeReady) showNativeRequired();
    else bootEl.textContent = "Vardek — failed to load: " + error;
  });
})();
