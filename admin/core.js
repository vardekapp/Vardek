(function () {
  "use strict";
  const $ = (id) => document.getElementById(id);
  // One config save path for every Admin section (revision-checked; see config-edits.js).
  window.vardekConfig = ConfigEdits.createSaver({
    fetch: (url, init) => fetch(url, init),
    onApplied: (config) => {
      $("config").textContent = JSON.stringify(config, null, 2);
      window.dispatchEvent(new CustomEvent("vardek:config", { detail: config }));
    },
  });
  const netHist = [];
  // Lazily build the sensor-tab net spans + 24 spark bars once; cached and
  // reused by the ~1 Hz sensor frame handler instead of rebuilt via innerHTML.
  let sensorDom = null;
  function ensureSensorDom() {
    if (sensorDom) return sensorDom;
    const net = $("s-net");
    net.innerHTML = '<span class="s-net-if"></span> <span class="net-arrow-dn">↓</span>'
      + '<span class="s-net-rx"></span>/s <span class="net-arrow-up">↑</span>'
      + '<span class="s-net-tx"></span>/s';
    const spark = $("s-spark");
    spark.innerHTML = "";
    const bars = [];
    for (let i = 0; i < 24; i++) {
      const d = document.createElement("div");
      d.style.height = "0px";
      spark.appendChild(d);
      bars.push(d);
    }
    sensorDom = {
      netIf: net.querySelector(".s-net-if"),
      netRx: net.querySelector(".s-net-rx"),
      netTx: net.querySelector(".s-net-tx"),
      bars: bars,
    };
    return sensorDom;
  }
  const fmt = (v, unit = "") => v == null ? "—" : v.toFixed(1) + unit;
  const fmtBytes = (n) => {
    const units = ["B", "KB", "MB", "GB"]; let i = 0;
    while (n >= 1024 && i < units.length - 1) { n /= 1024; i++; }
    return n.toFixed(1) + " " + units[i];
  };

  // tabs
  const validTabs = new Set(["status", "widgets", "system"]);
  let currentTab = "status";
  let adminWs = null;
  let adminSubscribed = [];      // channels currently subscribed on adminWs
  function showTab(name) {
    if (!validTabs.has(name)) name = "status";
    currentTab = name;
    document.querySelectorAll("[data-tab]").forEach((el) => {
      el.classList.toggle("tab-active", el.dataset.tab === name);
    });
    document.querySelectorAll(".nav-item").forEach((a) => {
      a.classList.toggle("active", a.getAttribute("href") === "#" + name);
    });
    syncChannels();
  }
  showTab(location.hash.slice(1) || "status");
  window.addEventListener("hashchange", () => showTab(location.hash.slice(1) || "status"));
  document.addEventListener("visibilitychange", () => syncChannels());

  // Theme toggle — sidebar row; shows the mode you can switch TO. Persists.
  const themeBtn = $("theme-toggle");
  function syncThemeIcon() {
    const dark = document.documentElement.getAttribute("data-theme") !== "light";
    $("theme-tile").textContent = dark ? "☀️" : "🌙";
    $("theme-toggle").title = dark ? "Switch to light mode" : "Switch to dark mode";
  }
  syncThemeIcon();
  themeBtn.addEventListener("click", () => {
    const root = document.documentElement;
    const next = root.getAttribute("data-theme") === "light" ? "dark" : "light";
    root.setAttribute("data-theme", next);
    try { localStorage.setItem("vardek-admin-theme", next); } catch (e) {}
    syncThemeIcon();
  });

  const fmtUptime = (sec) => {
    sec = Number(sec);
    if (!isFinite(sec)) return String(sec);
    const d = Math.floor(sec / 86400), h = Math.floor(sec % 86400 / 3600),
          m = Math.floor(sec % 3600 / 60);
    return (d ? d + "d " : "") + (d || h ? h + "h " : "") + m + "m";
  };
  fetch("/api/status").then(r => r.json()).then(status => {
    const table = $("status-table");
    table.innerHTML = "";
    for (const [key, value] of Object.entries(status)) {
      const kv = document.createElement("div"); kv.className = "kv";
      const k = document.createElement("div"); k.className = "k";
      const v = document.createElement("div"); v.className = "v";
      if (key === "uptimeSec") { k.textContent = "uptime"; v.textContent = fmtUptime(value); }
      else { k.textContent = key; v.textContent = value; }
      kv.append(k, v); table.appendChild(kv);
    }
  }).catch(() => {
    $("status-table").innerHTML = '<div class="kv error">daemon unreachable</div>';
  });
  fetch("/api/config", { headers: { "X-Vardek-Admin": "1" } }).then(r => r.text()).then(text => {
    $("config").textContent = JSON.stringify(JSON.parse(text), null, 2);
  }).catch(() => {
    $("config").textContent = "daemon unreachable";
  });

  let wsReconnectDelay = 1000;   // capped exponential backoff while the daemon is down
  // Subscribe only what the visible tab displays (sensors → Status, config →
  // always) so a long editing session on the Widgets tab doesn't keep
  // daemon-side sensor sampling alive.
  // SubscriptionHub replays the last frame on subscribe, so switching back to
  // a tab paints current state immediately.
  function syncChannels() {
    if (!adminWs || adminWs.readyState !== WebSocket.OPEN) return;
    const needed = TabChannels.channelsForTab(currentTab, document.hidden);
    const sub = needed.filter((c) => !adminSubscribed.includes(c));
    const unsub = adminSubscribed.filter((c) => !needed.includes(c));
    if (sub.length) adminWs.send(JSON.stringify({ type: "subscribe", channels: sub }));
    if (unsub.length) adminWs.send(JSON.stringify({ type: "unsubscribe", channels: unsub }));
    adminSubscribed = needed;
  }
  function connect() {
    const ws = new WebSocket(`ws://${location.host}/ws`);
    ws.onopen = () => {
      wsReconnectDelay = 1000;
      $("ws-text").textContent = "Live · connected";
      $("ws-state").classList.remove("reconnecting");
      adminWs = ws;
      adminSubscribed = [];
      syncChannels();
    };
    ws.onmessage = (event) => {
      const frame = JSON.parse(event.data);
      if (frame.type !== "data") return;
      if (frame.channel === "config") {
        // Re-read via GET so the saver also learns the new revision and the full command text.
        // The broadcast carries the catalogue only, so it must never become editing state:
        // saving it back would erase every command. If the read fails, the next frame retries.
        window.vardekConfig.refresh().catch(() => {});
      }
      if (frame.channel !== "sensors") return;
      const s = frame.payload;
      const ring = (id, pct, color) => {
        $(id).style.background = pct == null ? "var(--track-bg)"
          : `conic-gradient(${color} ${Math.min(Math.max(pct, 0), 100)}%, var(--track-bg) 0)`;
      };
      $("s-cpu").textContent = fmt(s.cpu.loadPercent, "%");
      ring("ring-cpu", s.cpu.loadPercent, "#0A84FF");
      $("s-cpu-t").textContent = fmt(s.cpu.tempC, "°");
      ring("ring-cpu-t", s.cpu.tempC, "#0A84FF");
      $("s-gpu-t").textContent = fmt(s.gpu.tempC, "°");
      ring("ring-gpu-t", s.gpu.tempC, "#0A84FF");
      $("s-mem").textContent = fmtBytes(s.memory.usedBytes) + " / " + fmtBytes(s.memory.totalBytes);
      $("mem-bar").style.transform = "scaleX(" + Math.min(Math.max(s.memory.usedPercent, 0), 100) / 100 + ")";
      // Build the net spans + 24 spark bars once, then update in place — this
      // handler fires ~1 Hz continuously while the admin page is open, so a
      // per-frame innerHTML rebuild was needless DOM churn.
      const dom = ensureSensorDom();
      dom.netIf.textContent = s.network.interface;
      dom.netRx.textContent = fmtBytes(s.network.rxBytesPerSec);
      dom.netTx.textContent = fmtBytes(s.network.txBytesPerSec);
      // sparkline of recent total throughput
      netHist.push(s.network.rxBytesPerSec + s.network.txBytesPerSec);
      if (netHist.length > 24) netHist.shift();
      const peak = Math.max.apply(null, netHist.concat([1]));
      for (let i = 0; i < 24; i++) {
        const v = netHist[i];
        dom.bars[i].style.height = (v == null ? 0 : 7 + Math.round(v / peak * 19)) + "px";
      }
    };
    ws.onclose = () => {
      $("ws-text").textContent = "reconnecting…";
      $("ws-state").classList.add("reconnecting");
      setTimeout(connect, wsReconnectDelay);
      wsReconnectDelay = Math.min(wsReconnectDelay * 2, 5000);
    };
  }
  connect();
})();
