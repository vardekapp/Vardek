(function () {
  "use strict";
  const el = (id) => document.getElementById(id);
  let config = null;
  // Every route Admin calls here is Admin-only (the daemon refuses the relay header alone).
  const ADMIN = { "X-Vardek-Relay": "1", "X-Vardek-Admin": "1" };

  function putSys(next) {
    return window.vardekConfig.save(next, ADMIN).then((res) => {
      if (res.ok) { el("sys-error").hidden = true; vardekSaved(); return true; }
      el("sys-error").textContent = res.error;
      el("sys-error").hidden = false;
      return false;
    });
  }

  function renderDisplays(system) {
    const root = el("sys-displays");
    root.innerHTML = "";
    const current = config ? String(config.display) : "auto";
    const options = [
      { value: "auto", label: "auto — Edge if present, else first display" },
      { value: "edge", label: "edge — Edge or nothing" },
    ].concat(system.displays.map((d) => ({
      value: String(d.id),
      label: d.id + " — " + d.width + "×" + d.height + (d.isEdge ? "  (Xeneon Edge™)" : ""),
    })));
    options.forEach((option) => {
      const label = document.createElement("label");
      const radio = document.createElement("input");
      radio.type = "radio"; radio.name = "sys-display"; radio.value = option.value;
      radio.checked = option.value === current;
      radio.addEventListener("change", () => {
        const next = structuredClone(config);
        next.display = option.value;
        putSys(next).then((ok) => { el("sys-display-note").hidden = !ok; });
      });
      label.append(radio, " " + option.label);
      root.appendChild(label);
    });
  }

  function renderTouch(system) {
    const t = system.touchDriver;
    const dot = t.installed && t.running ? "ok" : (t.installed ? "warn" : "");
    const text = t.installed
      ? (t.running ? "installed · running" : "installed · not running")
      : "not installed";
    el("sys-touch").innerHTML = '<span class="status-dot ' + dot + '"></span>' + text;
  }

  // Background card: writes config.background through the same PUT path.
  function syncBackgroundInputs() {
    if (!config) return;
    const bg = config.background || {};
    if (document.activeElement !== el("bg-color")) el("bg-color").value = bg.color || "#0b0e14";
    if (document.activeElement !== el("bg-image")) el("bg-image").value = bg.image || "";
  }
  function putBackground() {
    const next = structuredClone(config);
    const image = el("bg-image").value.trim();
    next.background = { color: el("bg-color").value };
    if (image) next.background.image = image;
    putSys(next);
  }
  el("bg-color").addEventListener("change", putBackground);
  el("bg-image").addEventListener("change", putBackground);
  el("bg-reveal").addEventListener("click", () => {
    fetch("/api/background/reveal", { method: "POST", headers: ADMIN })
      .catch(() => {
        el("sys-error").textContent = "daemon unreachable";
        el("sys-error").hidden = false;
      });
  });

  // Auto-brightness card (Phase 12).
  function refreshBrightnessStatus() {
    fetch("/api/brightness", { headers: ADMIN }).then((r) => r.json()).then((s) => {
      el("bri-status").textContent = s.available
        ? "· ready" + (s.current != null ? " (" + s.current + ")" : "")
        : "· Edge not found over DDC";
    }).catch(() => { el("bri-status").textContent = "· unavailable"; });
  }
  function syncBrightnessInputs() {
    if (!config) return;
    const b = config.brightness;
    el("bri-disable").hidden = !b;
    el("bri-enable").textContent = b ? "Update schedule" : "Enable schedule";
    if (!b) return;
    const set = (id, v) => { if (document.activeElement !== el(id)) el(id).value = v; };
    set("bri-day", b.day); el("bri-day-val").textContent = b.day;
    set("bri-night", b.night); el("bri-night-val").textContent = b.night;
    set("bri-day-start", b.dayStart);
    set("bri-night-start", b.nightStart);
  }
  el("bri-day").addEventListener("input", () => el("bri-day-val").textContent = el("bri-day").value);
  el("bri-night").addEventListener("input", () => el("bri-night-val").textContent = el("bri-night").value);
  el("bri-manual").addEventListener("input", () => el("bri-manual-val").textContent = el("bri-manual").value);
  el("bri-manual").addEventListener("change", () => {
    fetch("/api/brightness/set", {
      method: "POST", headers: { ...ADMIN, "Content-Type": "application/json" },
      body: JSON.stringify({ value: Number(el("bri-manual").value) }),
    }).then(refreshBrightnessStatus).catch(() => {});
  });
  el("bri-enable").addEventListener("click", () => {
    const next = structuredClone(config);
    next.brightness = {
      day: Number(el("bri-day").value), night: Number(el("bri-night").value),
      dayStart: el("bri-day-start").value, nightStart: el("bri-night-start").value,
    };
    putSys(next);
  });
  el("bri-disable").addEventListener("click", () => {
    const next = structuredClone(config);
    delete next.brightness;
    putSys(next);
  });

  // Panel power card (Phase 16). Power-off is intentionally not offered here —
  // see DaemonServer's /api/power/set comment: it wedged the real panel off
  // IOAVService entirely, requiring a physical unplug/replug to recover.
  function refreshPowerStatus() {
    fetch("/api/power", { headers: ADMIN }).then((r) => r.json()).then((s) => {
      el("pwr-status").textContent = !s.available
        ? "· Edge not found"
        : s.on == null ? "· unknown" : s.on ? "· on" : "· off";
    }).catch(() => { el("pwr-status").textContent = "· unavailable"; });
  }
  el("pwr-on").addEventListener("click", () => {
    fetch("/api/power/set", {
      method: "POST", headers: { ...ADMIN, "Content-Type": "application/json" },
      body: JSON.stringify({ on: true }),
    }).then(refreshPowerStatus).catch(() => {});
  });

  // Software update card (Phase 17). Manual check only — no polling, no
  // auto-check on load. User decides install (opens the release page; Vardek
  // has no in-app installer) or ignore (just dismisses this result).
  el("upd-check").addEventListener("click", () => {
    if (el("upd-check").disabled) return;
    el("upd-check").disabled = true;
    el("upd-install").removeAttribute("href");
    el("upd-status").textContent = "· checking…";
    el("upd-result").hidden = true;
    fetch("/api/update/check", { headers: ADMIN }).then((r) => {
      if (!r.ok) throw new Error("check failed");
      return r.json();
    }).then((s) => {
      const state = UpdateState.classify(s);
      if (state === "failed") throw new Error("check failed");
      if (state === "upToDate") {
        el("upd-status").textContent = "· up to date (" + s.currentVersion + ")";
        return;
      }
      el("upd-status").textContent = "· update available";
      el("upd-version").textContent = s.currentVersion + " → " + s.latestVersion;
      el("upd-notes").textContent = s.notes || "(no release notes)";
      el("upd-install").href = s.releaseURL;
      el("upd-result").hidden = false;
    }).catch(() => { el("upd-status").textContent = "· Check failed — try again"; })
      .finally(() => { el("upd-check").disabled = false; });
  });
  el("upd-ignore").addEventListener("click", () => { el("upd-result").hidden = true; });

  window.addEventListener("vardek:config", (event) => { config = event.detail; refresh(); syncBackgroundInputs(); syncBrightnessInputs(); });

  let system = null;
  function refresh() { if (system) { renderDisplays(system); renderTouch(system); } }

  Promise.all([
    window.vardekConfig.load(),
    fetch("/api/system", { headers: ADMIN }).then((r) => r.json()),
  ]).then(([c, s]) => { config = c; system = s; refresh(); syncBackgroundInputs(); syncBrightnessInputs(); refreshBrightnessStatus(); refreshPowerStatus(); })
    .catch(() => { el("sys-error").textContent = "daemon unreachable"; el("sys-error").hidden = false; });
})();
