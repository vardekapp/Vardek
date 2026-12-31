(function (root, factory) {
  if (typeof module === "object" && module.exports) module.exports = factory();
  else root.WidgetIcons = factory();
})(typeof self !== "undefined" ? self : this, function () {
  "use strict";
  // Flat system-color emoji icon per widget (macOS Settings style — one solid
  // color per category, no gradients). Keyed by the last id segment; unknown
  // widgets get a neutral gray tile.
  const WIDGET_ICON = {
  "clock": ["🕐", "#0A84FF"],
  "system-sensors": ["📊", "#30D158"],
  "custom-html": ["🧩", "#0A84FF"],
  "calendar": ["📅", "#FF9F0A"],
  "crypto": ["₿", "#FFD60A"],
  "f1-schedule": ["🏎️", "#FF453A"],
  "unifi": ["📡", "#0A84FF"],
  "lincoin-miner": ["⛏️", "#8E8E93"],
  "countdown": ["⏳", "#BF5AF2"],
  "moon-phase-clock": ["🌙", "#5E5CE6"],
  "robex-tourbillon": ["⌚", "#8E8E93"],
  "london-tube": ["🚇", "#FF453A"],
  "weather": ["🌤", "#5AC8FA"],
  "macro-pad": ["⌨️", "#8E8E93"],
  "gauge": ["🎛", "#30D158"],
  "day-night": ["🌓", "#5E5CE6"],
  "earthquake": ["🌋", "#FF9F0A"],
  "iss": ["🛰️", "#5AC8FA"],
  "lcd-watch": ["⌚", "#30D158"],
  "life-progress": ["⌛", "#BF5AF2"],
  "space-launch": ["🚀", "#5E5CE6"],
  };
  // Keys of widgets that ship inside the app. Only com.vardek.* ids (which user
  // folders can't claim) get these looks, so an add-on can't pass itself off as
  // a bundled widget by name or by copying its emoji.
  const BUNDLED = ["clock", "system-sensors", "custom-html", "calendar", "crypto",
    "lincoin-miner", "weather", "macro-pad", "gauge"];
  const BUNDLED_EMOJI = BUNDLED.map((k) => WIDGET_ICON[k][0]);
  const DEFAULT = ["🧩", "#8E8E93"];

  // Prefer a manifest-supplied emoji (so add-on/community widgets self-describe),
  // then the built-in per-widget icon, then a neutral default. Accepts a widget
  // object (with optional .icon) or a bare id string.
  function iconInfo(w) {
    const id = typeof w === "string" ? w : (w && w.id) || "";
    const key = id.split(".").pop();
    const bundled = id.startsWith("com.vardek.");
    let custom = (w && typeof w === "object" && w.icon) ? String(w.icon) : null;
    if (custom && !bundled && BUNDLED_EMOJI.includes(custom)) custom = null;
    const e = (!bundled && BUNDLED.includes(key)) ? DEFAULT : (WIDGET_ICON[key] || DEFAULT);
    return { emoji: custom || e[0], grad: e[1] };
  }
  return { iconInfo: iconInfo };
});
